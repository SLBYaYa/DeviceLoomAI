import asyncio
import json
import shutil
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
from mcp.server.fastmcp.exceptions import ToolError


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
        self.assertEqual(reply["issue_number"], 1)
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
        self.assertEqual(duplicate["issue_number"], 1)
        self.assertEqual((duplicate["created"], duplicate["issue_id"], duplicate["claimed"]), (False, key, True))
        self.assertEqual(len(await server.list_issue_annotations()), 1)
        await server.update_issue_annotation_status(batch["batch_id"], key, "done")
        again = await server.create_issue_annotation(**self.report)
        self.assertEqual(again["issue_number"], 2)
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

    async def test_backfill_stable_numbers_before_filters_and_never_recycle(self):
        store = server.issue_annotations
        first = self.new_issue()
        def add(date):
            key = str(uuid4())
            folder = store.ROOT / key
            folder.mkdir()
            (folder / "issue.json").write_text(json.dumps(dict(id=key, created_at=date, device="android:emulator-5556",
                                                              name="Phone", note="test")))
            (folder / "annotated.png").write_bytes(store.PNG_HEADER)
            return key
        newest = add("2026-10-01")
        middle = add("2026-01-01")
        rows = await asyncio.gather(*(server.list_issue_annotations(device="android:emulator-5556", limit=1)
                                      for _ in range(5)))
        self.assertTrue(all(page[0]["issue_number"] == 3 for page in rows))
        for ref, key in [(1, first), ("#2", middle), ("3", newest), (middle, middle)]:
            self.assertEqual(json.loads((await server.get_issue_annotation(ref))[0])["id"], key)
        shutil.rmtree(store.ROOT / newest)
        other = add("2025-01-01")
        self.assertEqual(store.get(4)[0]["id"], other)
        self.assertEqual(store.get(first)[0]["issue_number"], 1)
        for bad in ("#3", 0, True, 1.5, "1.0", "#-1", "#", "../1", "#1abc", "1"*5000):
            with self.assertRaises(ValueError):
                store.get(bad)
        with self.assertRaises(ValueError):
            await server.claim_issue_annotations([middle, "#2"])
        batch = await server.claim_issue_annotations(["#2", 1])
        self.assertEqual(batch["issue_ids"], [middle, first])
        self.assertEqual(batch["issue_numbers"], [2, 1])
        self.assertIn("## #2", batch["document_markdown"])
        await server.complete_issue_annotations(batch["batch_id"], ["#2"])
        self.assertEqual(store.get(middle)[0]["status"], "done")
        self.assertEqual(store.get(1)[0]["status"], "in_progress")

    async def test_defer_by_number_skips_automatic_work_and_can_resume(self):
        issue = self.new_issue()
        tools = {t.name: t for t in await server.mcp.list_tools()}
        self.assertIn("deferred", str(tools["update_issue_annotation_status"].inputSchema))
        self.assertIn("set_issue_annotation_status", tools)
        batch = await server.claim_issue_annotations(["#1"])
        with self.assertRaises(ValueError):
            await server.set_issue_annotation_status(1, "pending")
        update = await server.update_issue_annotation_status(batch["batch_id"], "#1", "deferred")
        self.assertEqual((update["issue_number"], update["issue_id"]), (1, issue))
        row, = await server.list_issue_annotations(status="deferred")
        self.assertFalse(row["claimed"])
        with self.assertRaises(ValueError):
            await server.claim_issue_annotations()
        with self.assertRaises(ValueError):
            await server.update_issue_annotation_status(batch["batch_id"], issue, "done")
        resumed = await server.claim_issue_annotations([1])
        await server.release_issue_annotations(resumed["batch_id"])
        self.assertEqual(json.loads((await server.get_issue_annotation("1"))[0])["status"], "deferred")
        await server.mcp.call_tool("set_issue_annotation_status", {"issue_id": "#1", "status": "pending"})
        self.assertEqual((await server.claim_issue_annotations())["issue_ids"], [issue])

    async def test_mcp_rejects_coercion_and_never_redirects_a_deleted_number(self):
        issue = self.new_issue()
        for ref in (True, 1.0, "#0", "#1a"):
            with self.assertRaises(ToolError):
                await server.mcp.call_tool("set_issue_annotation_status", {"issue_id": ref, "status": "deferred"})
        row, = await server.list_issue_annotations()
        self.assertEqual(row["status"], "pending")
        shutil.rmtree(server.issue_annotations.ROOT / issue)
        with self.assertRaises(ValueError):
            await server.set_issue_annotation_status("#1", "reproduced")

    async def test_deferred_item_is_excluded_from_remaining_batch(self):
        first = self.new_issue()
        root = server.issue_annotations.ROOT
        second = str(uuid4())
        shutil.copytree(root / first, root / second)
        (root / second / "issue.json").write_text(json.dumps(dict(id=second, created_at="2026-10-01",
                                                                 device="android:emulator-5556", name="QA", note="test")))
        batch = await server.claim_issue_annotations([1, 2])
        result = await server.update_issue_annotation_status(batch["batch_id"], 2, "deferred")
        self.assertEqual(result["remaining_numbers"], [1])
        await server.complete_issue_annotations(batch["batch_id"])
        self.assertEqual(server.issue_annotations.get(2)[0]["status"], "deferred")
        self.assertEqual(server.issue_annotations.get(1)[0]["status"], "done")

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
