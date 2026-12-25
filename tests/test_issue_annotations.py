import json
import struct
import sys
import tempfile
import unittest
import zlib
from unittest.mock import patch
from pathlib import Path
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
import server
import dashboard_preview


class AgentReportTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.object(server.issue_annotations, "ROOT", root / "issues"))
        leases = server.Leases(root / "leases")
        self.addCleanup(leases.close)
        self.enterContext(patch.object(server, "leases", leases))
        self.device = str(uuid4()).upper()
        self.report = dict(device=self.device.lower(), note="确认按钮被裁切", x=.8, y=.93,
                           app="org.example.demo", steps=["进入设置", "旋转到横屏"],
                           expected="可以点击确认", actual="文字只显示一半")
        self.capture = self.enterContext(patch.object(server, "capture"))
        self.enterContext(patch.object(server, "inventory", return_value=[
            dict(udid=self.device, name="QA iPad", kind="simulator")
        ]))

    async def test_requires_claim_and_validates_before_capture(self):
        tools = {tool.name: tool for tool in await server.mcp.list_tools()}
        self.assertIn("create_issue_annotation", tools)
        with self.assertRaisesRegex(ValueError, "Claim"):
            await server.create_issue_annotation(**self.report)
        server.leases.claim(self.device)
        for invalid in [dict(note=" "), dict(note="x"*121), dict(x=-.1), dict(y=float("nan")),
                        dict(y=1.1), dict(steps=[""]), dict(steps=["a"]*13), dict(actual="x"*501)]:
            with self.assertRaises(ValueError):
                await server.create_issue_annotation(**{**self.report, **invalid})
        self.capture.assert_not_awaited()
        self.assertEqual(await server.list_issue_annotations(), [])

    async def test_capture_failure_does_not_publish(self):
        server.leases.claim(self.device)
        self.capture.side_effect = ValueError("display unavailable")
        with self.assertRaisesRegex(ValueError, "display unavailable"):
            await server.create_issue_annotation(**self.report)
        self.assertEqual(await server.list_issue_annotations(), [])

    @unittest.skipUnless(sys.platform == "darwin" and dashboard_preview.PREVIEW.exists(), "requires native helper")
    async def test_agent_to_inbox_and_regression(self):
        def chunk(kind, data):
            return struct.pack("!I", len(data)) + kind + data + struct.pack("!I", zlib.crc32(kind + data))
        png = (server.issue_annotations.PNG_HEADER + chunk(b"IHDR", struct.pack("!2I5B", 400, 800, 8, 2, 0, 0, 0))
               + chunk(b"IDAT", zlib.compress((b"\0" + b"\x90"*1200)*800)) + chunk(b"IEND", b""))
        self.capture.return_value = png
        server.leases.claim(self.device)
        reply = await server.create_issue_annotation(**self.report)
        self.capture.assert_awaited_once_with(server.run, self.device)
        key = reply["issue_id"]
        self.assertTrue(reply["created"])
        self.assertEqual(reply["status"], "pending")
        row, = await server.list_issue_annotations(device=self.device)
        self.assertEqual((row["id"], row["source"], row["name"], row["claimed"]), (key, "agent", "QA iPad", False))
        metadata, shot = await server.get_issue_annotation(key)
        self.assertNotEqual(shot.data, png)
        for name, value in {**self.report, "device": self.device}.items():
            self.assertEqual(json.loads(metadata)[name], value)
        batch = await server.claim_issue_annotations([key])
        for text in [*self.report["steps"], self.report["expected"], self.report["actual"], self.report["app"]]:
            self.assertIn(text, batch["document_markdown"])
        duplicate = await server.create_issue_annotation(**self.report)
        self.assertEqual((duplicate["created"], duplicate["issue_id"], duplicate["claimed"]), (False, key, True))
        self.assertEqual(len(await server.list_issue_annotations()), 1)
        await server.update_issue_annotation_status(batch["batch_id"], key, "done")
        again = await server.create_issue_annotation(**self.report)
        self.assertTrue(again["created"])
        self.assertNotEqual(again["issue_id"], key)
        self.assertEqual(len(await server.list_issue_annotations()), 2)


