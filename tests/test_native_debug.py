import asyncio
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))

from native_debug import launch_native_debug
from xcode import automatic_native_reload


class NativeDebugLaunch(unittest.IsolatedAsyncioTestCase):
    def test_only_simulator_debug_apps_enable_automatic_reload(self):
        def settings(configuration, platform, kind="application"):
            return {"buildSettings": {"CONFIGURATION": configuration, "PLATFORM_NAME": platform,
                                      "PRODUCT_TYPE": "com.apple.product-type." + kind}}

        self.assertTrue(automatic_native_reload([settings("Debug", "iphonesimulator")]))
        self.assertTrue(automatic_native_reload([settings("DEBUG-QA", "iphonesimulator")]))
        self.assertFalse(automatic_native_reload([settings("Release", "iphonesimulator")]))
        self.assertFalse(automatic_native_reload([settings("Debug", "iphoneos")]))
        self.assertFalse(automatic_native_reload([settings("Debug", "iphonesimulator", "framework")]))
        self.assertFalse(automatic_native_reload([settings("Debug", "iphonesimulator"), settings("Release", "iphonesimulator")]))

    async def test_launch_only_accepts_the_selected_process_receipt(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            caches = root / "Library" / "Caches"
            caches.mkdir(parents=True)
            receipt = caches / "DeviceLoomNativeDebug.json"
            receipt.write_text('{"stage":"ready","pid":24,"session":"stale"}')
            calls = []

            async def run(*args, **options):
                calls.append((args, options))
                if "get_app_container" in args:
                    return str(root).encode()
                env = options["env"]
                nonce = env["SIMCTL_CHILD_DEVICELOOM_NATIVE_DEBUG"]
                self.assertEqual(env["SIMCTL_CHILD_DYLD_INSERT_LIBRARIES"], str(root / "plugin"))
                self.assertEqual(env["SIMCTL_CHILD_INJECTION_DIRECTORIES"], str(root / "project"))
                async def acknowledge():
                    await asyncio.sleep(0.07)
                    receipt.write_text(json.dumps({"pid":42, "session":nonce, "stage":"ready"}))
                asyncio.create_task(acknowledge())
                return b"com.example.app: 42\n"

            result = await launch_native_debug(run, "5A427700-484B-41A5-AAB3-C9C2528F3048", "com.example.app",
                                               root / "project", root / "plugin", root / "log.xcactivitylog")
            self.assertEqual(result["pid"], 42)
            self.assertIn("--terminate-running-process", calls[-1][0])
