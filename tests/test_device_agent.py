from contextlib import asynccontextmanager
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
from device_agent import run_agent, invocation
from editor_setup import write_config
from run_records import Run

IDS = ["android:emulator-5554","12345678-1111-4444-9999-123456789ABC"]


class AgentTests(unittest.IsolatedAsyncioTestCase):
    async def test_two_devices_claim_action_evidence_and_release(self):
        requests = []
        class Client:
            async def call_tool(self, name, args):
                requests.append((name,args))
                return SimpleNamespace(isError=False, structuredContent={"result":(
                    [{"udid":i,"name":i} for i in IDS] if name=="list_devices" else "Settings")})
        @asynccontextmanager
        async def session():
            yield Client()
            requests.append(("closed",{}))
        actions = iter([
            {"tool":"tap","device":IDS[0],"arguments":{"label":"About"}},
            {"tool":"read_ui","device":IDS[1],"arguments":{}},
            {"done":True,"summary":"Both devices tested"}])
        async def planner(*args):
            return next(actions)
        with tempfile.TemporaryDirectory() as directory, patch.dict("os.environ",SIMGRID_RUNS=directory):
            run = Run("agent","verify","both")
            await run_agent(None, run, "Test", IDS, None, "model", planner=planner, client_factory=session)
            self.assertEqual(run.data["status"],"passed")
            self.assertEqual(sum(n=="claim_device" for n,_ in requests),2)
            self.assertIn(("tap", {"device":IDS[0],"label":"About"}),requests)
            self.assertEqual(requests[-1][0],"closed")
            self.assertEqual((run.path/"0002-ui.txt").read_text(),"Settings")
    async def test_disallows_access_outside_selected_devices_and_projects(self):
        with self.assertRaisesRegex(ValueError,"outside this task"):
            invocation({"tool":"read_ui","device":"android:emulator-1234"},IDS,None)
        with self.assertRaisesRegex(ValueError,"Choose a project and scheme"):
            invocation({"tool":"run_xcode_tests","device":IDS[1]},IDS,None)


class EditorTests(unittest.TestCase):
    def test_project_configs_preserve_other_servers_and_are_idempotent(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            for editor, location, section in [("vscode",".vscode/mcp.json","servers"),
                    ("cursor",".cursor/mcp.json","mcpServers"),("claude",".mcp.json","mcpServers")]:
                config = path/location
                config.parent.mkdir(exist_ok=True)
                config.write_text(json.dumps({section:{"existing":{"command":"test"}}}))
                self.assertEqual(write_config(path,editor)["status"],"installed")
                self.assertEqual(write_config(path,editor)["status"],"existing")
                result = json.loads(config.read_text())[section]
                self.assertEqual(result["existing"]["command"],"test")
                self.assertEqual(result["simgrid"]["command"],sys.executable)
            config = path/".codex/config.toml"
            config.parent.mkdir()
            config.write_text("# preserve comment\nmodel = \"my-model\"\n")
            write_config(path,"codex")
            self.assertIn("# preserve comment",config.read_text())
            self.assertEqual(write_config(path,"codex")["status"],"existing")
