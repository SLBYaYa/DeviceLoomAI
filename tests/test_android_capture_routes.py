from importlib.util import find_spec
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
if find_spec("mitmproxy"):
    from mitmproxy.test import tflow

    from capture_service import AndroidRoutes, Recorder


@unittest.skipUnless(find_spec("mitmproxy"), "requires the network capture environment")
class AndroidCaptureRouteTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.serial = "emulator-5554"
        self.avd = "DeviceLoomAI_Android_16_5d944d2a"
        self.settings = {"http_proxy": "127.0.0.1:52167", "global_http_proxy_host": "127.0.0.1",
                         "global_http_proxy_port": "52167"}
        self.reverse = {}
        self.accepts_connections = False
        self.routes = AndroidRoutes(Path(self.enterContext(TemporaryDirectory())))
        self.enterContext(patch.object(self.routes, "command", side_effect=self.adb_command))

    async def adb_command(self, serial, *args):
        self.assertEqual(serial, self.serial)
        match args:
            case ("shell", "settings", "get", "global", key):
                return self.settings.get(key, "null")
            case ("shell", "settings", "put", "global", key, value):
                self.settings[key] = value
            case ("shell", "settings", "delete", "global", key):
                self.settings.pop(key, None)
            case ("emu", "avd", "name"):
                return self.avd + "\nOK"
            case ("shell", command) if command.startswith("nc "):
                if not self.accepts_connections:
                    raise ValueError("nc: connect: Connection refused")
            case ("reverse", "--list"):
                return "\n".join(f"host {source} {target}" for source, target in self.reverse.items())
            case ("reverse", "--no-rebind", source, target):
                self.reverse[source] = target
            case ("reverse", "--remove", source):
                del self.reverse[source]
            case _:
                self.fail(f"Unexpected ADB command: {args!r}")

    async def test_managed_emulator_recovers_orphaned_loopback_route(self):
        await self.routes.add(self.serial, 52300)
        self.assertEqual(self.settings["http_proxy"], "127.0.0.1:52300")
        self.assertEqual(self.reverse, {"tcp:52300": "tcp:52300"})
        self.assertTrue(await self.routes.restore(self.serial))
        self.assertEqual(self.settings["http_proxy"], ":0")
        self.assertEqual(self.reverse, {})

    async def test_existing_routes_are_preserved(self):
        scenarios = [
            ({"http_proxy": "proxy.example.test:52167", "global_http_proxy_host": "proxy.example.test"}, {}, False, self.avd),
            ({}, {"tcp:52167": "tcp:52168"}, False, self.avd),
            ({}, {}, True, self.avd),
            ({}, {}, False, "External_AVD"),
            ({"global_proxy_pac_url": "http://proxy.example.test/config.pac"}, {}, False, self.avd),
        ]
        initial = self.settings.copy()
        for settings, reverse, listening, avd in scenarios:
            with self.subTest(settings=settings, reverse=reverse, listening=listening, avd=avd):
                self.settings = initial | settings
                expected = self.settings.copy()
                self.reverse = reverse.copy()
                self.accepts_connections = listening
                self.avd = avd
                with self.assertRaisesRegex(ValueError, "设备已有代理设置"):
                    await self.routes.add(self.serial, 52300)
                self.assertEqual(self.settings, expected)
                self.assertEqual(self.reverse, reverse)
                self.assertEqual(self.routes.entries, {})

    async def test_local_probe_bypasses_app_filters_and_is_not_recorded(self):
        flow = tflow.tflow()
        port = flow.client_conn.sockname[1]
        device = {"udid": self.serial, "platform": "android", "kind": "emulator"}
        recorder = Recorder({port: device}, {"app.example.test"}, set(), None)
        recorder.probe_path = "/.deviceloom-capture-check/test"
        flow.request.url = "http://127.0.0.1:1" + recorder.probe_path
        flow.response = None
        await recorder.requestheaders(flow)
        self.assertIsNotNone(flow.response)
        self.assertEqual(flow.response.status_code, 204)
        recorder.record(flow)
        self.assertFalse(recorder.pending)

    async def test_checks_retry_and_verify_a_recreated_reverse(self):
        route = {"udid": "android:" + self.serial, "port": 52300}
        with patch.object(self.routes, "probe", side_effect=[False, True, True]) as probe:
            await self.routes.connect(route, "/check")
            self.assertEqual(route["check"], "failed")
            await self.routes.connect(route, "/check")
            self.assertEqual(route["check"], "passed")
            await self.routes.connect(route, "/check")
            self.reverse.clear()
            await self.routes.connect(route, "/check")
            self.assertEqual(self.reverse, {"tcp:52300": "tcp:52300"})
            self.assertEqual(route["check"], "passed")
            self.assertEqual(probe.await_count, 3)
