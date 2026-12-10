import asyncio
from collections import defaultdict
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import AsyncMock, patch
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
from device_matrix import execute_matrix
from devices import Leases
from run_records import Run, RunFailure


IOS = "00000000-0000-0000-0000-000000000001"
ANDROID = "android:emulator-5554"


class DeviceMatrixTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        workspace = tempfile.TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        self.root = Path(workspace.name).resolve()
        self.workflow = self.root / "launch.mob"
        self.workflow.write_text("checkpoint ready\n")
        environment = patch.dict(os.environ, {"SIMGRID_RUNS": str(self.root / "runs")})
        environment.start()
        self.addCleanup(environment.stop)
        self.leases = Leases(self.root / "leases")
        self.addCleanup(self.leases.close)
        self.queues = defaultdict(asyncio.Lock)
        self.close_controls = AsyncMock()
        self.inventory = patch("device_matrix.inventory", AsyncMock(return_value=[{"udid": IOS}, {"udid": ANDROID}]))
        self.inventory.start()
        self.addCleanup(self.inventory.stop)

    async def matrix(self, targets, **options):
        return await execute_matrix(AsyncMock(), self.leases, self.queues, self.close_controls,
                                    str(self.workflow), targets, **options)

    async def test_parallel_mixed_targets_report_first_failure_and_preserve_existing_lease(self):
        self.leases.claim(IOS)
        arrived = set()
        both_running = asyncio.Event()

        async def workflow(run, device, path, **options):
            self.assertEqual(Path(path), self.workflow)
            self.assertEqual(options["params"], {"account": "qa"})
            self.assertEqual(options["bundle_id"], "local.qa" if device == IOS else "org.example.qa")
            self.assertTrue(self.queues[device].locked())
            arrived.add(device)
            if len(arrived) == 2:
                both_running.set()
            await asyncio.wait_for(both_running.wait(), timeout=2)
            child = Run("workflow", "launch", device)
            if device == ANDROID:
                screen = child.path / "0002-screen.png"
                screen.write_bytes(b"matrix fixture screenshot")
                child.data["steps"] = [
                    {"name": "launch", "status": "passed", "line": 1, "artifacts": {}},
                    {"name": "assert_exists", "status": "failed", "line": 2, "step_id": "screen_ready",
                     "error": "Expected the destination", "artifacts": {"screen": screen.name}},
                ]
                child.finish("failed", "Missing screen")
                raise RunFailure("Missing screen", child)
            child.finish("passed")
            return child.result()

        with patch("device_matrix.workflow", workflow), patch("device_matrix.app_action", AsyncMock()):
            result = await self.matrix([{"device": IOS, "app": "local.qa"}, {"device": ANDROID, "app": "org.example.qa"}],
                                       params={"account": "qa"}, parallelism=2)

        self.assertEqual(result["status"], "failed")
        self.assertEqual([(item["device"], item["status"]) for item in result["devices"]],
                         [(IOS, "passed"), (ANDROID, "failed")])
        first_failure = result["devices"][1]["first_failure"]
        self.assertEqual((first_failure["stage"], first_failure["line"], first_failure["step_id"]),
                         ("workflow", 2, "screen_ready"))
        self.assertTrue(Path(first_failure["artifacts"]["screen"]).is_file())
        self.assertEqual(Path(result["directory"]).joinpath("run.json").is_file(), True)
        self.assertEqual(set(self.leases.files), {IOS})
        self.close_controls.assert_awaited_once_with(ANDROID)

    async def test_build_or_install_and_do_not_start_workflow_after_build_failure(self):
        project = self.root / "Demo.xcodeproj"
        project.mkdir()
        apk = self.root / "check.apk"
        apk.touch()
        async def failed_build(*args, **kwargs):
            child = Run("build", "Demo", IOS)
            child.data["artifacts"]["log"] = "xcodebuild.log"
            child.path.joinpath("xcodebuild.log").write_text("Compiler failed")
            child.finish("failed", "compiler failed")
            raise RunFailure("compiler failed", child)

        workflow = AsyncMock(return_value={"status": "passed"})
        with patch("device_matrix.build_ios", failed_build), patch("device_matrix.workflow", workflow), \
                patch("device_matrix.app_action", AsyncMock()) as app, patch("device_matrix.capture", AsyncMock()):
            result = await self.matrix([{"device": IOS, "project": str(project), "scheme": "Demo"},
                                        {"device": ANDROID, "artifact": str(apk), "app": "org.example"}])
        first_failure = result["devices"][0]["first_failure"]
        self.assertEqual(first_failure["stage"], "build")
        self.assertTrue(Path(first_failure["artifacts"]["log"]).is_file())
        workflow.assert_awaited_once()
        self.assertEqual(workflow.await_args.args[1], ANDROID)
        self.assertEqual([(entry.args[1], entry.args[2], entry.args[3]) for entry in app.await_args_list],
                         [(ANDROID, "install", str(apk)), (ANDROID, "launch", "org.example")])
        self.assertFalse(self.leases.files)

    async def test_cancellation_releases_only_matrix_owned_targets(self):
        self.leases.claim(IOS)
        starting = asyncio.Event()

        async def workflow(run, device, path, **options):
            if device == ANDROID:
                starting.set()
            await asyncio.Future()

        with patch("device_matrix.workflow", workflow):
            pending = asyncio.create_task(self.matrix([{"device": IOS}, {"device": ANDROID}]))
            await asyncio.wait_for(starting.wait(), timeout=2)
            pending.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await pending

        self.assertEqual(set(self.leases.files), {IOS})
        self.close_controls.assert_awaited_once_with(ANDROID)
        report, = (self.root / "runs").glob("matrix-*/run.json")
        self.assertEqual(json.loads(report.read_text())["status"], "cancelled")

    async def test_duplicate_devices_are_rejected_before_claiming(self):
        with self.assertRaisesRegex(ValueError, "distinct"):
            await self.matrix([{"device": ANDROID}, {"device": ANDROID}])
        self.assertFalse(self.leases.files)

    async def test_failed_evidence_capture_does_not_mask_the_test_failure(self):
        with patch("device_matrix.workflow", AsyncMock(side_effect=ValueError("Test rejected"))), \
                patch("device_matrix.capture", AsyncMock(side_effect=RuntimeError("Backend unavailable"))):
            result = await self.matrix([{"device": IOS}])
        first_failure = result["devices"][0]["first_failure"]
        self.assertEqual(first_failure["error"], "Test rejected")
        self.assertEqual(first_failure["capture_errors"], {"capture": "Backend unavailable"})
        self.assertFalse(self.leases.files)

    async def test_builds_forward_installed_app_to_the_workflow(self):
        project = self.root / "Demo.xcodeproj"
        project.mkdir()
        android_project = self.root / "android"
        android_project.mkdir()
        build_ios = AsyncMock(return_value={"bundle_id": "local.demo"})
        build_android = AsyncMock(return_value={"status": "passed"})
        workflow = AsyncMock(return_value={"status": "passed"})
        with patch("device_matrix.build_ios", build_ios), patch("device_matrix.android", build_android), \
                patch("device_matrix.workflow", workflow):
            result = await self.matrix([{"device": IOS, "project": str(project), "scheme": "Demo"},
                                        {"device": ANDROID, "project": str(android_project),
                                         "module": "mobile:app", "variant": "release", "app": "org.example"}])
        self.assertEqual(result["status"], "passed")
        self.assertEqual(build_android.await_args.args[1:],
                         (ANDROID, str(android_project), "mobile:app", "release", "org.example"))
        self.assertEqual({call.args[1]: call.kwargs["bundle_id"] for call in workflow.await_args_list},
                         {IOS: "local.demo", ANDROID: "org.example"})
