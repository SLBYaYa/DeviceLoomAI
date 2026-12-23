import asyncio
import ipaddress
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import AsyncMock, patch
from urllib.parse import urlsplit

import httpx

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
import dashboard
import dashboard_lan
from devices import Leases
import server


class HandoffTests(unittest.IsolatedAsyncioTestCase):
    async def test_takeover_drains_input_and_transfers_only_the_selected_guest_device(self):
        app = dashboard.make_app("guest", interface=ipaddress.IPv4Interface("127.0.0.1/8"), control=True)
        first, second = "android:one", "android:two"
        started, done = asyncio.Event(), asyncio.Event()

        async def call(tool, arguments):
            if tool == "touch_fraction":
                started.set()
                await done.wait()
            return arguments["device"]

        class Fake:
            def __init__(self, *args, **kwargs):
                self.call, self.close = AsyncMock(side_effect=call), AsyncMock()

        with patch.object(dashboard, "Connection", Fake):
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://127.0.0.1:8080",
                                         headers={"Authorization": "Bearer guest"}) as client:
                async def new():
                    key = (await client.post("/api/sessions", json={})).json()["session"]
                    session = app.state.sessions[key]
                    session.remember_devices([{"udid": first}, {"udid": second}])
                    return {"X-SimGrid-Session": key}, session

                def send(headers, tool="claim_device", device=first):
                    return client.post("/api/call", headers=headers, json={"tool": tool, "arguments": {"device": device}})

                a, old = await new()
                b, new_owner = await new()
                self.assertEqual((await send(a)).status_code, 200)
                self.assertEqual((await send(a, device=second)).status_code, 200)
                channel, other = old.inputs[first], old.inputs[second]
                old_id = old.controls[first]
                marker = old.preview = object()
                pending = asyncio.create_task(send(a, "touch_fraction"))
                await asyncio.wait_for(started.wait(), 1)
                takeover = asyncio.create_task(send(b))
                await asyncio.sleep(.02)
                self.assertFalse(takeover.done())
                done.set()
                self.assertEqual((await pending).status_code, 200)
                self.assertEqual((await takeover).status_code, 200)
                self.assertIs(old.preview, marker)
                self.assertEqual(old.inputs, {second: other})
                self.assertEqual(new_owner.inputs, {first: channel})
                self.assertNotEqual(old_id, new_owner.controls[first])
                self.assertEqual([c.args[0] for c in channel.call.await_args_list],
                                 ["claim_device", "touch_fraction", "claim_device"])
                state = (await client.get("/api/live", headers=a, params={"device": first})).json()
                self.assertTrue(state["takenOver"] and state["transferable"] and not state["controlled"])
                for action in ("tap_fraction", "touch_fraction", "release_device", "press_button"):
                    self.assertEqual((await send(a, action)).status_code, 409)
                self.assertEqual((await send(a, "tap_fraction", second)).status_code, 200)
                self.assertEqual((await send(b, "tap_fraction")).status_code, 200)
                self.assertEqual((await send(a)).status_code, 200)
                self.assertNotIn(first, old.taken)
                # Late packets from the same page's first turn cannot affect
                # the new one even if they arrive after a full round trip.
                late = {**a, "X-SimGrid-Control": old_id}
                self.assertEqual((await send(late, "release_device")).status_code, 409)
                self.assertEqual((await send(late, "touch_fraction")).status_code, 409)
                self.assertIn(first, old.controls)
                await client.delete("/api/sessions", headers=b)
                channel.close.assert_not_awaited()
                self.assertEqual((await send(a, "release_device")).status_code, 200)
                channel.close.assert_awaited_once()
                await client.delete("/api/sessions", headers=a)
                other.close.assert_awaited_once()

    async def test_simultaneous_guest_claims_are_serial_and_failed_transfer_frees_the_channel(self):
        app = dashboard.make_app("guest", interface=ipaddress.IPv4Interface("127.0.0.1/8"), control=True)
        device = "android:one"

        class Fake:
            def __init__(self, *args, **kwargs):
                self.call = AsyncMock(side_effect=self.claim)
                self.close = AsyncMock()

            async def claim(self, tool, arguments):
                await asyncio.sleep(.01)
                return arguments["device"]

        with patch.object(dashboard, "Connection", Fake):
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://127.0.0.1:8080",
                                         headers={"Authorization": "Bearer guest"}) as client:
                keys = [(await client.post("/api/sessions", json={})).json()["session"] for _ in range(3)]
                def claim(key):
                    return client.post("/api/call", headers={"X-SimGrid-Session": key},
                                       json={"tool": "claim_device", "arguments": {"device": device}})

                results = await asyncio.gather(*(claim(k) for k in keys))
                self.assertEqual([r.status_code for r in results], [200, 200, 200])
                sessions = app.state.sessions
                (winner,) = [k for k in keys if device in sessions[k].controls]
                channel = sessions[winner].inputs[device]
                self.assertEqual(channel.call.await_count, 3)
                channel.call.side_effect = ValueError("unavailable")
                self.assertEqual((await claim(next(k for k in keys if k != winner))).status_code, 400)
                channel.close.assert_awaited_once()
                self.assertTrue(all(not s.inputs and not s.controls for s in sessions.values()))
                self.assertEqual((await claim(winner)).status_code, 200)
                for key in keys:
                    await client.delete("/api/sessions", headers={"X-SimGrid-Session": key})

    async def test_live_duo_repairs_only_a_stalled_handshake_once_while_leased(self):
        device = "00000000-0000-0000-0000-000000000123"
        with TemporaryDirectory() as temp:
            leases = Leases(Path(temp))
            async def recover(*args, **kwargs):
                self.assertEqual(leases.require(device), device)

            with (patch.object(server, "leases", leases),
                  patch.object(server, "inventory", AsyncMock(return_value=[{"udid": device}])),
                  patch.object(server, "run", AsyncMock(side_effect=recover)) as run,
                  patch.object(server, "local_duo", return_value=True) as duo,
                  patch.object(server.live_input, "prepare", AsyncMock(return_value=True)),
                  patch.object(server.live_input, "release", AsyncMock()),
                  patch.object(server.live_input, "send", AsyncMock()) as send):
                stalled = server.SimulatorHIDTimeout()
                send.side_effect = [stalled, True]
                self.assertEqual(await server.claim_device(device, interactive=True), device)
                self.assertTrue(all(c.args == (device, "ready") for c in send.await_args_list))
                run.assert_awaited_once_with("xcrun", "simctl", "spawn", device, "launchctl", "kickstart",
                                             "-k", "system/com.apple.coredevice.dtuhidd", timeout=4)
                run.reset_mock()
                send.side_effect = [stalled, stalled]
                with self.assertRaises(server.SimulatorHIDTimeout):
                    await server.claim_device(device, interactive=True)
                self.assertNotIn(device, leases.files)
                run.assert_awaited_once()
                run.reset_mock()
                send.side_effect = [False, stalled]
                with self.assertRaises(ValueError):
                    await server.claim_device(device, interactive=True)
                duo.return_value = False
                with self.assertRaises(server.SimulatorHIDTimeout):
                    await server.claim_device(device, interactive=True)
                run.assert_not_awaited()
                self.assertNotIn(device, leases.files)

    async def test_local_live_control_does_not_include_workflow_claims(self):
        device = "android:emulator-1024"
        app = dashboard.make_app("owner")
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://localhost",
                                     headers={"Authorization": "Bearer owner"}) as client:
            with patch.object(dashboard, "Connection") as factory:
                peer = factory.return_value
                peer.ready = asyncio.get_running_loop().create_future()
                peer.ready.set_result(None)
                peer.call = AsyncMock(return_value=device)
                peer.close = AsyncMock()
                session = (await client.post("/api/sessions", json={})).json()["session"]
                client.headers["X-SimGrid-Session"] = session
                claim = {"tool": "claim_device", "arguments": {"device": device}}
                self.assertEqual((await client.post("/api/call", json=claim)).status_code, 200)
                self.assertFalse((await client.get("/api/lan/state")).json()["owners"])
                await client.post("/api/call", json={**claim, "tool": "release_device"})
                await client.post("/api/call", json={**claim, "live": True})
                owner = (await client.get("/api/lan/state")).json()["owners"][device]
                self.assertFalse(owner["guest"])
                response = await client.post("/api/lan/interrupt", json={"device": device, "id": owner["id"]})
                self.assertEqual(response.status_code, 200)
                peer.call.assert_awaited_with("release_device", {"device": device})
                self.assertFalse(response.json()["owners"])
                await client.delete("/api/sessions")

    async def test_pause_drains_a_claim_that_has_not_yet_finished(self):
        app = dashboard.make_app("guest", interface=ipaddress.IPv4Interface("127.0.0.1/8"), control=True)
        device = "android:emulator-1030"
        started, done = asyncio.Event(), asyncio.Event()
        calls = []

        async def call(tool, arguments):
            calls.append(tool)
            if tool == "claim_device":
                started.set()
                await done.wait()
            return device

        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://127.0.0.1:8080",
                                     headers={"Authorization": "Bearer guest"}) as client:
            with patch.object(dashboard, "Connection") as factory:
                peer = factory.return_value
                peer.ready = asyncio.get_running_loop().create_future()
                peer.ready.set_result(None)
                peer.call, peer.close = call, AsyncMock()
                key = (await client.post("/api/sessions", json={})).json()["session"]
                client.headers["X-SimGrid-Session"] = key
                body = {"tool": "claim_device", "arguments": {"device": device}}
                claim = asyncio.create_task(client.post("/api/call", json=body))
                await asyncio.wait_for(started.wait(), 1)
                app.state.paused = True
                session = app.state.sessions[key]
                drain = asyncio.create_task(session.interrupt())
                await asyncio.sleep(0)
                done.set()
                self.assertEqual((await claim).status_code, 409)
                await asyncio.wait_for(drain, 1)
                self.assertFalse(session.controls)
                self.assertEqual(calls, ["claim_device", "release_device"])
                await client.delete("/api/sessions")

    async def test_pause_interrupt_and_resume_keep_authority_on_the_host(self):
        app = dashboard.make_app("local")
        loopback = ipaddress.IPv4Interface("127.0.0.1/8")
        device = "android:emulator-1010"

        class Fake:
            def __init__(self, *args, **kwargs):
                self.ready = asyncio.get_running_loop().create_future()
                self.ready.set_result(None)
                self.call = AsyncMock(return_value="ok")
                self.close = AsyncMock()

        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://127.0.0.1:0",
                                     headers={"Authorization": "Bearer local"}) as host:
            with patch.object(dashboard_lan, "lan_interface", return_value=loopback), patch.object(dashboard,"Connection",Fake):
                share = (await host.post("/api/lan", json={"control":True})).json()
                try:
                    url = urlsplit(share["url"])
                    async with httpx.AsyncClient(base_url="http://" + url.netloc,trust_env=False,
                            headers={"Authorization":"Bearer " + url.fragment}) as guest:
                        guest.headers["X-SimGrid-Session"] = (await guest.post("/api/sessions",json={})).json()["session"]
                        def call(tool):
                            return guest.post("/api/call",json={"tool":tool,"arguments":{"device":device}})
                        for route in ("pause","resume","interrupt","state"):
                            self.assertEqual((await guest.post("/api/lan/"+route,json={})).status_code,403)
                        self.assertEqual((await guest.get("/api/lan/state")).status_code,403)
                        self.assertEqual((await call("claim_device")).status_code,200)
                        owner = (await host.get("/api/lan/state")).json()["owners"][device]
                        self.assertTrue(owner["guest"])
                        interrupt = {"device":device,"id":owner["id"]}
                        self.assertEqual((await host.post("/api/lan/interrupt",json=interrupt)).status_code,200)
                        self.assertEqual((await call("tap_fraction")).status_code,409)
                        self.assertFalse((await guest.get("/api/live",params={"device":device})).json()["controlled"])
                        self.assertEqual((await call("claim_device")).status_code,200)
                        self.assertEqual((await host.post("/api/lan/interrupt",json=interrupt)).status_code,409)
                        self.assertEqual((await call("tap_fraction")).status_code,200)
                        self.assertTrue((await host.post("/api/lan/pause")).json()["paused"])
                        self.assertEqual((await host.get("/api/lan/state")).json()["owners"],{})
                        self.assertEqual((await call("claim_device")).status_code,409)
                        self.assertEqual((await guest.get("/api/screen",params={"device":device})).status_code,409)
                        self.assertEqual((await host.post("/api/lan/resume")).json()["url"],share["url"])
                        self.assertEqual((await call("tap_fraction")).status_code,409)
                        self.assertEqual((await call("claim_device")).status_code,200)
                finally:
                    await host.delete("/api/lan")

    async def test_ai_release_is_per_device_and_generation_and_waits_for_current_action(self):
        with TemporaryDirectory() as temp:
            leases = Leases(Path(temp), announce_ai=True)
            peer = Leases(Path(temp))
            a,b = "android:one","android:two"
            with patch.object(server,"leases",leases),patch.object(server,"close_controls",new_callable=AsyncMock) as close:
                leases.claim(a)
                leases.claim(b)
                old = leases.identities[a]
                leases.release(a)
                leases.claim(a)
                (leases.controllers/("stop-"+old)).touch()
                self.assertEqual(leases.pending_interrupts(),[])
                async with server.queues[a]:
                    (leases.controllers/("stop-"+leases.identities[a])).touch()
                    monitor = asyncio.create_task(server.accept_interrupts())
                    await asyncio.sleep(.35)
                    with self.assertRaises(ValueError):
                        peer.claim(a)
                try:
                    for _ in range(30):
                        if a not in leases.files:
                            break
                        await asyncio.sleep(.02)
                    self.assertEqual(peer.claim(a),a)
                    self.assertEqual(leases.require(b),b)
                    close.assert_awaited_once_with(a)
                finally:
                    monitor.cancel()
                    await asyncio.gather(monitor,return_exceptions=True)
                    peer.close()
                    leases.close()
