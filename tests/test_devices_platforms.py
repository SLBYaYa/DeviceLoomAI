import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
from device_backend import android_devices, app_action, capture, physical_devices
from devices import canonical_device, Leases, target_id


class DeviceLockContracts(unittest.TestCase):
    def test_external_devices_share_only_the_intended_lock(self):
        with tempfile.TemporaryDirectory() as folder:
            first, second = (Leases(Path(folder)) for _ in range(2))
            try:
                phone = first.claim("iphone:00008100-abcdef1234567890")
                self.assertEqual(phone, "iphone:00008100-ABCDEF1234567890")
                with self.assertRaisesRegex(ValueError, "another session"):
                    second.claim(phone)
                serial = first.claim("android:Pixel_8:5555")
                self.assertEqual(target_id(serial), "Pixel_8:5555")
                with self.assertRaisesRegex(ValueError, "another session"):
                    second.claim(serial)
                with self.assertRaises(ValueError):
                    canonical_device("android:../../escape")
                with self.assertRaises(ValueError):
                    canonical_device("iphone:simulator")
            finally:
                first.close()
                second.close()


class DeviceAdapters(unittest.IsolatedAsyncioTestCase):
    async def test_usb_capture_normalizes_the_original_frame_for_sharing_and_annotations(self):
        target = "00008100-0123456789ABCDEF"
        raw = b"\x89PNG\r\n\x1a\npanel"
        upright = b"\x89PNG\r\n\x1a\nlandscape"
        attempts = 0
        async def run(*args, **kwargs):
            nonlocal attempts
            if args[0] == "xcrun":
                self.assertEqual(args[args.index("--device") + 1], target)
                attempts += 1
                if attempts == 1:
                    raise ValueError("com.apple.dt.CoreDeviceError error 25003 (0x61AB)")
                Path(args[args.index("--destination") + 1]).write_bytes(raw)
                return b""
            self.assertEqual(args[1:], ("orient-iphone", target))
            self.assertEqual(kwargs["input_data"], raw)
            return upright
        with patch("dashboard_preview.PREVIEW", Path(sys.executable)):
            self.assertEqual(await capture(run, "iphone:" + target), upright)
            self.assertEqual(attempts, 2)
        with patch("dashboard_preview.PREVIEW", Path("/missing/preview")):
            self.assertEqual(await capture(run, "iphone:" + target), raw)

    async def test_fold_capture_retries_with_the_lit_external_panel(self):
        image = b"\x89PNG\r\n\x1a\nouter"
        run = AsyncMock(side_effect=[b"[Warning] Multiple displays were found\n" + image,
            b"Viewport INTERNAL: displayId=-1, uniqueId=local:100, port=0\n"
            b"Viewport INTERNAL: displayId=0, uniqueId=local:200, port=1\n", image])
        with patch("device_backend.tool_path", return_value="/sdk/adb"):
            self.assertEqual(await capture(run, "android:emulator-5556"), image)
            run.assert_awaited_with("/sdk/adb", "-s", "emulator-5556", "exec-out", "screencap", "-p", "-d", "200")

    async def test_android_discovery_and_targeted_operations(self):
        output = b"""List of devices attached
emulator-5554 device product:sdk model:Pixel_8 transport_id:1
USB42 device model:Handset
denied unauthorized
lost offline
"""
        run = AsyncMock(return_value=output)
        with patch("device_backend.tool_path", return_value="/sdk/adb"):
            devices = await android_devices(run)
            self.assertEqual([(r["udid"], r["kind"]) for r in devices],
                             [("android:emulator-5554", "emulator"), ("android:USB42", "device")])
            image = b"\x89PNG\r\n\x1a\nexample"
            run.return_value = image
            self.assertEqual(await capture(run, devices[1]["udid"]), image)
            run.assert_awaited_with("/sdk/adb", "-s", "USB42", "exec-out", "screencap", "-p")
            run.side_effect = [b"priority=0 isDefault=false\norg.example/.Main\n", b"Starting: Intent"]
            await app_action(run, devices[0]["udid"], "launch", "org.example")
            self.assertEqual(run.await_args_list[-2].args, ("/sdk/adb", "-s", "emulator-5554", "shell", "cmd",
                             "package", "resolve-activity", "--brief", "-a", "android.intent.action.MAIN", "-c",
                             "android.intent.category.LAUNCHER", "-p", "org.example"))
            run.assert_awaited_with("/sdk/adb", "-s", "emulator-5554", "shell", "am", "start", "-a",
                                    "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER", "-n",
                                    "org.example/.Main", timeout=180)
            with self.assertRaises(ValueError):
                await app_action(run, devices[0]["udid"], "launch", "bad id; invalid")
            run.side_effect = None
            run.return_value = b"No activity found\n"
            with self.assertRaisesRegex(ValueError, "no launcher activity"):
                await app_action(run, devices[0]["udid"], "launch", "org.example")

    async def test_coredevice_filters_virtual_unpaired_and_disconnected_devices(self):
        def item(reality="physical", state="connected", pairing="paired"):
            return {"properties": {"hardware": {"platform": "iOS", "reality": reality, "udid": "00008100-0123456789ABCDEF"},
                                   "state": {"name": "Test Phone"}, "software": {"osVersionNumber": {"stringValue": "27.2"}},
                                   "connection": {"state": state, "pairingState": pairing}}}
        data = [item(), item(reality="simulated"), item(state="disconnected"), item(pairing="unpaired")]
        async def run(*args, **kwargs):
            Path(args[-1]).write_text(json.dumps({"result": {"devices": data}}))
        records = await physical_devices(run)
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0]["udid"], "iphone:00008100-0123456789ABCDEF")
        self.assertEqual(records[0]["runtime"], "iOS 27.2")


