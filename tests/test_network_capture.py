import gzip
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import time
from types import SimpleNamespace
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
import network_capture as capture


class CaptureStoreTests(unittest.TestCase):
    def test_preserves_duplicate_query_values_and_masks_url_credentials(self):
        url, query = capture.clean_url("https://user:secret@api.test/v1?fields=id&fields=name&access_token=raw")
        self.assertEqual(query, [{"name": "fields", "value": "id"}, {"name": "fields", "value": "name"},
                                 {"name": "access_token", "value": "[redacted]"}])
        self.assertEqual(url, "https://api.test/v1?fields=id&fields=name&access_token=%5Bredacted%5D")

    def test_bounded_gzip_body_and_nested_redaction(self):
        headers = {"content-type": "application/json", "content-encoding": "gzip"}
        text = json.dumps({"account": {"accessToken": "secret", "name": "fixture"},
                           "masterKeys": ["secret"], "email": "test@example.com"}).encode()
        compressed = gzip.compress(text)
        result = capture.body(SimpleNamespace(raw_content=compressed, headers=headers))
        self.assertEqual(result["bytes"], len(compressed))
        self.assertEqual(result["json"], {"account": {"accessToken": "[redacted]", "name": "fixture"},
                                          "masterKeys": "[redacted]", "email": "[redacted]"})
        compressed = gzip.compress(b" " * (capture.BODY_LIMIT + 1))
        result = capture.body(SimpleNamespace(raw_content=compressed, headers=headers))
        self.assertEqual(result["format"], "omitted")

    def test_owned_requests_and_cursor(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            db = capture.writer(root)
            try:
                capture.put_requests(db, [
                    (str(n), device, "api.test", json.dumps({"id": str(n)}), '{"detail": true}')
                    for n, device in enumerate(["android:emulator-1", "android:emulator-2", "android:emulator-1",
                                                "android:emulator-1"])
                ])
                rows = capture.list_requests("android:emulator-1", limit=1, root=root)
                self.assertEqual(rows, [{"id": "3", "sequence": 4}])
                rows = capture.list_requests("android:emulator-1", after=1, limit=1, root=root)
                self.assertEqual(rows, [{"id": "2", "sequence": 3}])
                capture.put_requests(db, [("tls", "android:emulator-1", "api.test", '{"id":"tls","kind":"tunnel"}', '{}')])
                rows = capture.list_requests("android:emulator-1", limit=1, root=root)
                self.assertEqual(rows[0]["id"], "3")
                rows = capture.list_requests("android:emulator-1", limit=1, root=root, include_connections=True)
                self.assertEqual(rows[0]["id"], "tls")
                self.assertEqual(capture.get_request("android:emulator-1", "2", root), {"id": "2", "detail": True})
                with self.assertRaises(ValueError):
                    capture.get_request("android:emulator-2", "2", root)
            finally:
                db.close()

    def test_cross_device_diffs_distinguish_missing_and_uncaptured_data(self):
        endpoint = {"host": "api.test", "method": "GET", "path": "/", "url": "https://api.test/",
                    "durationMs": 5, "query": [], "requestBody": {"format": "empty", "text": ""}}
        left = dict(endpoint, id="a", device="android:emulator-1", status=200,
                    responseBody={"format": "json", "text": "", "json": {"a/b": 2}})
        right = dict(endpoint, id="b", device="android:emulator-2", status=503,
                     responseBody={"format": "json", "text": "", "json": {"a/b": None, "retry": True}})
        changes = capture.compare_requests(left, right)["responseBody"]["changes"]
        self.assertEqual(changes, [{"path": "/a~1b", "op": "replace", "left": 2, "right": None},
                                   {"path": "/retry", "op": "add", "right": True}])
        right["responseBody"]["format"] = "omitted"
        self.assertFalse(capture.compare_requests(left, right)["responseBody"]["comparable"])
        right["host"] = "different.test"
        with self.assertRaises(ValueError):
            capture.compare_requests(left, right)

    def test_websocket_messages_mask_secrets_and_respect_device_ownership(self):
        preview = capture.websocket_payload(b'{"token":"hidden","data":{"password":"private","count":3}}', True)
        self.assertEqual(json.loads(preview["text"]), {"token": "[redacted]", "data": {"password": "[redacted]", "count": 3}})
        self.assertEqual(capture.websocket_payload(b"secret binary", False), {"format": "omitted", "text": ""})
        self.assertEqual(capture.websocket_payload(b"A" * (capture.WEBSOCKET_PREVIEW + 1), True)["format"], "omitted")
        with TemporaryDirectory() as directory:
            root = Path(directory)
            db = capture.writer(root)
            try:
                capture.put_requests(db, [("ws", "android:emulator-1", "api.test", '{"websocket":true}', "{}")],
                                     [("ws", capture.encoded(preview)), ("missing", capture.encoded(preview)),
                                      ("ws", capture.encoded({"type": "binary", "bytes": 12}))])
                newest, oldest = capture.list_websocket_messages("android:emulator-1", "ws", root=root)
                self.assertEqual(newest["type"], "binary")
                self.assertEqual(capture.list_websocket_messages("android:emulator-1", "ws", after=oldest["sequence"], root=root), [newest])
                with self.assertRaises(ValueError):
                    capture.list_websocket_messages("android:emulator-2", "ws", root=root)
                self.assertEqual(db.execute("SELECT count(*) FROM websocket_messages").fetchone(), (2,))
            finally:
                db.close()

    def test_clear_preserves_pins_and_ignores_pending_old_requests(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            db = capture.writer(root)
            device = "android:emulator-1"

            def row(key, started):
                return key, device, "api.test", json.dumps({"id": key, "startedAt": started}), "{}"

            try:
                started = time.time()
                capture.put_requests(db, [row("pin", started), row("remove", started)], [("remove", "{}")])
                db.execute("INSERT INTO request_marks (request_id, pinned) VALUES ('pin', 1)")
                last_sequence = capture.list_requests(device, limit=1, root=root)[0]["sequence"]
                self.assertEqual(capture.clear_requests(db), 1)
                capture.put_requests(db, [row("pending", started - 1), row("new", time.time())])
                self.assertEqual([item["id"] for item in capture.list_requests(device, root=root)], ["new", "pin"])
                self.assertEqual([item["id"] for item in capture.list_requests(device, root=root, after=last_sequence)], ["new"])
                self.assertEqual(db.execute("SELECT COUNT(*) FROM websocket_messages").fetchone()[0], 0)
            finally:
                db.close()
