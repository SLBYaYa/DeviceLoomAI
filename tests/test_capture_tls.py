from importlib.util import find_spec
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
if find_spec("mitmproxy"):
    from mitmproxy.http import Headers

    from capture_service import Recorder
    from capture_tls import DebugHTTPSDiscovery


@unittest.skipUnless(find_spec("mitmproxy"), "requires the network capture environment")
class AutomaticHTTPSTests(unittest.TestCase):
    def setUp(self):
        directory = self.enterContext(TemporaryDirectory())
        self.path = Path(directory) / "auto-tls-scopes.json"
        self.discovery = DebugHTTPSDiscovery(self.path, True)
        self.ios = {"udid": "simulator", "name": "iOS Fixture", "platform": "ios"}
        devices = {80: self.ios, 81: dict(self.ios, udid="other"), 82: dict(self.ios, udid="android", platform="android")}
        self.recorder = Recorder(devices, frozenset(), frozenset(), self.discovery)
        self.recorder.device_decrypt["simulator"] = {"api-pre.example.com", "api-staging.github.io", "api.qa.example.com"}

    def hello(self, host, port=80, destination=None):
        client = SimpleNamespace(id=object(), sockname=("127.0.0.1", port), sni=host, error="unknown ca")
        server = SimpleNamespace(address=(destination or host, 443))
        return SimpleNamespace(context=SimpleNamespace(client=client, server=server), client_hello=SimpleNamespace(sni=host),
                               conn=client, ignore_connection=False)

    def test_scopes_are_per_simulator_and_require_a_test_environment(self):
        for host, port, ignored in [
            ("AUTH-PRE.example.com.", 80, False),
            ("auth.qa.example.com", 80, False),
            ("auth-prod.example.com", 80, True),
            ("auth.example.com", 80, True),
            ("auth-pre.other.com", 80, True),
            ("auth-staging.github.io", 80, True),
            ("auth-pre.example.com", 81, True),
            ("auth-pre.example.com", 82, True),
        ]:
            with self.subTest(host=host, port=port):
                data = self.hello(host, port)
                self.recorder.tls_clienthello(data)
                self.assertEqual(data.ignore_connection, ignored)
        self.recorder.untrusted_ios.add(self.ios["udid"])
        untrusted = self.hello("auth-pre.example.com")
        self.recorder.tls_clienthello(untrusted)
        self.assertTrue(untrusted.ignore_connection)

    def test_remembering_requires_a_captured_response_and_failure_survives_restart(self):
        host = "auth-pre.example.com"
        active = self.hello(host)
        self.recorder.tls_clienthello(active)
        self.assertFalse(self.discovery.remembered)
        req = SimpleNamespace(method="GET", scheme="https", pretty_host=host, pretty_url=f"https://{host}/sample",
                              headers=Headers(), raw_content=b"", http_version="HTTP/2", timestamp_start=1, timestamp_end=2)
        res = SimpleNamespace(status_code=200, reason="OK", headers=Headers(), raw_content=b"", http_version="HTTP/2",
                              timestamp_start=2, timestamp_end=3)
        flow = SimpleNamespace(id="fixture", request=req, response=res, client_conn=active.context.client,
                               metadata={}, websocket=None)
        self.recorder.record(flow)
        self.discovery.flush()
        self.assertEqual(json.loads(self.path.read_text())["remembered"], {"simulator": [host]})
        self.recorder.tls_failed_client(active)
        self.discovery.flush()
        self.recorder.automatic_https = DebugHTTPSDiscovery(self.path, True)
        retry = self.hello(host)
        self.recorder.tls_clienthello(retry)
        self.assertTrue(retry.ignore_connection)
        self.assertFalse(self.recorder.automatic_https.remembered)
        self.recorder.device_decrypt["simulator"].add(host)
        manual = self.hello(host)
        self.recorder.tls_clienthello(manual)
        self.assertFalse(manual.ignore_connection)

    def test_toggle_and_include_filter_preserve_passthrough(self):
        self.discovery.enabled = False
        self.recorder.tls_clienthello(disabled := self.hello("auth-pre.example.com"))
        self.assertTrue(disabled.ignore_connection)
        self.discovery.enabled = True
        self.recorder.tls_clienthello(mismatch := self.hello("auth-pre.example.com", destination="unrelated.example.com"))
        self.assertTrue(mismatch.ignore_connection)
        self.recorder.allowed = {"api-pre.example.com"}
        self.recorder.tls_clienthello(filtered := self.hello("auth-pre.example.com"))
        self.assertTrue(filtered.ignore_connection)

    def test_android_certificate_rejection_returns_to_tls_passthrough(self):
        host = "api-pre.example.com"
        self.recorder.decrypt = {host}
        first = self.hello(host, 82)
        self.recorder.tls_clienthello(first)
        self.assertFalse(first.ignore_connection)
        self.recorder.tls_failed_client(first)
        self.assertEqual(json.loads(self.recorder.pending[-1][3])["diagnostic"], "client_certificate")
        retry = self.hello(host, 82)
        self.recorder.tls_clienthello(retry)
        self.assertTrue(retry.ignore_connection)

    def test_android_auto_discovery_requires_enrolled_avd_identity(self):
        self.recorder.ports[82].update(udid="android:emulator-5554", avdName="Fixture_AVD")
        self.recorder.decrypt = {"api-pre.example.com"}
        domain = "assets-pre.example.com"
        self.recorder.tls_clienthello(before := self.hello(domain, 82))
        self.assertTrue(before.ignore_connection)
        self.discovery.android_devices = {"android:emulator-5554": "Fixture_AVD"}
        self.recorder.tls_clienthello(after := self.hello(domain, 82))
        self.assertFalse(after.ignore_connection)
        self.recorder.ports[82]["avdName"] = "Different_AVD"
        self.recorder.tls_clienthello(reused := self.hello(domain, 82))
        self.assertTrue(reused.ignore_connection)

    def test_network_failure_preserves_http_status_if_headers_arrived(self):
        host = "api-pre.example.com"
        req = SimpleNamespace(method="GET", scheme="https", pretty_host=host, pretty_url=f"https://{host}/sample",
                              headers=Headers(), raw_content=b"", http_version="HTTP/2", timestamp_start=1, timestamp_end=2)
        res = SimpleNamespace(status_code=504, reason="Gateway Timeout", headers=Headers(), raw_content=b"", http_version="HTTP/2",
                              timestamp_start=2, timestamp_end=3)
        failure = SimpleNamespace(msg="Connection timed out")
        flow = SimpleNamespace(id="fixture", request=req, client_conn=self.hello(host).context.client, metadata={}, websocket=None)
        for response, error, status, kind, reason in [
            (None, failure, 0, "error", "timeout"),
            (res, failure, 504, "error", "timeout"),
            (res, None, 504, "http", None),
        ]:
            flow.response, flow.error = response, error
            self.recorder.record(flow)
            record = json.loads(self.recorder.pending[-1][3])
            self.assertEqual((record["status"], record["kind"], record["diagnostic"]), (status, kind, reason))
