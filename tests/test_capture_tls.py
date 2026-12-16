from importlib.util import find_spec
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
if find_spec("mitmproxy"):
    from mitmproxy.http import Headers

    from capture_service import Recorder, prepare_simulator_certificates
    from capture_tls import DebugHTTPSDiscovery


@unittest.skipUnless(find_spec("mitmproxy"), "requires the network capture environment")
class AutomaticHTTPSTests(unittest.TestCase):
    def setUp(self):
        directory = self.enterContext(TemporaryDirectory())
        self.path = Path(directory) / "auto-tls-scopes.json"
        self.discovery = DebugHTTPSDiscovery(self.path, True)
        self.ios = {"udid": "simulator", "name": "iOS Fixture", "platform": "ios", "kind": "simulator"}
        android = dict(self.ios, udid="android:emulator-5554", platform="android", kind="emulator", avdName="Fixture_AVD")
        devices = {80: self.ios, 81: dict(self.ios, udid="other"), 82: android, 83: dict(android, kind="device")}
        self.recorder = Recorder(devices, frozenset(), frozenset(), self.discovery)

    def hello(self, host, port=80, destination=None, target_port=443, protocols=(b"h2",)):
        client = SimpleNamespace(id=object(), sockname=("127.0.0.1", port), sni=host, error="unknown ca", tls_established=True)
        server = SimpleNamespace(address=(destination or host, target_port))
        return SimpleNamespace(context=SimpleNamespace(client=client, server=server),
                               client_hello=SimpleNamespace(sni=host, alpn_protocols=protocols),
                               conn=client, ignore_connection=False)

    def test_new_https_domains_are_automatic_without_config_on_each_simulator(self):
        for host, port, ignored in [
            ("AUTH-PRE.example.com.", 80, False),
            ("auth.qa.example.com", 80, False),
            ("auth-prod.example.com", 80, False),
            ("auth.example.com", 80, False),
            ("auth-pre.other.com", 80, False),
            ("auth-staging.github.io", 80, False),
            ("auth-pre.example.com", 81, False),
            ("auth-pre.example.com", 82, False),
            ("auth.example.com", 83, True),
        ]:
            with self.subTest(host=host, port=port):
                data = self.hello(host, port)
                self.recorder.tls_clienthello(data)
                self.assertEqual(data.ignore_connection, ignored)
        self.recorder.untrusted_ios.add(self.ios["udid"])
        untrusted = self.hello("auth-pre.example.com")
        self.recorder.tls_clienthello(untrusted)
        self.assertTrue(untrusted.ignore_connection)

    def test_non_http_tls_is_passed_through_and_https_on_custom_port_is_detected(self):
        self.recorder.tls_clienthello(connection := self.hello("chat.example.com", protocols=(b"mqtt",)))
        self.assertTrue(connection.ignore_connection)
        self.assertEqual(json.loads(self.recorder.pending[-1][3])["diagnostic"], "tls_non_http")
        self.recorder.tls_clienthello(http := self.hello("chat.example.com", target_port=8443))
        self.assertFalse(http.ignore_connection)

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
        self.recorder.device_decrypt["simulator"] = {host}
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

    def test_tunnel_records_distinguish_paused_capture_from_automatic_certificate_failure(self):
        def last_diagnostic():
            return json.loads(self.recorder.pending[-1][3])["diagnostic"]

        self.discovery.enabled = False
        self.recorder.tls_clienthello(self.hello("auth-pre.example.com"))
        self.assertEqual(last_diagnostic(), "https_auto_disabled")
        self.discovery.enabled = True
        self.recorder.untrusted_ios.add("simulator")
        self.recorder.tls_clienthello(self.hello("auth-pre.example.com"))
        self.assertEqual(last_diagnostic(), "https_ios_certificate")
        self.recorder.untrusted_ios.clear()
        attempt = self.hello("auth-pre.example.com")
        self.recorder.tls_clienthello(attempt)
        self.recorder.tls_failed_client(attempt)
        self.assertEqual(last_diagnostic(), "client_certificate")
        tunnel = self.hello("auth-pre.example.com")
        self.recorder.tls_clienthello(tunnel)
        self.assertTrue(tunnel.ignore_connection)
        self.assertEqual(last_diagnostic(), "auto_tls_passthrough")

    def test_retry_reopens_automatic_host_without_expanding_saved_scope(self):
        host = "auth-pre.example.com"
        self.discovery.update("simulator", host, passthrough=True)
        tunnel = self.hello(host)
        self.recorder.tls_clienthello(tunnel)
        client = tunnel.context.client
        closed = []
        proxy = SimpleNamespace(connections={client.id: SimpleNamespace(client=client, close_connection=closed.append)})
        self.discovery.enabled = False
        with self.assertRaises(ValueError):
            self.recorder.retry_decryption("simulator", host, proxy)
        self.discovery.enabled = True
        self.recorder.retry_decryption("simulator", host, proxy)
        self.assertEqual(closed, [client])
        self.assertNotIn("simulator", self.recorder.device_decrypt)
        self.assertNotIn(host, self.discovery.passthrough.get("simulator", ()))
        self.recorder.tls_clienthello(reconnected := self.hello(host))
        self.assertFalse(reconnected.ignore_connection)

    def test_android_certificate_rejection_returns_to_tls_passthrough(self):
        host = "api.example.com"
        first = self.hello(host, 82)
        self.recorder.tls_clienthello(first)
        self.assertFalse(first.ignore_connection)
        self.recorder.tls_failed_client(first)
        self.assertEqual(json.loads(self.recorder.pending[-1][3])["diagnostic"], "client_certificate")
        retry = self.hello(host, 82)
        self.recorder.tls_clienthello(retry)
        self.assertTrue(retry.ignore_connection)
        self.assertEqual(self.recorder.android_certificate_requests, {("android:emulator-5554", "Fixture_AVD")})
        self.recorder.tls_clienthello(other_host := self.hello("other.example.net", 82))
        self.assertFalse(other_host.ignore_connection)

    def test_built_in_android_retries_old_passthrough_when_capture_attaches(self):
        device = self.recorder.ports[82]
        device["avdName"] = "DeviceLoomAI_Android_16_01234567"
        host = "api.example.com"
        self.discovery.update(device["udid"], host, passthrough=True)
        self.discovery.update("simulator", host, passthrough=True)
        self.recorder.prepare_android_https(device)
        self.recorder.tls_clienthello(hello := self.hello(host, 82))
        self.assertFalse(hello.ignore_connection)
        self.assertIn((device["udid"], device["avdName"]), self.recorder.android_certificate_requests)
        self.assertFalse(self.discovery.eligible("simulator", host))

    def test_built_in_android_retries_failed_tls_with_bounded_backoff(self):
        self.recorder.ports[82]["avdName"] = "DeviceLoomAI_Android_16_01234567"
        host = "api.example.com"
        with patch("capture_service.time.monotonic") as clock:
            clock.return_value = 0
            self.recorder.tls_clienthello(first := self.hello(host, 82))
            self.recorder.tls_failed_client(first)
            self.recorder.tls_clienthello(before_retry := self.hello(host, 82))
            self.assertTrue(before_retry.ignore_connection)
            for now in (35, 160):
                clock.return_value = now
                self.recorder.tls_clienthello(retry := self.hello(host, 82))
                self.assertFalse(retry.ignore_connection)
                self.recorder.tls_failed_client(retry)
            clock.return_value = 86400
            self.recorder.tls_clienthello(after_retries := self.hello(host, 82))
            self.assertTrue(after_retries.ignore_connection)

    def test_android_pause_only_applies_to_the_selected_emulator_identity(self):
        domain = "assets.example.com"
        self.discovery.android_disabled = {"android:emulator-5554": "Fixture_AVD"}
        self.recorder.tls_clienthello(paused := self.hello(domain, 82))
        self.assertTrue(paused.ignore_connection)
        self.recorder.ports[82]["avdName"] = "Different_AVD"
        self.recorder.tls_clienthello(reused := self.hello(domain, 82))
        self.assertFalse(reused.ignore_connection)

    def test_android_remembers_a_new_host_only_after_it_gets_an_https_response(self):
        device = "android:emulator-5554"
        host = "api.example.com"
        first = self.hello(host, 82)
        self.recorder.tls_clienthello(first)
        req = SimpleNamespace(method="GET", scheme="https", pretty_host=host, pretty_url=f"https://{host}/sample",
                              headers=Headers(), raw_content=b"", http_version="HTTP/2", timestamp_start=1, timestamp_end=2)
        res = SimpleNamespace(status_code=200, reason="OK", headers=Headers(), raw_content=b"", http_version="HTTP/2",
                              timestamp_start=2, timestamp_end=3)
        flow = SimpleNamespace(id="fixture", request=req, response=None, metadata={}, websocket=None,
                               client_conn=first.context.client)
        self.recorder.record(flow)
        self.assertFalse(self.discovery.remembered)
        flow.response = res
        self.recorder.record(flow)
        self.assertEqual(list(self.discovery.remembered[device]), [host])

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


@unittest.skipUnless(find_spec("mitmproxy"), "requires the network capture environment")
class SimulatorCertificateTests(unittest.IsolatedAsyncioTestCase):
    async def test_auto_capture_prepares_ios_certificate_without_configured_domains(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            discovery = DebugHTTPSDiscovery(root / "auto-tls-scopes.json", True)
            recorder = Recorder({}, frozenset(), frozenset(), discovery)
            recorder.untrusted_ios = {"fixture"}
            state = {"iosCertificate": {}}
            with patch("capture_service.run", new_callable=AsyncMock) as run:
                await prepare_simulator_certificates(root, [{"udid": "fixture", "platform": "ios"}], recorder, state, ())
                run.assert_awaited_once_with("xcrun", "simctl", "keychain", "fixture", "add-root-cert",
                                             str(root / "ca/mitmproxy-ca-cert.pem"), timeout=12)
            self.assertEqual(state["iosCertificate"], {"fixture": "ready"})
            self.assertEqual(recorder.untrusted_ios, set())