class AndroidHierarchy(unittest.IsolatedAsyncioTestCase):
    async def test_adb_only_label_tap_and_ambiguous_result(self):
        import android_ui
        node = '<node text="Login" enabled="true" bounds="[10,24][30,44]"/>'
        calls = []
        count = 1
        async def run(*args):
            calls.append(args)
            if "exec-out" in args:
                return ("<hierarchy>" + node*count + "</hierarchy>").encode()
            return b""
        with patch("android_ui.adb", return_value="test-adb"):
            await android_ui.tap_element(run, "emulator-5554", "label", "Login")
            self.assertEqual(calls[-1], ("test-adb","-s","emulator-5554","shell","input","tap","20","34"))
            self.assertIn("rm", calls[-2])
            count = 2
            with self.assertRaisesRegex(ValueError, "found 2"):
                await android_ui.tap_element(run, "emulator-5554", "label", "Login")
            self.assertIn("rm", calls[-1])

    async def test_android_only_discovery_continues_without_xcode(self):
        from device_backend import inventory
        async def run(*args, **kwargs):
            if args[0] == "xcrun":
                raise FileNotFoundError("xcrun")
            return b"emulator-5554 device model:Pixel\n"
        with patch("device_backend.tool_path", return_value="/sdk/adb"):
            devices = await inventory(run)
        self.assertEqual([d["udid"] for d in devices], ["android:emulator-5554"])


class PhysicalSession(unittest.IsolatedAsyncioTestCase):
    async def test_device_session_routes_w3c_requests_to_the_claimed_udid(self):
        try:
            from iphone import AppiumSessions
        except ModuleNotFoundError as error:
            if error.name == "httpx":
                self.skipTest("Install agent requirements for the Appium protocol test")
            raise
        sessions = AppiumSessions()
        device = "iphone:00008101-000A0C123456001E"
        values = [{"sessionId": "test-session"}, [{"element-6066-11e4-a52e-4f735466cecf": "button"}], None, None]
        with patch.object(sessions, "request", new=AsyncMock(side_effect=values)) as request:
            await sessions.connect(device, 4723, 8200)
            self.assertEqual(request.await_args.args[2]["capabilities"]["alwaysMatch"]["appium:udid"],target_id(device))
            await sessions.tap_element(device,"id","login")
            self.assertTrue(request.await_args.args[1].endswith("/test-session/element/button/click"))
            await sessions.close(device)
            self.assertEqual(request.await_args.args[:2],("DELETE","http://127.0.0.1:4723/session/test-session"))
        self.assertFalse(sessions.sessions)


