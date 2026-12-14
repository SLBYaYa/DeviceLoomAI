import importlib.util
import json
import os
from pathlib import Path
import shutil
import sys
import unittest
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
from workflow_dsl import execute, parse
from workflow_e2e import dispatch, host, project_run, snapshot
from workflow_web import WebSession
from workflows import workflow

DEVICE = "00000000-0000-0000-0000-000000000012"


class CompatibilityTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.project = Path(temp.name)
        self.path = self.project / "input.mob"

    def test_includes_preserve_literal_values_and_gate_platforms(self):
        child = self.project / "child.mob"
        child.write_text('# Param: email\ntype "${email}"\n')
        self.path.write_text('# Param: account = a@b.c\n# android\nbutton back\n# end\n# ios\n'
                             'run "child.mob" email="${account}"\n# end')
        text = 'Some "quoted" text\ntap "Never"'
        ios = parse(self.path, "ios", {"account": text})
        self.assertEqual(ios[0][1]["body"], [{"action": "type", "text": text}])
        self.assertEqual(parse(self.path, "android")[0][1], {"action":"button", "button":"back"})
        child.write_text('run "./input.mob"')
        with self.assertRaisesRegex(ValueError, "Recursive|Unexpected parameters"):
            parse(self.path, "ios")

    def test_preflight_rejects_unclosed_gate_and_undeclared_parameters(self):
        self.path.write_text('# ios\ntap "Danger"')
        with self.assertRaisesRegex(ValueError, "Unclosed"):
            parse(self.path, "ios")
        self.path.write_text('type "${absent}"')
        with self.assertRaisesRegex(ValueError, "absent"):
            parse(self.path, "ios")

    async def test_json_aliases_percent_coords_count_and_property(self):
        path = self.path.with_suffix(".json")
        path.write_text(json.dumps({"params":{"name":"Save"}, "mode":"deterministic", "steps":[
            {"action":"Click", "position":{"xPercent":50,"y":7}},
            {"action":"assertCount","selector":{"type":"Button"},"expected":1},
            {"action":"assertProperty","selector":{"text":"${name}"},"property":"enabled","expectedValue":False,"id":"disabled"}]}))
        rows = [{"label":"Save","role":"Button","states":["disabled"]}]
        backend = AsyncMock(return_value=json.dumps({"data":{"entries":rows,"screen":{"width":400,"height":800}}}).encode())
        with patch.dict(os.environ, {"SIMGRID_RUNS":str(self.project / "runs")}):
            result = await workflow(backend, DEVICE, path, screenshots=False)
        self.assertIn(("-x","200.0","-y","7"), [call.args[2:6] for call in backend.await_args_list])
        self.assertEqual(result["steps"][1]["result"], {"match_count":1})
        self.assertEqual(result["steps"][2]["step_id"], "disabled")
        with self.assertRaisesRegex(ValueError, "found 1"):
            await execute(backend, DEVICE, {"action":"assert_count","predicate":{"type":"button"},"expected":4})

    async def test_swipe_units_stable_wait_and_scroll_limit(self):
        self.path.write_text("swipe from:10%,20 to:80%,40 duration:250\nwait_stable timeout:1000\n"
                             'scroll down to "Finish" max_scrolls:2')
        steps = [step for _,step in parse(self.path,"ios")]
        self.assertEqual(steps[2]["max_scrolls"], 2)
        data = {"entries":[], "screen":{"width":400,"height":800}}
        run = AsyncMock(return_value=json.dumps({"data":data}).encode())
        await execute(run, DEVICE, steps[0])
        self.assertEqual(run.await_args.args[2:6], ("--from","40.0,20.0","--to","320.0,40.0"))
        result = await execute(run, DEVICE, {**steps[1],"poll_interval_ms":1})
        self.assertTrue(result["stable"])
        with self.assertRaisesRegex(ValueError,"Scroll did not reach"):
            await execute(run, DEVICE, steps[2])
        self.assertEqual(sum("scroll-down" in c.args for c in run.await_args_list), 1)

    async def test_ios_app_switcher_replays_as_two_home_presses(self):
        backend = AsyncMock()
        missing_helper = self.project / "no-helper"
        with patch("fold_device.HELPER", missing_helper):
            await execute(backend, DEVICE, {"action": "button", "button": "recents"})
        backend.assert_awaited_once_with("sim-use", "ios", "batch", "--device", DEVICE,
            "--step", "button home", "--step", "sleep 0.12", "--step", "button home")

    async def test_invalid_web_selector_rejected_before_native_actions(self):
        path = self.path.with_suffix(".json")
        path.write_text(json.dumps({"steps":[{"action":"tap","predicate":{"id":"before"}},
                                              {"action":"tap","context":"web","predicate":{"text":"wrong"}}]}))
        run = AsyncMock()
        with patch.dict(os.environ, {"SIMGRID_RUNS":str(self.project / "runs")}):
            with self.assertRaisesRegex(ValueError, "css_selector"):
                await workflow(run, DEVICE, path, screenshots=False)
        run.assert_not_called()

    async def test_web_failure_and_multiple_matches(self):
        driver = AsyncMock()
        driver.element_id = lambda node: node["id"]
        async def command(device, method, path, payload=None):
            self.assertEqual(device, DEVICE)
            response = {"/contexts":["NATIVE_APP","WEBVIEW_1"],"/context":"NATIVE_APP", "/window/handles":["A"],
                        "/url":"http://localhost/fixture", "/title":"Example","/elements":[{"id":"a"},{"id":"b"}]}
            return response.get(path)
        driver.command.side_effect = command
        session = WebSession(DEVICE, driver)
        await session.select({"title_contains":"example"})
        with self.assertRaisesRegex(ValueError, "one CSS match"):
            await session.execute({"action":"tap","predicate":{"css_selector":"button"}})
        with self.assertRaisesRegex(ValueError, "failed"):
            await session.execute({"action":"assert_not_exists","predicate":{"css_selector":"button"}})
        await session.close()
        driver.close.assert_awaited_once_with(DEVICE)

    async def test_adapter_tree_and_unknown_method(self):
        data = {"appPackage":"qa.app","platform":"ios","screen":{"width":393,"height":852},"entries":[
            {"role":"Window","depth":0}, {"role":"Button","label":"Tap","states":["disabled"],"depth":1,"uniqueId":"tap"},
            {"role":"Keyboard","depth":1}, {"role":"Button","depth":2, "label":"key"}]}
        tree = snapshot(data)
        self.assertTrue(tree["keyboardShown"])
        child, = tree["root"]["children"][0]["children"]
        self.assertEqual(child["accessibilityId"],"tap")
        self.assertFalse(child["enabled"])
        with self.assertRaises(NotImplementedError):
            await dispatch(AsyncMock(), DEVICE, "DELETE", "foreign-operation", {}, {})

    @unittest.skipUnless(shutil.which("node") and all(importlib.util.find_spec(m) for m in ("uvicorn", "starlette")),
                         "Install Node and the agent dependencies to test the e2e project adapter")
    async def test_e2e_uses_project_engine_and_removes_temporary_config(self):
        runner = self.project / "node_modules/e2e"
        runner.mkdir(parents=True)
        (runner / "package.json").write_text('{"bin":"cli.mjs"}')
        (runner / "cli.mjs").write_text("""
import assert from "node:assert/strict";
const index = process.argv.indexOf("--config");
const { default: config } = await import(process.argv[index + 1]);
assert.deepEqual(config.tests, ["checkout.e2e.ts"]);
const [{ engine, app }] = config.targets;
assert.equal(app.bundleId, "local.simgrid.fixture");
assert.equal(engine.platform, "ios");
const response = await fetch(engine.hostUrl + "/api/v1/devices", {
    headers: { "X-API-Key": engine.token }
});
assert.equal(response.status, 200);
assert.equal((await response.json())[0].id, engine.device);
""")
        (self.project / "checkout.e2e.ts").touch()
        (self.project / "simgrid.e2e.config.mjs").write_text("export default context => context;\n")
        output = self.project / "run"
        output.mkdir()
        record = SimpleNamespace(path=output, data={"artifacts": {}})
        await project_run(AsyncMock(), record, DEVICE, self.project, ["checkout.e2e.ts"], "local.simgrid.fixture")
        self.assertFalse(list(self.project.glob(".simgrid-*.config.mts")))
        self.assertTrue((output / "runner.log").is_file())

    @unittest.skipUnless(all(importlib.util.find_spec(m) for m in ("httpx", "uvicorn", "starlette")), "Install agent dependencies for HTTP adapter coverage")
    async def test_local_host_restricts_token_target_and_lifetime(self):
        import httpx
        backend = AsyncMock()
        async with httpx.AsyncClient(trust_env=False) as client:
            async with host(backend, DEVICE) as (url, token):
                base = url + "/api/v1/"
                self.assertEqual((await client.get(base + "devices")).status_code, 403)
                headers = {"x-api-key":token}
                devices = (await client.get(base + "devices",headers=headers)).json()
                self.assertEqual([d["id"] for d in devices], [DEVICE])
                self.assertEqual((await client.post(base + "devices/other/tap",headers=headers,json={})).status_code, 404)
                unknown = await client.post(base + f"devices/{DEVICE}/unknown",headers=headers,json={})
                self.assertEqual(unknown.status_code, 501)
                backend.assert_not_called()
            with self.assertRaises(httpx.ConnectError):
                await client.get(base + "devices")
