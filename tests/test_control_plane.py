import asyncio
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
from run_records import Run
from run_archive import history, inside, details
from team_projects import archive, extract


class Tools:
    def tool(self):
        def register(fn):
            setattr(self, fn.__name__, fn)
            return fn
        return register


class ControlPlane(unittest.IsolatedAsyncioTestCase):
    async def test_failure_hold_transfer_device_specific(self):
        import holds
        with tempfile.TemporaryDirectory() as tmp, patch.object(holds, "STATE", Path(tmp)):
            task = asyncio.create_task(holds.wait_for_takeover("device-one", 30))
            await asyncio.sleep(.01)
            self.assertFalse(holds.request_transfer("device-two"))
            self.assertTrue(holds.request_transfer("device-one"))
            await asyncio.wait_for(task, 3)
            self.assertEqual(holds.offers(), [])

    async def test_cloud_session_protocol(self):
        import cloud_devices
        tools = Tools()
        paths = []
        def request(provider, verb, path, payload):
            paths.append((provider, verb, path, payload))
            if path == "/session":
                return {"sessionId": "remote123", "capabilities": {"platformName": "iOS"}}
            if path.endswith("/source"):
                return "<Application/>"
        with patch.object(cloud_devices, "webdriver", request):
            cleanup = cloud_devices.register(tools, None, None, None)
            result = await tools.cloud_device_start("browserstack", {"platformName": "iOS"})
            handle = result["handle"]
            self.assertEqual(await tools.cloud_device_ui(handle), "<Application/>")
            await tools.cloud_device_actions(handle, [])
            await cleanup()
            self.assertEqual([p[1:3] for p in paths], [
                ("POST", "/session"), ("GET", "/session/remote123/source"),
                ("POST", "/session/remote123/actions"), ("DELETE", "/session/remote123")])
            with self.assertRaises(ValueError):
                await tools.cloud_device_ui(handle)

    async def test_aws_devicefarm_attach_and_stop(self):
        import cloud_devices
        tools = Tools()
        aws_commands = []
        driver_calls = []
        arn = "arn:aws:devicefarm:us-west-2:111111111111:session:fake"
        endpoint = "https://devicefarm-interactive-global.us-west-2.api.aws/remote-endpoint/mock"
        async def aws(*args, timeout=None):
            aws_commands.append(args[2])
            if args[2] == "create-remote-access-session":
                config = json.loads(args[args.index("--configuration") + 1])
                self.assertEqual(config["parameters"]["appium:version"], "3")
            return json.dumps({"remoteAccessSession": {"arn": arn, "status": "RUNNING",
                              "endpoints": {"remoteDriverEndpoint": endpoint}}})
        def driver(url, method, path, payload):
            self.assertEqual(url, endpoint)
            driver_calls.append((method, path, payload))
            if path == "/session": return {"sessionId": "test"}
            if path.endswith("/window/rect"): return {"width": 320, "height": 640}
        with patch.object(cloud_devices, "aws_webdriver", driver):
            cleanup = cloud_devices.register(tools, None, None, aws)
            result = await tools.aws_device_start("project", "device", {"platformName": "Android"})
            self.assertEqual(result["arn"], arn)
            await tools.cloud_device_tap(result["handle"], .25, .25)
            await cleanup()
        self.assertEqual(aws_commands, ["create-remote-access-session", "stop-remote-access-session"])
        self.assertEqual(driver_calls[2][2]["actions"][0]["actions"][0]["y"], 160)

    async def test_team_roundtrip(self):
        import team_projects
        tools = Tools()
        objects = {}
        async def aws(*args, timeout=None):
            if args[1:3] == ("s3","cp"):
                src, dst = args[3:5]
                if src.startswith("s3://"): Path(dst).write_bytes(objects[src])
                else: objects[dst] = Path(src).read_bytes()
                return b""
            if "head-object" in args: return json.dumps({"ContentLength":len(next(iter(objects.values())))})
            if "list-objects-v2" in args:
                return json.dumps({"Contents":[{"Key":key.split("/",3)[-1],"Size":len(data),"LastModified":"today"}
                                                for key,data in objects.items()]})
            raise AssertionError(args)
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, SIMGRID_RUNS=tmp), patch.object(
                team_projects,"stores",return_value={"QA":{"bucket":"team-qa","prefix":"mobile"}}):
            r=Run("workflow","checkout","device")
            (r.path / "log.txt").write_text("checked")
            r.finish("passed")
            team_projects.register(tools, None, None, aws)
            key=(await tools.share_run("QA",r.path.name))["key"]
            self.assertEqual((await tools.shared_runs("QA"))[0]["key"], key)
            row=await tools.import_shared_run("QA",key)
            self.assertEqual(details(row["id"])["project"],"QA")
            self.assertEqual((Path(tmp,row["id"],"log.txt")).read_text(),"checked")

    async def test_team_automatic_sync_between_hosts(self):
        import team_projects
        import team_sync
        objects = {}
        counts = {"uploads": 0, "downloads": 0}
        async def aws(*args, timeout=None):
            if args[1:3] == ("s3", "cp"):
                src, dst = args[3:5]
                if src.startswith("s3://"):
                    Path(dst).write_bytes(objects[src])
                    counts["downloads"] += 1
                else:
                    objects[dst] = Path(src).read_bytes()
                    counts["uploads"] += 1
                return b""
            if "head-object" in args:
                return json.dumps({"ContentLength": len(next(iter(objects.values())))})
            if "list-objects-v2" in args:
                return json.dumps({"Contents": [{"Key": key.split("/", 3)[-1], "Size": len(data), "LastModified": "today"}
                                                for key, data in objects.items()]})
            raise AssertionError(args)
        settings = {"QA": {"bucket": "team-qa", "prefix": "daily", "auto_upload": True, "auto_import": True}}
        with tempfile.TemporaryDirectory() as tmp, patch.object(team_projects, "stores", return_value=settings), patch.object(
                team_sync, "stores", return_value=settings):
            workspace = Path(tmp)
            author, reviewer = workspace / "author", workspace / "reviewer"
            with patch.dict(os.environ, SIMGRID_RUNS=str(author / "runs"), SIMGRID_PROJECT="QA"), patch.object(
                    team_sync, "STATE", author):
                record = Run("workflow", "sync this", "ios")
                (record.path / "screen.txt").write_text("visible")
                record.finish("passed")
                Run("workflow", "still running", "ios")
                with patch.dict(os.environ, SIMGRID_PROJECT="Private"):
                    private = Run("workflow", "do not sync", "ios")
                    private.finish("passed")
                for _ in range(2):
                    await team_sync.sync_once(aws)
                self.assertEqual(counts, {"uploads": 1, "downloads": 0})
                self.assertEqual(len(history()), 3)
            with patch.dict(os.environ, SIMGRID_RUNS=str(reviewer / "runs")), patch.object(team_sync, "STATE", reviewer):
                for _ in range(2):
                    await team_sync.sync_once(aws)
                self.assertEqual(counts, {"uploads": 1, "downloads": 1})
                row, = history()
                self.assertEqual((row["name"], row["project"]), ("sync this", "QA"))
                self.assertIn("screen.txt", {file["name"] for file in details(row["id"])["files"]})

    async def test_archive_rejects_external_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            (base/"out").mkdir()
            z=base/"test.zip"
            with ZipFile(z,"w") as f: f.writestr("../escape","bad")
            with self.assertRaises(ValueError): extract(z,base/"out","test")
            with self.assertRaises(ValueError): inside(base,"../escape")
            self.assertFalse((base/"escape").exists())

    async def test_worktree_isolation(self):
        import farm
        with tempfile.TemporaryDirectory() as tmp:
            repo=Path(tmp,"repo");repo.mkdir()
            subprocess.run(["git","init","-q",str(repo)],check=True)
            subprocess.run(["git","-C",str(repo),"-c","user.name=qa","-c","user.email=qa@localhost","commit",
                            "--allow-empty","-qm","Initial"],check=True)
            with patch.object(farm,"STATE",Path(tmp,"state")):
                first=farm.worktree(str(repo),"first")
                second=farm.worktree(str(repo),"second")
                self.assertNotEqual(first["branch"],second["branch"])
                Path(first["directory"],"only-one.txt").touch()
                self.assertFalse(Path(second["directory"],"only-one.txt").exists())
