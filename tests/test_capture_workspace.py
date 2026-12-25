import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
import capture_workspace as workspace
import issue_annotations
import network_capture as capture


def request():
    return {"id": str(uuid4()), "kind": "http", "device": "android:emulator-1", "deviceName": "Test emulator",
            "host": "fixture.test", "path": "/items", "method": "POST", "url": "https://fixture.test/items?a=1&a=2",
            "status": 200, "statusText": "OK", "startedAt": 1700000000, "durationMs": 100,
            "requestHeaders": [{"name": "content-type", "value": "application/json"}],
            "responseHeaders": [], "query": [{"name": "a", "value": "1"}, {"name": "a", "value": "2"}],
            "requestBody": {"format": "json", "json": {"operationName": "Items"}, "text": '{"operationName":"Items"}', "bytes": 25},
            "responseBody": {"format": "json", "json": {"timestamp": 1, "count": 3}, "text": '{"timestamp":1,"count":3}', "bytes": 25},
            "requestMediaType": "application/json", "responseMediaType": "application/json",
            "httpVersion": "HTTP/2", "responseVersion": "HTTP/2",
            "timings": {"receiveRequestMs": 1, "awaitResponseMs": 95, "receiveResponseMs": 4}}


class CaptureWorkspaceTests(unittest.TestCase):
    def test_request_snippet_roundtrip_does_not_turn_text_into_a_file_reference(self):
        row = request()
        row["requestBody"]["text"] = "@test '$HOME' $(echo fixture)\n\n"
        row["requestHeaders"] += [{"name": "authorization", "value": "[redacted]"}, {"name": "x-test", "value": "a'b"}]
        snippets = workspace.snippets(row)
        imported = workspace.import_curl(snippets["curl"])
        self.assertEqual(imported["body"], row["requestBody"]["text"])
        self.assertEqual(imported["url"], row["url"])
        self.assertEqual(imported["headers"], [row["requestHeaders"][0], row["requestHeaders"][2]])
        self.assertTrue(snippets["warnings"])
        self.assertNotIn("[redacted]", snippets["curl"])
        compile(snippets["python"], "<capture>", "exec")
        self.assertIn('request.httpBody = Data("@test \'$HOME\' $(echo fixture)\\n\\n".utf8)', snippets["swift"])
        with self.assertRaises(ValueError):
            workspace.import_curl("curl https://fixture.test/ --data-binary @fixture")

    def test_archive_har_diff_and_performance(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            base = request()
            other = request()
            other["device"] = "android:emulator-2"
            other["responseBody"]["json"] = {"timestamp": 2, "count": 5}
            other["durationMs"], other["status"] = 270, 503
            extra = request()
            extra["path"] = "/extra"
            left = workspace.write_archive(root, "baseline", [base], {})
            right = workspace.write_archive(root, "current", [other, extra], {})
            diff = workspace.compare_sessions(root, left["id"], right["id"], base["device"], base["device"], ["timestamp"])
            self.assertEqual(diff["summary"]["missing"], 1)
            diff = workspace.compare_sessions(root, left["id"], right["id"], base["device"], other["device"], ["timestamp"])
            self.assertEqual(diff["summary"], {"added": 0, "missing": 0, "changed": 1, "slow": 1, "matched": 1})
            self.assertEqual([change["path"] for change in diff["endpoints"][0]["changes"][0]["fields"]], ["/count"])
            self.assertEqual(workspace.performance_summary([base, other])["endpoints"][0]["p95Ms"], 270)
            self.assertEqual(workspace.archives(root)[0]["id"], right["id"])
            path = root / "test.har"
            base["requestHeaders"].append({"name": "authorization", "value": "secret"})
            path.write_text(json.dumps(capture.har(rows=[base])))
            imported = workspace.from_har(path)[0]
            self.assertEqual(imported["query"], base["query"])
            self.assertEqual(imported["requestHeaders"][-1]["value"], "[redacted]")

    def test_pin_survives_retention_and_request_evidence_is_in_the_claim(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            row = request()
            db = capture.writer(root)
            try:
                def stored(item):
                    return item["id"], item["device"], item["host"], capture.encoded(item), "{}"
                capture.put_requests(db, [stored(row)])
                self.assertEqual(workspace.mark_requests(root, [row["id"]], pinned=True, note="fixture")[row["id"]],
                                 {"pinned": True, "note": "fixture"})
                with patch.object(capture, "MAX_ROWS", 1):
                    capture.put_requests(db, [stored(request()), stored(request())])
                    self.assertEqual(len(capture.captured_rows(root)), 2)
                issues = root / "issues"
                issue_id = str(uuid4())
                folder = issues / issue_id
                folder.mkdir(parents=True)
                (folder / "issue.json").write_text(json.dumps({"id": issue_id, "device": row["device"], "name": "fixture", "note": "test"}))
                (folder / "annotated.png").write_bytes(issue_annotations.PNG_HEADER)
                with patch.object(issue_annotations, "ROOT", issues):
                    claim = issue_annotations.claim([issue_id])
                    nearby = {"command": "nearbyIssues", "device": row["device"]}
                    self.assertEqual(workspace.dispatch(root, nearby), [])
                    issue_annotations.update_status(claim["batch_id"], issue_id, "reproduced")
                    issue_annotations.release(claim["batch_id"])
                    self.assertEqual([x["id"] for x in workspace.dispatch(root, nearby)], [issue_id])
                    issue_annotations.link_network_request(issue_id, row)
                    batch = issue_annotations.claim([issue_id])
                    evidence = Path(batch["document_path"]).parent / (issue_id + "-network.json")
                    self.assertEqual(json.loads(evidence.read_text())[0]["id"], row["id"])
                    self.assertIn(evidence.name, batch["document_markdown"])
                    issue_annotations.complete(batch["batch_id"])
                    self.assertEqual(workspace.dispatch(root, nearby), [])
                    self.assertFalse(evidence.exists())
            finally:
                db.close()

    def test_multipart_does_not_show_uploaded_bytes_and_grpc_lists_frame_sizes(self):
        multipart = (b'--demo\r\nContent-Disposition: form-data; name="password"\r\n\r\nfixture-secret\r\n'
                     b'--demo\r\nContent-Disposition: form-data; name="file"; filename="image.png"\r\n'
                     b'Content-Type: image/png\r\n\r\nfixture-bytes\r\n--demo--\r\n')
        parts = capture.body(SimpleNamespace(raw_content=multipart, headers={"content-type": "multipart/form-data; boundary=demo"}))
        self.assertEqual(parts["protocolDetails"], [{"name": "password", "value": "[redacted]"},
                                                   {"name": "file", "value": "image/png · 13 B"}])
        grpc = capture.body(SimpleNamespace(raw_content=b"\x00\x00\x00\x00\x03xyz", headers={"content-type": "application/grpc"}))
        self.assertEqual(grpc["protocolDetails"], [{"name": "消息 1", "value": "3 B"}])
