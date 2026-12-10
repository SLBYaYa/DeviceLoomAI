import asyncio
import json
import sys
import tempfile
import unittest
from collections import defaultdict
from pathlib import Path
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
import device_fixtures as fixtures
import visual_regression as visual
from device_backend import tool_path
from devices import Leases


IOS = "6D8C95ED-8985-3924-E525-B5D3472EBFA0"
CLONE = "7D8C95ED-8985-3924-E525-B5D3472EBFA0"
ANDROID = "android:emulator-5558"


class Tools:
    def tool(self):
        def register(func):
            setattr(self, func.__name__, func)
            return func
        return register


class DeviceFixtureTests(unittest.IsolatedAsyncioTestCase):
    async def test_restore_confirms_avd_name_and_pins_console_commands(self):
        async def run(*args, **kwargs):
            if args[-1] == "name":
                return b"fixture-avd\r\nOK\r\n"
            if args[-2:] == ("snapshot", "list"):
                return b"ID        TAG                VM SIZE   DATE\r\n--        signed-in          6M     2026-12-10\r\nOK\r\n"
            return b"OK\r\n"

        run = AsyncMock(side_effect=run)
        with tempfile.TemporaryDirectory() as temp, patch("device_fixtures.adb", return_value="adb"):
            tools, leases = Tools(), Leases(Path(temp))
            self.addCleanup(leases.close)
            fixtures.register(tools, leases, defaultdict(asyncio.Lock), run)
            leases.claim(ANDROID)
            self.assertEqual((await tools.list_android_snapshots(ANDROID))["snapshots"], ["signed-in"])
            with self.assertRaisesRegex(ValueError, "already exists"):
                await tools.save_android_snapshot(ANDROID, "signed-in")
            with self.assertRaisesRegex(ValueError, "confirm_replace_guest_state"):
                await tools.restore_android_snapshot(ANDROID, "signed-in", "fixture-avd")
            with self.assertRaisesRegex(ValueError, "AVD name"):
                await tools.restore_android_snapshot(ANDROID, "signed-in", "other-avd", True)
            self.assertNotIn("load", [arg for call in run.await_args_list for arg in call.args])
            restored = await tools.restore_android_snapshot(ANDROID, "signed-in", "fixture-avd", True)
            self.assertEqual(restored["device"], ANDROID)
            self.assertEqual(restored["avd"], "fixture-avd")
            run.assert_any_await("adb", "-s", "emulator-5558", "emu", "avd", "snapshot", "load", "signed-in", timeout=180)
            self.assertTrue(all(call.args[:3] == ("adb", "-s", "emulator-5558") for call in run.await_args_list))

    async def test_adb_console_failure_and_non_emulator_are_rejected(self):
        run = AsyncMock(side_effect=[b"fixture-avd\r\nOK\r\n", b"KO: snapshot storage error\r\n"])
        with tempfile.TemporaryDirectory() as temp, patch("device_fixtures.adb", return_value="adb"):
            tools, leases = Tools(), Leases(Path(temp))
            self.addCleanup(leases.close)
            fixtures.register(tools, leases, defaultdict(asyncio.Lock), run)
            for device in (ANDROID, "android:ABCD", IOS):
                leases.claim(device)
            with self.assertRaisesRegex(ValueError, "local Android emulator"):
                await tools.list_android_snapshots("android:ABCD")
            with self.assertRaisesRegex(ValueError, "local Android emulator"):
                await tools.list_android_snapshots(IOS)
            run.assert_not_awaited()
            with self.assertRaisesRegex(ValueError, "snapshot storage error"):
                await tools.list_android_snapshots(ANDROID)

    async def test_ios_clones_only_a_shutdown_source_and_sets_up_new_device(self):
        info = {"udid": IOS, "state": "Booted", "isAvailable": True}

        async def run(*args, **kwargs):
            if args[2] == "list":
                return json.dumps({"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-18-6": [info]}}).encode()
            return CLONE.encode() if args[2] == "clone" else b""

        run = AsyncMock(side_effect=run)
        with tempfile.TemporaryDirectory() as temp:
            tools, leases = Tools(), Leases(Path(temp))
            self.addCleanup(leases.close)
            fixtures.register(tools, leases, defaultdict(asyncio.Lock), run)
            leases.claim(IOS)
            with self.assertRaisesRegex(ValueError, "Shut down"):
                await tools.clone_ios_fixture(IOS, "Fixture QA")
            self.assertEqual(run.await_count, 1)
            info["state"] = "Shutdown"
            setup_file = Path(temp) / "setup.mob"
            setup_file.write_text("# fixture setup")
            with patch("device_fixtures.workflow", new_callable=AsyncMock, return_value={"id": "run"}) as setup:
                result = await tools.clone_ios_fixture(IOS, "Fixture QA", setup_workflow=str(setup_file))
            self.assertEqual(result["device"], CLONE)
            self.assertEqual(result["setup"]["id"], "run")
            setup.assert_awaited_once_with(run, CLONE, str(setup_file.resolve()))
            run.assert_any_await("xcrun", "simctl", "clone", IOS, "Fixture QA", timeout=180)
            run.assert_any_await("xcrun", "simctl", "bootstatus", CLONE, "-b", timeout=240)
            self.assertEqual(set(leases.files), {IOS})
            leases.release(IOS)
            self.assertEqual((await tools.list_ios_fixture_templates())[0]["device"], IOS)
            result = await tools.clone_ios_fixture(IOS, "Fresh QA", boot=False)
            self.assertEqual(result["state"], "Shutdown")
            self.assertEqual(leases.files, {})


