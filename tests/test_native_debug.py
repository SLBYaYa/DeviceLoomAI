import asyncio
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))

from native_debug import launch_native_debug
from native_refresh import changes, snapshot, state_path, verify_refresh
from xcode import automatic_native_reload


class NativeDebugLaunch(unittest.IsolatedAsyncioTestCase):
    def test_new_locals_stay_hot_but_a_multiline_method_signature_rebuilds(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "Card.swift"
            original = 'class Card {\n  func label(\n    name: String\n  ) -> String {\n    return name\n  }\n}\n'
            source.write_text(original)
            before = snapshot(root)
            before["README.md"] = {"stamp": [1, 1, 1, 1]}
            updated = original.replace("    return name", '    let display = "{ " + name\n    return display')
            source.write_text(updated)
            after = snapshot(root, before)
            hot, rebuild = changes(before, after)
            self.assertEqual(list(hot), ["Card.swift"])
            self.assertEqual(rebuild, [])
            source.write_text(updated.replace("name: String", "name: Int"))
            self.assertEqual(changes(after, snapshot(root, after)), ({}, ["Card.swift"]))

    async def test_ui_verification_waits_for_the_app_and_preserves_the_draft(self):
        draft = {"uniqueId": "preview.draft", "value": "unsent", "frame": {"x": 16, "y": 120}}
        foreground = {"appPackage": "example.preview", "entries": [draft], "outline": "unsent"}
        background = {"appPackage": "com.apple.springboard", "entries": [], "outline": "Home"}
        run = AsyncMock(side_effect=[json.dumps({"data": data}).encode() for data in (background, foreground)])
        result = await verify_refresh(run, "5A427700-484B-41A5-AAB3-C9C2528F3048", expect=None,
                                      appear=None, disappear="preview.banner", preserve="preview.draft",
                                      before=draft, bundle="example.preview")
        self.assertEqual(result["checks"], {"target_app_visible": True, "disappeared": True, "preserved": True})
        self.assertTrue(result["matched"])

    def test_removing_a_visibility_assignment_from_the_installed_build_rebuilds(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "Card.swift"
            source.write_text("class Card {\n  func layout() {\n    plusButton.isHidden = true\n  }\n}\n")
            before = snapshot(root)
            writes = before["Card.swift"]["ui_writes"]
            self.assertEqual(writes, ["plusButton.isHidden"])
            source.write_text("class Card {\n  func layout() {\n  }\n}\n")
            after = snapshot(root, before)
            self.assertEqual(changes(before, after, {"Card.swift": writes}), ({}, ["Card.swift"]))
            self.assertEqual(list(changes(before, after, {})[0]), ["Card.swift"])

    def test_refresh_routes_body_edits_and_structural_changes(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "Card.swift"
            source.write_text('class Card {\n    func label() -> String { "first" }\n}\n')
            baseline = snapshot(root)
            source.write_text('class Card {\n    func label() -> String { "second" }\n}\n')
            updated = snapshot(root, baseline)
            hot, rebuild = changes(baseline, updated)
            self.assertEqual(list(hot), ["Card.swift"])
            self.assertEqual(rebuild, [])
            source.write_text('class Card {\n    var counter: Int = 0\n    func label() -> String { "third" }\n}\n')
            (root / "Info.plist").write_text("new resource")
            self.assertEqual(changes(updated, snapshot(root, updated)), ({}, ["Card.swift", "Info.plist"]))
            self.assertNotEqual(state_path("5A427700-484B-41A5-AAB3-C9C2528F3048"),
                                state_path("8CA89746-6680-4424-913E-422B0DC382BA"))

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
