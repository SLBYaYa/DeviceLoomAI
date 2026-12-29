import asyncio
from ipaddress import IPv4Interface
from pathlib import Path
import struct
import sys
from tempfile import TemporaryDirectory
import time
import unittest
from unittest.mock import AsyncMock, patch
from uuid import uuid4
import zlib

import httpx

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
import dashboard
import dashboard_annotations as annotations
import dashboard_preview
import issue_annotations


class SharedFeedback(unittest.IsolatedAsyncioTestCase):
    device = "android:emulator-1234"

    async def test_guest_cannot_read_or_mark_another_sessions_frame(self):
        hub = dashboard_preview.PreviewHub()
        app = dashboard.make_app("test", interface=IPv4Interface("127.0.0.1/8"), preview_hub=hub)
        with patch.object(dashboard, "Connection") as mock, patch("device_backend.capture", return_value=b"image"):
            peer = mock.return_value
            peer.ready = asyncio.get_running_loop().create_future()
            peer.ready.set_result(None)
            peer.call = AsyncMock(return_value=[dict(udid=self.device, name="Fold")])
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://127.0.0.1:1234",
                                         headers={"Authorization":"Bearer test"}) as c:
                keys = [(await c.post("/api/sessions")).json()["session"] for _ in range(2)]
                c.headers["X-SimGrid-Session"] = keys[0]
                image = await c.get("/api/screen", params={"device":self.device})
                mark = dict(device=self.device, frame=image.headers["X-Preview-Id"], x=.5, y=.4, note="note")
                self.assertEqual((await c.get("/api/annotations")).status_code, 403)
                c.headers["X-SimGrid-Session"] = keys[1]
                self.assertEqual((await c.post("/api/annotations", json=mark)).status_code, 400)
                c.headers["X-SimGrid-Session"] = keys[0]
                for invalid in [dict(x=-.1),dict(y=True),dict(note=" "),dict(note="x"*121),dict(device="fake")]:
                    self.assertEqual((await c.post("/api/annotations", json={**mark,**invalid})).status_code,400)
                app.state.paused = True
                self.assertEqual((await c.post("/api/annotations", json=mark)).status_code,409)
                self.assertIsNone(hub.last_issue)

    async def test_pause_during_render_prevents_publish_and_old_frames_expire(self):
        frames = annotations.Frames()
        frames.remember("a",self.device,"Fold",b"image")
        mark = dict(device=self.device,frame="a",note="test",x=.3,y=.2)
        def render(folder, *_):
            item = str(uuid4())
            (Path(folder)/item).mkdir()
            return item
        with TemporaryDirectory() as folder, patch.object(issue_annotations,"ROOT",Path(folder)), patch.object(annotations,"_render",render):
            with self.assertRaises(ValueError):
                await frames.submit(mark,True,iter([True,False]).__next__)
            self.assertEqual(list(Path(folder).iterdir()),[])
            with patch.object(time,"monotonic",return_value=time.monotonic()+601):
                frames.prune()
            self.assertEqual(frames.size,0)

    @unittest.skipUnless(sys.platform=="darwin" and dashboard_preview.PREVIEW.exists(),"requires native helper")
    async def test_guest_annotation_is_a_native_pending_issue(self):
        def chunk(kind,data):
            return struct.pack("!I",len(data))+kind+data+struct.pack("!I",zlib.crc32(kind+data))
        png = (issue_annotations.PNG_HEADER + chunk(b"IHDR",struct.pack("!2I5B",400,800,8,2,0,0,0))
               + chunk(b"IDAT",zlib.compress((b"\0"+b"\x90"*1200)*800))+chunk(b"IEND",b""))
        frames = annotations.Frames()
        frames.remember("frame.1", self.device, "Fold", b"jpeg"+png, offset=4)
        mark = dict(device=self.device,frame="frame.1",note="中文标注",x=.25,y=.8)
        with TemporaryDirectory() as folder,patch.object(issue_annotations,"ROOT",Path(folder)):
            issue, number = await frames.submit(mark,True,lambda:True)
            self.assertEqual(number, 1)
            self.assertEqual(await frames.submit(mark,True,lambda:True),(issue, number))
            item,shot = issue_annotations.get(issue)
            self.assertEqual(item["issue_number"], number)
            self.assertEqual((item["status"],item["source"],item["note"]),("pending","guest","中文标注"))
            self.assertEqual((item["x"],item["y"],item["name"]),(.25,.8,"Fold"))
            self.assertNotEqual(png,shot)

    async def test_lost_heartbeat_releases_even_when_preview_is_streaming(self):
        with patch.object(dashboard, "Connection") as mock:
            session = dashboard.Session("local")
            mock.return_value.call = AsyncMock()
            session.controls[self.device] = "id"
            session.heartbeat -= 21
            session.last = time.monotonic()
            await session.release_idle_guest()
            mock.return_value.call.assert_awaited_once_with("release_device",{"device":self.device})
            self.assertFalse(session.controls)
