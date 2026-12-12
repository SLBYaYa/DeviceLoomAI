import asyncio
import json
import os
from pathlib import Path
import plistlib
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import AsyncMock, patch
from xml.etree import ElementTree

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
from flutter_reload import FlutterSessions
from metro import MetroSessions
from workflow_dsl import matches
from run_records import Run
from workflow_dsl import parse
from workflow_runners import gradle, maestro
from workflows import workflow
from xcode import archive_and_export, project_arguments

DEV = "00000000-0000-0000-0000-000000000001"
PHONE = "iphone:00000001-0000000000000001"
ANDROID = "android:emulator-5554"


class Workflows(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.tmp = TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name).resolve()
        self.root = self.base / "runs"
        e = patch.dict(os.environ, {"SIMGRID_RUNS": str(self.root)})
        e.start()
        self.addCleanup(e.stop)
        self.calls = []

    async def run_backend(self, *args, **kwargs):
        self.calls.append((args, kwargs))
        if "screenshot" in args:
            Path(args[args.index("--output") + 1]).write_bytes(b"png")
        if "ui" in args:
            return json.dumps({"data": {"entries": [{"label": "Submit", "identifier": "send"}]}}).encode()
        return b""

    async def test_validated_steps_capture_and_fail(self):
        path = self.base / "sample.mob"
        path.write_text('tap "Submit"\nassert_exists id:send\nassert_exists "Missing" timeout:0\ntap "Never"')
        with self.assertRaisesRegex(ValueError, "Step 3"):
            await workflow(self.run_backend, DEV, path, screenshots=False)
        directory, = self.root.iterdir()
        data = json.loads((directory / "run.json").read_text())
        self.assertEqual(data["status"], "failed")
        self.assertEqual([s["status"] for s in data["steps"]], ["passed", "passed", "failed"])
        self.assertEqual(data["steps"][-1]["artifacts"], {"ui": "0003-ui.json", "screen": "0003-screen.png"})
        self.assertEqual(ElementTree.parse(directory / "junit.xml").getroot().get("failures"), "1")
        self.assertTrue(all(DEV in args for args, _ in self.calls))
        self.assertFalse(any("Never" in args for args, _ in self.calls))

    async def test_parse_error_has_no_side_effects(self):
        path = self.base / "invalid.mob"
        path.write_text('tap "Submit"\nunknown_option "bad"')
        with self.assertRaisesRegex(ValueError, "Step 2"):
            await workflow(self.run_backend, DEV, path)
        self.assertEqual(self.calls, [])
        path.write_text('type "Email" → "hello"\nwait_for ~"Welcome" timeout:40')
        self.assertEqual(parse(path)[0][1]["predicate"], {"text": "Email"})
        self.assertEqual(parse(path)[1][1]["timeout_ms"], 40)

    async def test_planner_uses_new_tree_between_actions(self):
        path = self.base / "welcome.mobflow"
        path.write_text("act: submit")
        observed = []
        async def run(*args, **kw):
            if args[0] == "/planner":
                state = json.loads(kw["input_data"])
                observed.append(state)
                if state["prior_actions"]:
                    return b'{"done":true}'
                return b'{"action":"tap","predicate":{"text":"Submit"}}'
            return await self.run_backend(*args, **kw)
        with patch.dict(os.environ, {"SIMGRID_FLOW_PLANNER": "/planner"}):
            result = await workflow(run, DEV, path, screenshots=False, planner="external")
        self.assertEqual(result["status"], "passed")
        self.assertEqual(len(observed), 2)
        self.assertEqual(observed[1]["ui"][0]["label"], "Submit")

    async def test_nested_text_blocks_skip_retry_and_budget(self):
        path = self.base / "nested.mob"
        path.write_text('if_exists id:send {\nrepeat 2 times {\ntap "Submit"\n}\n} else {\ntap "Never"\n}\n'
                        'assert_exists "Missing" on_fail:retry retries:2 retry_delay:0\n')
        with self.assertRaisesRegex(ValueError, "Missing"):
            await workflow(self.run_backend, DEV, path, screenshots=False)
        self.assertEqual(sum(args[1] == "tap" for args, _ in self.calls), 2)
        self.assertFalse(any("Never" in args for args, _ in self.calls))
        path.write_text('assert_exists "Missing" on_fail:skip\ncheckpoint "after skip"')
        data = await workflow(self.run_backend, DEV, path, screenshots=False)
        self.assertEqual([s["status"] for s in data["steps"]], ["skipped", "passed"])
        path.write_text('repeat while "Submit" max:2 {\ncheckpoint "seen"\n}')
        with self.assertRaisesRegex(ValueError, "max_iterations"):
            await workflow(self.run_backend, DEV, path, screenshots=False)
        path.write_text('if_exists "Submit" {\ntap "Continue"')
        with self.assertRaisesRegex(ValueError, "Missing closing brace"):
            parse(path)

    async def test_qualified_predicate_selects_alias_on_ios(self):
        path = self.base / "predicates.mob"
        path.write_text('tap "Welcome" type:Button index:1')
        async def backend(*args, **kwargs):
            if args[1] == "ui":
                row = {"role":"Button", "label":"Welcome", "uniqueId":"next", "aliases":{"at":4}}
                return json.dumps({"data":{"entries":[row, {**row, "aliases":{"at":5}}]}}).encode()
            return await self.run_backend(*args, **kwargs)
        await workflow(backend, DEV, path, screenshots=False)
        self.assertTrue(any("@5" in args for args, _ in self.calls))
        self.assertTrue(matches([{"uniqueId":"next"}], {"accessibility_id":"next"}))

    async def test_metro_protocol_fixture_starts_and_releases(self):
        sessions = MetroSessions()
        (self.base / "package.json").write_text("{}")
        executable = self.base / "node_modules/.bin/expo"
        executable.parent.mkdir(parents=True)
        executable.write_text(
            "#!/usr/bin/env python3\nfrom http.server import BaseHTTPRequestHandler,HTTPServer\nimport sys\n"
            "class H(BaseHTTPRequestHandler):\n def do_GET(self):\n"
            "  self.send_response(200); self.end_headers(); self.wfile.write(b'packager-status:running')\n"
            "HTTPServer(('127.0.0.1',int(sys.argv[sys.argv.index('--port')+1])),H).serve_forever()\n")
        executable.chmod(0o700)
        try:
            running = await sessions.start(self.run_backend, DEV, self.base, "expo", 0, False)
            self.assertEqual(running["status"], "running")
            self.assertGreater(running["port"], 0)
            with self.assertRaisesRegex(ValueError, "existing"):
                await sessions.start(self.run_backend, DEV, self.base, "expo", 0, False)
        finally:
            stopped = await sessions.stop(DEV)
        self.assertEqual(stopped["status"], "passed")
        self.assertIsNone(await sessions.stop(DEV))

    async def test_maestro_targets_one_device(self):
        path = self.base / "login.yaml"
        path.touch()
        record = Run("workflow", path.name, ANDROID)
        with patch("workflow_runners.logged_command", new_callable=AsyncMock) as execute:
            await maestro(record, path, ANDROID)
        args = execute.await_args.args[0]
        self.assertEqual(args[:4], ["maestro", "--device", "emulator-5554", "test"])
        self.assertIn(record.path / "maestro.xml", args)

    async def test_gradle_installs_only_matching_apk_on_claimed_serial(self):
        gradlew = self.base / "gradlew"
        gradlew.touch(mode=0o700)
        directory = self.base / "app/build/outputs/apk/debug"
        directory.mkdir(parents=True)
        apk = directory / "app-debug.apk"
        apk.touch()
        (directory / "output-metadata.json").write_text(json.dumps({
            "variantName": "debug", "applicationId": "example.test",
            "elements": [{"outputFile": apk.name, "filters": []}]}))
        record = Run("android-build", "fixture", ANDROID)
        run = AsyncMock(side_effect=[b"example.test/.Main\n", b"Starting: Intent"])
        with patch("workflow_runners.logged_command", new_callable=AsyncMock) as execute:
            await gradle(run, record, self.base, ANDROID, "app", "debug", False, "example.test")
            self.assertEqual(execute.await_args_list[0].kwargs["env"]["ANDROID_SERIAL"], "emulator-5554")
            self.assertEqual(execute.await_args_list[1].args[0][1:], ["-s", "emulator-5554", "install", "-r", apk])
            self.assertEqual(run.await_args.args[-2:], ("-n", "example.test/.Main"))
            self.assertIn("am", run.await_args.args)
            await gradle(run, record, self.base, ANDROID, "app", "debug", True, "")
            self.assertEqual(execute.await_args.args[0][-1], ":app:connectedDebugAndroidTest")

    async def test_apple_destinations_and_local_only_export(self):
        project = self.base / "Example.xcodeproj"
        project.mkdir()
        self.assertEqual(project_arguments(project, "Example", PHONE)[-1], "platform=iOS,id=" + PHONE[7:])
        self.assertEqual(project_arguments(project, "Example", DEV)[-1], "platform=iOS Simulator,id=" + DEV)
        options = self.base / "Export.plist"
        options.write_bytes(plistlib.dumps({"destination": "upload"}))
        with self.assertRaisesRegex(ValueError, "destination=export"):
            await archive_and_export(project, "Example", options)

    async def test_flutter_fails_when_daemon_rejects_reload(self):
        executable = self.base / "flutter"
        executable.write_text(
            "#!/usr/bin/env python3\nimport json,sys\n"
            "print(json.dumps([{'event':'app.started','params':{'appId':'my-app'}}]),flush=True)\n"
            "for line in sys.stdin:\n"
            " req=json.loads(line)[0]; method=req['method']; assert req['params']['appId']=='my-app'\n"
            " result={'code':1,'message':'compile failed'} if method=='app.restart' else True\n"
            " print(json.dumps([{'id':req['id'],'result':result}]),flush=True)\n"
            " if method=='app.detach': break\n")
        executable.chmod(0o700)
        (self.base / "pubspec.yaml").touch()
        sessions = FlutterSessions()
        with patch.dict(os.environ, {"PATH":str(self.base)+os.pathsep+os.environ["PATH"]}):
            try:
                result = await sessions.operation(DEV, self.base, launch=True)
                self.assertEqual(result["status"], "passed")
                with self.assertRaisesRegex(ValueError, "compile failed"):
                    await sessions.operation(DEV, self.base)
            finally:
                await sessions.stop(DEV)
        self.assertNotIn(DEV, sessions.active)


if __name__ == "__main__":
    unittest.main()