class IssueAnnotationsTest(unittest.IsolatedAsyncioTestCase):
    def new_issue(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        self.enterContext(patch.object(server.issue_annotations, "ROOT", root))
        issue = str(uuid4())
        folder = root / issue
        folder.mkdir()
        (folder / "issue.json").write_text(json.dumps({
            "id": issue, "device": "android:emulator-5554", "name": "QA", "note": "test", "source": "guest"
        }))
        (folder / "annotated.png").write_bytes(server.issue_annotations.PNG_HEADER)
        return issue

    async def test_mcp_workflow_guidance_and_progress(self):
        issue = self.new_issue()
        actions = {tool.name: tool for tool in await server.mcp.list_tools()}
        update = "update_issue_annotation_status"
        self.assertIn(update, list(actions))
        for name in ("list_issue_annotations", "get_issue_annotation", "claim_issue_annotations"):
            self.assertIn(update, actions[name].description)
        self.assertIn(update, (await server.list_issue_annotations())[0]["workflow"])
        self.assertIn(update, (await server.get_issue_annotation(issue))[0])
        batch = await server.claim_issue_annotations([issue])
        self.assertIn(update, batch["document_markdown"])
        self.assertIn("pending_regression", batch["workflow"])
        for progress in ("reproduced", "in_progress", "pending_regression", "in_progress", "pending_regression"):
            result = await server.update_issue_annotation_status(batch["batch_id"], issue, progress)
            self.assertEqual(result["status"], progress)
            self.assertEqual((await server.list_issue_annotations(status=progress))[0]["id"], issue)
            self.assertEqual(json.loads((await server.get_issue_annotation(issue))[0])["status"], progress)
        await server.release_issue_annotations(batch["batch_id"])
        self.assertEqual((await server.list_issue_annotations())[0]["status"], "pending_regression")
        next_batch = await server.claim_issue_annotations([issue])
        self.assertEqual((await server.list_issue_annotations())[0]["status"], "pending_regression")
        with self.assertRaises(ValueError):
            await server.update_issue_annotation_status(batch["batch_id"], issue, "done")
        await server.update_issue_annotation_status(next_batch["batch_id"], issue, "done")
        self.assertFalse(Path(next_batch["document_path"]).exists())
        self.assertEqual((await server.list_issue_annotations(status="done"))[0]["id"], issue)

    async def test_expired_batch_retains_recorded_progress_and_cannot_write(self):
        issue = self.new_issue()
        batch = await server.claim_issue_annotations()
        self.assertIn("workflow", batch)
        for wrong_id, status in ((str(uuid4()), "done"), (issue, "unknown")):
            with self.assertRaises(ValueError):
                await server.update_issue_annotation_status(batch["batch_id"], wrong_id, status)
        await server.update_issue_annotation_status(batch["batch_id"], issue, "reproduced")
        with patch.object(server.issue_annotations.time, "time", return_value=batch["expires_at"] + 1):
            with self.assertRaises(ValueError):
                await server.update_issue_annotation_status(batch["batch_id"], issue, "done")
            row, = await server.list_issue_annotations(status="reproduced")
            self.assertFalse(row["claimed"])
            next_batch = await server.claim_issue_annotations()
            self.assertEqual(next_batch["issue_ids"], [issue])
        await server.update_issue_annotation_status(next_batch["batch_id"], issue, "pending")
        await server.release_issue_annotations(next_batch["batch_id"])
        self.assertEqual((await server.list_issue_annotations())[0]["status"], "pending")

    async def test_legacy_claim_expires_but_an_explicit_in_progress_handoff_survives(self):
        issue = self.new_issue()
        old = str(uuid4())
        root = server.issue_annotations.ROOT
        (root / "state.json").write_text(json.dumps({
            "issues": {issue: {"batch_id": old, "status": "in_progress", "expires_at": 1}},
            "batches": {old: {"issue_ids": [issue], "status": "active", "expires_at": 1}}
        }))
        self.assertEqual((await server.list_issue_annotations())[0]["status"], "pending")
        batch = await server.claim_issue_annotations([issue])
        await server.update_issue_annotation_status(batch["batch_id"], issue, "in_progress")
        await server.release_issue_annotations(batch["batch_id"])
        row, = await server.list_issue_annotations(status="in_progress")
        self.assertFalse(row["claimed"])
        self.assertEqual(row["id"], issue)

    async def test_mcp_lists_only_confirmed_issues_and_returns_inline_evidence(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            device = str(uuid4()).upper()
            item = uuid4()
            for folder in (root / str(item), root / (".draft-" + str(uuid4()))):
                folder.mkdir()
                (folder / "issue.json").write_text(json.dumps({
                    "id": folder.name, "device": device, "name": "QA phone", "note": "按钮被截断",
                    "created_at": "2026-12-10T09:00:00Z", "x": 0.75, "y": 0.1,
                }))
                (folder / "annotated.png").write_bytes(b"\x89PNG\r\n\x1a\n")
            previous = server.issue_annotations.ROOT
            server.issue_annotations.ROOT = root
            self.addCleanup(setattr, server.issue_annotations, "ROOT", previous)

            items = await server.list_issue_annotations(device=device.lower())
            self.assertEqual([row["id"] for row in items], [str(item)])
            metadata, image = await server.get_issue_annotation(str(item))
            self.assertIn("按钮被截断", metadata)
            self.assertEqual(image.data, b"\x89PNG\r\n\x1a\n")
            with self.assertRaises(ValueError):
                await server.get_issue_annotation("../issue")

    async def test_claim_spans_devices_and_cleans_only_a_finished_batch(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            previous = server.issue_annotations.ROOT
            server.issue_annotations.ROOT = root
            self.addCleanup(setattr, server.issue_annotations, "ROOT", previous)
            ids = [str(uuid4()) for _ in range(3)]
            for item, device in zip(ids, [str(uuid4()).upper(), "android:emulator-5554", "android:emulator-5556"]):
                folder = root / item
                folder.mkdir()
                (folder / "issue.json").write_text(json.dumps({
                    "id": item, "device": device, "name": "QA", "note": "点按有问题",
                    "created_at": "2026-12-10T09:00:00Z", "x": 0.3, "y": 0.2,
                }))
                (folder / "annotated.png").write_bytes(b"\x89PNG\r\n\x1a\n")

            claimed = await server.claim_issue_annotations(issue_ids=ids[:2])
            document = Path(claimed["document_path"])
            self.assertIn(ids[0], document.read_text())
            self.assertIn(ids[1], document.read_text())
            self.assertTrue((document.parent / (ids[0] + ".png")).is_file())
            with self.assertRaises(ValueError):
                await server.claim_issue_annotations(issue_ids=ids[1:])
            partial = await server.complete_issue_annotations(claimed["batch_id"], ids[:1])
            self.assertFalse(partial["document_deleted"])
            self.assertTrue(document.exists())
            statuses = {item["id"]: item["status"] for item in await server.list_issue_annotations()}
            self.assertEqual(statuses, dict(zip(ids, ["done", "in_progress", "pending"])))
            completed = await server.complete_issue_annotations(claimed["batch_id"], ids[1:2])
            self.assertTrue(completed["document_deleted"])
            self.assertFalse(document.parent.exists())
            self.assertTrue((root / ids[0] / "annotated.png").exists())
            self.assertTrue((root / ids[1] / "annotated.png").exists())
            self.assertTrue((await server.complete_issue_annotations(claimed["batch_id"]))["document_deleted"])

    async def test_release_leaves_open_issues_available_again(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            previous = server.issue_annotations.ROOT
            server.issue_annotations.ROOT = root
            self.addCleanup(setattr, server.issue_annotations, "ROOT", previous)
            item = str(uuid4())
            folder = root / item
            folder.mkdir()
            (folder / "issue.json").write_text(json.dumps({
                "id": item, "device": "android:emulator-5554", "name": "QA", "note": "重试",
                "created_at": "2026-12-10T09:00:00Z",
            }))
            (folder / "annotated.png").write_bytes(b"\x89PNG\r\n\x1a\n")
            a = await server.claim_issue_annotations(issue_ids=[item])
            freed = await server.release_issue_annotations(a["batch_id"])
            self.assertEqual(freed["released"], [item])
            self.assertFalse(Path(a["document_path"]).exists())
            with self.assertRaises(ValueError):
                await server.complete_issue_annotations(a["batch_id"])
            b = await server.claim_issue_annotations(issue_ids=[item])
            self.assertNotEqual(a["batch_id"], b["batch_id"])
            with patch.object(server.issue_annotations.time, "time", return_value=b["expires_at"] + 1):
                pending = await server.list_issue_annotations(status="pending")
                self.assertEqual([row["id"] for row in pending], [item])
                fresh = await server.claim_issue_annotations(issue_ids=[item])
            self.assertFalse(Path(b["document_path"]).exists())
            with patch.object(server.issue_annotations.shutil, "rmtree", side_effect=PermissionError):
                completed = await server.complete_issue_annotations(fresh["batch_id"])
                self.assertFalse(completed["document_deleted"])
            self.assertTrue(Path(fresh["document_path"]).exists())
            with self.assertRaises(ValueError):
                await server.claim_issue_annotations()
            self.assertFalse(Path(fresh["document_path"]).exists())
