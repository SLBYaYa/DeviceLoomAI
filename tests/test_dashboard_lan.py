import asyncio
import ipaddress
from pathlib import Path
import sys
import unittest
from unittest.mock import AsyncMock, patch
from urllib.parse import urlsplit

import httpx

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
import dashboard
import dashboard_lan


class DashboardLanTests(unittest.IsolatedAsyncioTestCase):
    address = ipaddress.IPv4Interface("192.168.40.2/23")
    origin = "http://192.168.40.2:62824"

    def client(self, *, control=False, ip="192.168.41.50"):
        app = dashboard.make_app("guest", interface=self.address, control=control)
        transport = httpx.ASGITransport(app=app, client=(ip, 1234))
        return httpx.AsyncClient(transport=transport, base_url=self.origin)

    async def test_guest_authentication_checks_network_host_origin_and_token(self):
        async with self.client(ip="192.168.42.1") as client:
            self.assertEqual((await client.get("/", headers={"X-Forwarded-For":"192.168.40.5"})).status_code, 403)
        async with self.client() as client:
            page = await client.get("/?lang=en")
            self.assertIn('data-guest="view"', page.text)
            self.assertEqual(page.headers["Referrer-Policy"], "no-referrer")
            self.assertEqual((await client.get("/api/runs")).status_code, 401)
            client.headers["Authorization"] = "Bearer local"
            self.assertEqual((await client.get("/api/ping")).status_code, 401)
            client.headers["Authorization"] = "Bearer guest"
            for headers in [{"Host":"127.0.0.1:62824"}, {"Host":"other.local"}, {"Origin":"https://other.local"}]:
                self.assertEqual((await client.get("/api/ping", headers=headers)).status_code, 403)
            self.assertEqual((await client.get("/api/ping", headers={"Origin":self.origin})).status_code, 200)

    async def test_opening_guest_preview_includes_inventory_without_claiming(self):
        devices = [{"udid": "android:emulator-1234", "name": "Phone"}]
        for control in (False, True):
            async with self.client(control=control) as client:
                client.headers["Authorization"] = "Bearer guest"
                with patch.object(dashboard, "Connection") as factory:
                    peer = factory.return_value
                    peer.call = AsyncMock(return_value=devices)
                    peer.close = AsyncMock()
                    result = await client.post("/api/sessions", json={"includeDevices": True})
                    self.assertEqual(201, result.status_code)
                    self.assertEqual(devices, result.json()["devices"])
                    self.assertFalse(result.json()["paused"])
                    self.assertEqual(peer.warm.call_count, int(control))
                    peer.call.assert_awaited_once_with("list_devices", {})
                    client.headers["X-SimGrid-Session"] = result.json()["session"]
                    self.assertEqual(204, (await client.delete("/api/sessions")).status_code)

    async def test_guests_only_get_the_intended_local_device_tools(self):
        for control in (False, True):
            async with self.client(control=control) as client:
                client.headers["Authorization"] = "Bearer guest"
                self.assertEqual((await client.get("/api/hosts")).json(), ["local"])
                for path in ["lan", "device-agent", "draft", "editor/setup", "team/manage", "appearance",
                             "project", "workflows", "execute"]:
                    self.assertEqual((await client.post("/api/" + path, json={})).status_code, 403)
                self.assertEqual((await client.get("/api/lan")).status_code, 403)
                self.assertEqual((await client.delete("/api/lan")).status_code, 403)
                self.assertEqual((await client.post("/api/sessions", json={"host":"lab"})).status_code, 400)
                with patch.object(dashboard, "Connection") as factory:
                    peer = factory.return_value
                    peer.ready = asyncio.get_running_loop().create_future()
                    peer.ready.set_result(None)
                    peer.call = AsyncMock(return_value=[])
                    peer.close = AsyncMock()
                    session = (await client.post("/api/sessions", json={})).json()["session"]
                    client.headers["X-SimGrid-Session"] = session
                    args = {"device": "android:emulator-1234"}
                    for tool, expected in [("list_devices", 200), ("tap_fraction", 409 if control else 403),
                                           ("touch_fraction", 409 if control else 403),
                                           ("rotate_display", 409 if control else 403), ("press_button", 409 if control else 403),
                                           ("claim_device", 200 if control else 403), ("tap_fraction", 200 if control else 403),
                                           ("touch_fraction", 200 if control else 403),
                                           ("rotate_display", 200 if control else 403), ("press_button", 200 if control else 403),
                                           ("cloud_device_start", 403), ("run_e2e_project", 403)]:
                        response = await client.post("/api/call", json={"tool":tool,"arguments":args if tool != "list_devices" else {}})
                        self.assertEqual(response.status_code, expected, tool)
                    self.assertEqual((await client.delete("/api/sessions")).status_code, 204)
                    peer.close.assert_awaited_once()

    async def test_guest_links_never_serve_run_history_or_artifacts(self):
        for control in (False, True):
            async with self.client(control=control) as client:
                client.headers["Authorization"] = "Bearer guest"
                for page in ("/?lang=en", "/static/index.html?lang=zh-Hans&panel=agent"):
                    html = (await client.get(page)).text
                    self.assertIn('id="devices"', html)
                    for name in ("runsTab", "runs", "history", "sharing", "detail"):
                        self.assertNotIn(f'id="{name}"', html)
                for path in ("runs", "runs/", "runs/test", "runs/test/screenshots/step.png",
                             "runs/test/video.mov", "runs%2Ftest%2Freport.json"):
                    self.assertEqual((await client.get("/api/" + path)).status_code, 403, path)

    async def test_host_retains_run_history_and_artifacts(self):
        transport = httpx.ASGITransport(app=dashboard.make_app("owner"))
        async with httpx.AsyncClient(transport=transport, base_url="http://localhost",
                                     headers={"Authorization": "Bearer owner"}) as host:
            self.assertIn('id="runsTab"', (await host.get("/")).text)
            with patch.object(dashboard, "history", return_value=[{"id":"test"}]), \
                 patch.object(dashboard, "projects", return_value={}), \
                 patch.object(dashboard, "details", return_value={"name":"Test"}), \
                 patch.object(dashboard, "run_directory", return_value=Path(__file__).parent):
                self.assertEqual((await host.get("/api/runs")).json(), [{"id":"test"}])
                self.assertEqual((await host.get("/api/runs/test")).json(), {"name":"Test"})
                file = await host.get("/api/runs/test/" + Path(__file__).name)
                self.assertEqual(file.content, Path(__file__).read_bytes())

    async def test_local_sharing_is_opt_in_and_revokes_old_links(self):
        # Exercise the real guest listener without advertising a test service on the LAN.
        app = dashboard.make_app("local")
        loopback = ipaddress.IPv4Interface("127.0.0.1/8")
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://127.0.0.1:0") as host:
            self.assertEqual((await host.post("/api/lan", json={})).status_code, 401)
            host.headers["Authorization"] = "Bearer local"
            self.assertIsNone((await host.get("/api/lan")).json()["url"])
            with patch.object(dashboard_lan, "lan_interface", return_value=loopback):
                try:
                    for control in (False, True):
                        share = (await host.post("/api/lan", json={"control":control})).json()
                        self.assertEqual(share, (await host.get("/api/lan")).json())
                        url = urlsplit(share["url"])
                        async with httpx.AsyncClient(base_url=f"http://{url.netloc}", trust_env=False) as client:
                            if control:
                                client.headers["Authorization"] = "Bearer " + old
                                self.assertEqual((await client.get("/api/ping")).status_code, 401)
                            client.headers["Authorization"] = "Bearer " + url.fragment
                            self.assertEqual((await client.get("/api/ping")).status_code, 200)
                            self.assertEqual("claim_device" in (await client.get("/api/tools")).json(), control)
                            old = url.fragment
                            self.assertIsNone((await host.delete("/api/lan")).json()["url"])
                            with self.assertRaises(httpx.ConnectError):
                                await client.get("/api/ping")
                finally:
                    await host.delete("/api/lan")

    async def test_upgrade_keeps_existing_link_and_pause_but_never_restores_a_lease(self):
        loopback = ipaddress.IPv4Interface("127.0.0.1/8")
        original = dashboard_lan.LanShare()
        with patch.object(dashboard_lan, "lan_interface", return_value=loopback):
            try:
                await original.start(0, True, dashboard.make_app)
                state = await original.pause(True)
            finally:
                await original.stop()
            app = dashboard.make_app("local", resume_share=state)
            async with app.router.lifespan_context(app):
                async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://localhost",
                                             headers={"Authorization": "Bearer local"}) as host:
                    self.assertEqual((await host.get("/api/lan")).json(), state)
                    self.assertEqual((await host.get("/api/lan/state")).json()["owners"], {})
                    await host.delete("/api/lan")
                    self.assertIsNone((await host.get("/api/lan")).json()["url"])
        with patch.object(dashboard_lan, "lan_interface", return_value=self.address):
            with self.assertRaises(ValueError):
                await original.start(urlsplit(state["url"]).port, True, dashboard.make_app, resume=state)

    def test_detects_only_active_private_networks(self):
        sample = ("utun0: flags\n\tinet 10.0.0.2 netmask 0xff000000\n\tstatus: active\n"
                  "en0: flags\n\tinet 192.168.40.2 netmask 0xfffffe00\n\tstatus: active\n"
                  "en2: flags\n\tinet 203.0.113.1 netmask 0xffffff00\n\tstatus: active\n")
        with patch("subprocess.run") as route, patch("subprocess.check_output", return_value=sample) as interfaces:
            route.return_value.stdout = "interface: utun0"
            self.assertEqual(dashboard_lan.lan_interface(), self.address)
            interfaces.return_value = sample.replace("status: active", "status: inactive")
            with self.assertRaises(ValueError):
                dashboard_lan.lan_interface()