class VisualBaselineTests(unittest.IsolatedAsyncioTestCase):
    def test_masks_tolerance_and_image_dimensions(self):
        baseline = bytes([0, 0, 0] * 4)
        current = bytes([10, 0, 0, 9, 0, 0, 255, 0, 0, 0, 0, 0])
        result, highlight = visual.compare_rgb(baseline, current, 2, 2, 9, [[0, 1, 1, 1]])
        self.assertEqual(result["changed_pixels"], 1)
        self.assertEqual(result["compared_pixels"], 3)
        self.assertEqual(result["bounds"], [0, 0, 1, 1])
        self.assertEqual(highlight[:3], bytes([255, 55, 80]))
        self.assertEqual(highlight[6:9], bytes([48, 48, 48]))
        with self.assertRaisesRegex(ValueError, "entire image"):
            visual.compare_rgb(baseline, current, 2, 2, 9, [[0, 0, 2, 2]])
        with self.assertRaisesRegex(ValueError, "outside"):
            visual.compare_rgb(baseline, current, 2, 2, 9, [[0, 0, 2, 3]])

    async def test_matrix_reuses_device_leases_and_reports_each_result(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            tools, leases = Tools(), Leases(root / "leases")
            self.addCleanup(leases.close)
            leases.claim(IOS)
            leases.claim(ANDROID)
            run = AsyncMock()
            visual.register(tools, leases, defaultdict(asyncio.Lock), run)
            targets = [{"device": IOS, "preset": "ios"},
                       {"device": ANDROID, "preset": "android", "masks": [[1, 2, 3, 4]]}]
            with patch.dict("os.environ", {"SIMGRID_RUNS": str(root / "runs")}), patch(
                "visual_regression.compare_baseline", new_callable=AsyncMock,
                side_effect=[{"status": "passed"}, ValueError("No baseline")]
            ) as compare:
                result = await tools.compare_visual_matrix("checkout", targets)
            self.assertEqual(result["status"], "failed")
            self.assertEqual([entry["status"] for entry in result["results"]], ["passed", "failed"])
            self.assertEqual(result["results"][1]["device"], ANDROID)
            self.assertEqual(result["results"][1]["error"], "No baseline")
            compare.assert_any_await(run, ANDROID, "checkout", "android", 0.001, 8, [[1, 2, 3, 4]])
            self.assertEqual(set(leases.files), {IOS, ANDROID})

    @unittest.skipUnless(tool_path("ffmpeg"), "FFmpeg is required for integration test")
    async def test_baseline_captured_and_diff_saved_for_failed_and_passing_cases(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)

            async def run(*args, **kwargs):
                process = await asyncio.create_subprocess_exec(*args, stdout=asyncio.subprocess.PIPE,
                                                                stderr=asyncio.subprocess.PIPE)
                out, error = await process.communicate()
                if process.returncode:
                    raise ValueError(error.decode())
                return out

            tools, leases = Tools(), Leases(root / "leases")
            self.addCleanup(leases.close)
            leases.claim(IOS)
            visual.register(tools, leases, defaultdict(asyncio.Lock), run)
            initial = visual.rgb_png(2, 2, bytes([20, 20, 20] * 4))
            changed = visual.rgb_png(2, 2, bytes([20, 20, 20] * 3 + [255, 255, 255]))
            with patch.dict("os.environ", {"SIMGRID_RUNS": str(root / "runs")}), patch(
                "visual_regression.capture", new_callable=AsyncMock, side_effect=[initial, changed, changed]
            ):
                saved = await tools.save_visual_baseline(IOS, "checkout", "iphone-light")
                self.assertTrue(Path(saved["baseline"]).is_file())
                with self.assertRaisesRegex(ValueError, "already exists"):
                    await tools.save_visual_baseline(IOS, "checkout", "iphone-light")
                failed = await tools.compare_visual_baseline(IOS, "checkout", "iphone-light")
                passed = await tools.compare_visual_baseline(
                    IOS, "checkout", "iphone-light", masks=[[1, 1, 1, 1]])
                self.assertEqual(failed["status"], "failed")
                self.assertEqual(passed["status"], "passed")
                self.assertEqual(failed["comparison"]["changed_pixels"], 1)
                directory = Path(failed["directory"])
                self.assertTrue((directory / failed["artifacts"]["visual_diff"]).is_file())
                self.assertTrue((directory / "junit.xml").is_file())


if __name__ == "__main__":
    unittest.main()
