import asyncio
from pathlib import Path
import sys
import unittest
from unittest.mock import AsyncMock, Mock, patch

import httpx

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
import dashboard
import dashboard_preview as preview
import control
import devices
import server
import tempfile


class PreviewTests(unittest.IsolatedAsyncioTestCase):
    async def test_discovery_only_guest_does_not_start_a_controller(self):
        inventory = AsyncMock(return_value=[{"udid": "android:emulator-5554"}])
        connection = control.Connection("local", inventory=inventory)
        self.assertEqual(await connection.call("list_devices", {}), inventory.return_value)
        self.assertIsNone(connection.task)
        await connection.close()

    @unittest.skipUnless(hasattr(devices, "fcntl"), "requires flock")
    def test_busy_follows_the_lock_not_the_filename(self):
        key = "android:emulator-5554"
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            with (root / key).open("w") as handle:
                self.assertFalse(devices.device_busy(key, root))
                devices.fcntl.flock(handle, devices.fcntl.LOCK_EX)
                self.assertTrue(devices.device_busy(key, root))
            self.assertFalse(devices.device_busy(key, root))

    async def test_rotate_uses_natural_tablet_orientation_and_rejects_physical(self):
        device = "android:emulator-5554"
        data = (b"Viewport INTERNAL: displayId=0, isActive=[0], logicalFrame=[0, 0, 16, 20]\n"
                b"Viewport INTERNAL: displayId=0, orientation=0, logicalFrame=[0, 0, 2560, 1600], "
                b"physicalFrame=[0, 0, 2560, 1600]")
        with patch.object(server.leases, "require", side_effect=lambda d: d), patch.object(server, "adb", return_value="adb"), \
                patch.object(server, "run", AsyncMock(side_effect=[data, b"Pixel Tablet", b""])) as run:
            await server.rotate_display(device, "portrait")
            self.assertEqual(run.await_args.args[-4:], ("wm", "user-rotation", "lock", "1"))
            with self.assertRaisesRegex(ValueError, "simulator or emulator"):
                await server.rotate_display("android:physical", "portrait")
            self.assertEqual(run.await_count, 3)

    async def test_two_viewers_share_one_source_and_skip_stale_frames(self):
        hub = preview.PreviewHub()
        process = Mock(returncode=None, stdout=asyncio.StreamReader(), communicate=AsyncMock())
        with patch.object(asyncio, "create_subprocess_exec", return_value=process) as spawn:
            first = hub.stream("device", ["helper"], lambda: True)
            second = hub.stream("device", ["helper"], lambda: True)
            packet = bytes([0, 0, 0, 1])
            process.stdout.feed_data(packet + b"a")
            self.assertEqual(await anext(first), packet + b"a")
            self.assertEqual(await anext(second), packet + b"a")
            spawn.assert_awaited_once()
            await first.aclose()
            process.terminate.assert_not_called()
            process.stdout.feed_data(packet + b"b" + packet + b"c")
            self.assertEqual(await anext(second), packet + b"c")
            await second.aclose()
            process.terminate.assert_called_once()
            self.assertFalse(hub.sources)

    async def test_oversize_frame_ends_stream(self):
        hub = preview.PreviewHub()
        process = Mock(returncode=None, stdout=asyncio.StreamReader(), communicate=AsyncMock())
        with patch.object(asyncio, "create_subprocess_exec", return_value=process):
            process.stdout.feed_data((preview.MAX_FRAME + 1).to_bytes(4, "big"))
            stream = hub.stream("device", ["helper"], lambda: True)
            self.assertIsNone(await asyncio.wait_for(anext(stream, None), 1))
            self.assertFalse(hub.sources)

    async def test_no_duplicate_on_lost_tap_acknowledgement(self):
        channel = preview.LiveInput()
        process = Mock(returncode=None, stdout=asyncio.StreamReader(), communicate=AsyncMock())
        process.stdin.drain = AsyncMock()
        channel.channels["device"] = process
        process.stdout.feed_data(b"unavailable\nok\nuncertain\n")
        self.assertFalse(await channel.tap("device", .25, .5))
        self.assertTrue(await channel.tap("device", .25, .5))
        with self.assertRaisesRegex(ValueError, "did not confirm"):
            await channel.tap("device", .25, .5)
        self.assertEqual(process.stdin.write.call_count, 3)
        process.terminate.assert_called_once()
        self.assertFalse(channel.channels)

    async def test_page_exit_drains_an_inflight_call_and_releases_the_lease(self):
        app = dashboard.make_app("owner")
        started, done = asyncio.Event(), asyncio.Event()

        async def call(*_):
            started.set()
            await done.wait()
            return "ok"

        with patch.object(dashboard, "Connection") as factory:
            peer = factory.return_value
            peer.ready = asyncio.get_running_loop().create_future()
            peer.ready.set_result(None)
            peer.call, peer.close = call, AsyncMock()
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://localhost",
                                         headers={"Authorization": "Bearer owner"}) as client:
                client.headers["X-SimGrid-Session"] = (await client.post("/api/sessions")).json()["session"]
                pending = asyncio.create_task(client.post("/api/call", json={"tool": "tap_fraction"}))
                await asyncio.wait_for(started.wait(), 1)
                self.assertEqual((await client.delete("/api/sessions")).status_code, 409)
                self.assertEqual((await client.delete("/api/sessions?leaving=1")).status_code, 202)
                peer.close.assert_not_awaited()
                done.set()
                self.assertEqual((await pending).status_code, 200)
                peer.close.assert_awaited_once()
                self.assertEqual((await client.get("/api/screen?device=missing&live=1")).status_code, 409)
