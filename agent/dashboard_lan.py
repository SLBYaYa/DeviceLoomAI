"""An opt-in, revocable listener for guests on the Mac's local network."""
import asyncio
import contextlib
import ipaddress
import re
import secrets
import socket
import subprocess

import uvicorn


PRIVATE = tuple(map(ipaddress.IPv4Network, ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")))
VIEW_TOOLS = frozenset({"list_devices"})
CONTROL_TOOLS = VIEW_TOOLS | {"press_button", "rotate_display", "claim_device", "release_device", "tap_fraction", "touch_fraction", "read_ui", "set_fold_posture"}
GUEST_ROUTES = {
    "GET": {"ping", "appearance", "tools", "hosts", "screen", "live"},
    "POST": {"sessions", "call", "annotations"},
    "DELETE": {"sessions"},
}


def lan_interface():
    # Only use an active physical interface. A VPN may own the default route.
    try:
        route = subprocess.run(["/sbin/route", "-n", "get", "default"], capture_output=True, text=True, timeout=3)
        interfaces = subprocess.check_output(["/sbin/ifconfig", "-a"], text=True, timeout=3)
    except (OSError, subprocess.SubprocessError) as exc:
        raise ValueError("无法启动局域网共享。") from exc
    default = re.search(r"interface:\s+(en\d+)\b", route.stdout)
    candidates = {}
    for block in re.split(r"\n(?=\S)", interfaces):
        name = block.partition(":")[0]
        if not re.fullmatch(r"en\d+", name) or "status: active" not in block:
            continue
        for ip, mask in re.findall(r"\binet ([\d.]+) netmask (0x[\da-fA-F]+)", block):
            interface = ipaddress.IPv4Interface(f"{ip}/{ipaddress.IPv4Address(int(mask, 16))}")
            if any(interface.network.subnet_of(net) for net in PRIVATE):
                candidates.setdefault(name, interface)
    if default and default[1] in candidates:
        return candidates[default[1]]
    if len(candidates) == 1:
        return next(iter(candidates.values()))
    raise ValueError("请连接到使用私有 IPv4 地址的 Wi-Fi 或以太网。")


class GuestServer(uvicorn.Server):
    # The primary loopback server owns process signals and shutdown.
    capture_signals = contextlib.nullcontext

    def install_signal_handlers(self):  # Uvicorn before capture_signals
        pass


class LanShare:
    def __init__(self):
        self.lock = asyncio.Lock()
        self.task = None
        self.server = None
        self.url = None
        self.control = False

    def status(self):
        app = self.guest_app
        if not app:
            return {"url": None, "control": False, "paused": False}
        return {"url": self.url, "control": self.control, "paused": app.state.paused}

    @property
    def guest_app(self):
        if self.task and not self.task.done():
            return self.server.config.app

    async def pause(self, paused):
        async with self.lock:
            app = self.guest_app
            if not app:
                raise ValueError("共享已停止。")
            app.state.paused = paused
            if paused:
                # Close the gate before draining any claim or gesture already in flight.
                await asyncio.gather(*(s.interrupt() for s in list(app.state.sessions.values())))
            return self.status()

    async def start(self, port, control, make_app, *, resume=None):
        async with self.lock:
            if self.task and not self.task.done():
                if control != self.control:
                    raise ValueError("请先停止共享，再更改权限。")
                return self.status()
            interface = await asyncio.to_thread(lan_interface)
            if resume:
                # Never carry an existing guest link to a different interface.
                address, _, token = resume["url"].partition("#")
                if address != f"http://{interface.ip}:{port}/" or not re.fullmatch(r"[a-zA-Z0-9_-]{43}", token):
                    raise ValueError("无法在当前网络恢复共享。")
            else:
                token = secrets.token_urlsafe(32)
            app = make_app(token, interface=interface, control=control)
            if resume:
                app.state.paused = resume["paused"]
            config = uvicorn.Config(app, proxy_headers=False, access_log=False, log_config=None,
                                    ws="none", timeout_graceful_shutdown=3)
            server = GuestServer(config)
            sock = socket.socket()
            task = None
            try:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                sock.bind((str(interface.ip), port))
                port = sock.getsockname()[1]
                task = asyncio.create_task(server.serve(sockets=[sock]))
                while not server.started:
                    if task.done():
                        await task
                        raise RuntimeError("无法启动局域网共享。")
                    await asyncio.sleep(0.02)
            except BaseException:
                server.should_exit = True
                if task:
                    await asyncio.gather(task, return_exceptions=True)
                sock.close()
                raise
            self.task, self.server = task, server
            self.url = f"http://{interface.ip}:{port}/#{token}"
            self.control = control
            return self.status()

    async def stop(self):
        async with self.lock:
            if self.task:
                self.server.config.app.state.revoked = True
                self.server.should_exit = True
                await self.task
                self.task = self.server = self.url = None
            return self.status()