class BrowserRouting(unittest.IsolatedAsyncioTestCase):
    async def test_restores_native_context_after_failed_dom_operation(self):
        from mobile_web import use_context
        driver = AsyncMock()
        driver.command.side_effect = [["NATIVE_APP","WEBVIEW_1"], "NATIVE_APP", None, None, None]
        with self.assertRaisesRegex(ValueError, "DOM changed"):
            async with use_context(driver, "device-id", "WEBVIEW_1", "tab-a"):
                raise ValueError("DOM changed")
        self.assertEqual(driver.command.await_args.args, ("device-id","POST","/context",{"name":"NATIVE_APP"}))
        self.assertIn(("device-id","POST","/window",{"handle":"tab-a"}), [c.args for c in driver.command.await_args_list])

    async def test_rejects_native_or_unknown_context_before_mutation(self):
        from mobile_web import use_context
        for invalid in ("NATIVE_APP", "unknown"):
            driver = AsyncMock()
            driver.command.return_value = ["NATIVE_APP","WEBVIEW_1"]
            with self.assertRaises(ValueError):
                async with use_context(driver, "id", invalid):
                    self.fail("Invalid context was selected")
            self.assertEqual(driver.command.await_count, 1)


class WindowsLeaseContract(unittest.TestCase):
    def test_target_is_an_ordinary_filename_and_uses_nonblocking_byte_lock(self):
        from types import SimpleNamespace
        from unittest.mock import Mock
        import devices
        with tempfile.TemporaryDirectory() as folder:
            fake = SimpleNamespace(LK_NBLCK=2, locking=Mock())
            leases = Leases(Path(folder))
            with patch.object(devices, "os", SimpleNamespace(name="nt")), patch.object(devices, "msvcrt", fake, create=True):
                device = leases.claim("android:192.0.2.1:5555")
                fake.locking.assert_called_once_with(leases.files[device].fileno(), 2, 1)
                self.assertNotIn(":", next(Path(folder).iterdir()).name)
                leases.release(device)


class MobileWebTools(unittest.IsolatedAsyncioTestCase):
    async def test_dom_click_requires_lease_and_unique_match(self):
        from asyncio import Lock
        from collections import defaultdict
        from types import SimpleNamespace
        from mobile_web import register
        seen = {}
        class Tools:
            def tool(self):
                def save(fn):
                    seen[fn.__name__] = fn
                    return fn
                return save
        commands = []
        duplicate = False
        async def command(device, method, route, payload=None):
            commands.append((device, method, route, payload))
            if route == "/contexts":
                return ["NATIVE_APP","CHROMIUM"]
            if method == "GET" and route == "/context":
                return "NATIVE_APP"
            if route == "/elements":
                self.assertEqual(payload, {"using": "css selector", "value": "#login"})
                return [{"id": "login"}] * (2 if duplicate else 1)
        with tempfile.TemporaryDirectory() as folder:
            leases = Leases(Path(folder))
            driver = SimpleNamespace(command=command, element_id=lambda el: el["id"])
            register(Tools(), leases, defaultdict(Lock), AsyncMock(), driver)
            args = dict(device="android:emulator-5554", context="CHROMIUM", css="#login")
            with self.assertRaisesRegex(ValueError, "Claim"):
                await seen["browser_tap"](**args)
            self.assertFalse(commands)
            leases.claim(args["device"])
            try:
                await seen["browser_tap"](**args)
                self.assertIn("/element/login/click", [c[2] for c in commands])
                commands.clear()
                duplicate = True
                with self.assertRaisesRegex(ValueError, "found 2"):
                    await seen["browser_tap"](**args)
                self.assertNotIn("/element/login/click", [c[2] for c in commands])
                self.assertEqual(commands[-1][-1], {"name": "NATIVE_APP"})
            finally:
                leases.close()


class AndroidBridgeRecovery(unittest.IsolatedAsyncioTestCase):
    async def test_only_repeats_safe_reads_and_definite_pre_dispatch_failures(self):
        import server
        with patch.object(server, "tool_path", return_value="/bin/sim-use"), patch.object(server, "simuse", new_callable=AsyncMock) as simuse:
            simuse.return_value = '{"ok":false,"error":"adb is not on PATH. Set SIM_USE_ADB."}'
            self.assertIsNone(await server.android_bridge("android:QA", "tap", "--label", "OK"))
            simuse.side_effect = TimeoutError("No response after sending gesture")
            self.assertIsNone(await server.android_bridge("android:QA", "ui"))
            with self.assertRaises(TimeoutError):
                await server.android_bridge("android:QA", "tap", "--label", "OK")
