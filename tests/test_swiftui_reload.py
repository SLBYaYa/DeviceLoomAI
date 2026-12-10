import asyncio
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))

from swiftui_reload import component_source, exchange, SwiftUIWatches


class NativeReload(unittest.IsolatedAsyncioTestCase):
    async def test_ignores_another_request_and_rejects_new_app_session(self):
        with TemporaryDirectory() as tmp:
            folder = Path(tmp)
            host = {"session":"original", "slot":"header"}
            (folder / "host.json").write_text(json.dumps(host))
            (folder / "reply.json").write_text(json.dumps({"session":"original","id":"stale","ok":True,"pid":1}))
            task = asyncio.create_task(exchange(folder, host, str(uuid4()).upper(), "reset"))
            await asyncio.sleep(.08)
            self.assertFalse(task.done())
            (folder / "host.json").write_text('{"session":"replacement"}')
            with self.assertRaisesRegex(ValueError, "unmounted"):
                await task

    async def test_watcher_recovers_after_save_and_stops_at_release(self):
        with TemporaryDirectory() as tmp:
            source = Path(tmp) / "Demo.swift"
            source.write_text("first")
            watchers = SwiftUIWatches()
            reached = asyncio.Event()
            values = []
            async def build(background):
                text = source.read_text()
                values.append(text)
                if background:
                    reached.set()
                if text == "bad":
                    raise ValueError("compile error")
                return {"id":text, "app_pid":42}
            try:
                await watchers.start("device", "app", "slot", [str(source)], "Demo", build)
                source.write_text("bad")
                await asyncio.wait_for(reached.wait(), 3)
                reached.clear()
                source.write_text("new")
                await asyncio.wait_for(reached.wait(), 3)
                self.assertEqual(values, ["first", "bad", "new"])
                status, _ = watchers.active["device", "app", "slot"]
                self.assertEqual(status["last_run"], "new")
            finally:
                await watchers.stop_device("device")
            self.assertEqual(watchers.active, {})

    def test_component_inputs(self):
        with self.assertRaisesRegex(ValueError, "Swift type"):
            component_source([], "Not.A.Type()")
        with self.assertRaisesRegex(ValueError, "one or more"):
            component_source([], "ValidType")
