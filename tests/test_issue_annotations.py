import json
import sys
import tempfile
import unittest
from unittest.mock import patch
from pathlib import Path
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
import server


class IssueAnnotationsTest(unittest.IsolatedAsyncioTestCase):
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
