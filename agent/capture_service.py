"""Loopback-only capture for the simulators open when a session starts."""
import argparse
import asyncio
from collections import deque
from contextvars import ContextVar
from contextlib import ExitStack, suppress
import fcntl
import json
import os
from pathlib import Path
import re
import signal
import socket
import sys
import time
from urllib.parse import urlsplit
from uuid import uuid4

from mitmproxy import certs, http, options
from mitmproxy.proxy.mode_servers import ServerInstance
from mitmproxy.tools.dump import DumpMaster

from device_backend import android_devices, simulators, tool_path
from devices import canonical_device, target_id
from network_capture import BODY_LIMIT, ROOT, body, clean_headers, clean_url, encoded, put_requests, put_state, writer

CAPTURE_DEVICE = ContextVar("capture_device", default=None)
PROXY_SETTING = "http_proxy"


async def run(*args, timeout=8):
    proc = await asyncio.create_subprocess_exec(*args, stdout=asyncio.subprocess.PIPE,
                                                stderr=asyncio.subprocess.PIPE, stdin=asyncio.subprocess.DEVNULL)
    try:
        output, errors = await asyncio.wait_for(proc.communicate(), timeout)
    finally:
        if proc.returncode is None:
            with suppress(ProcessLookupError):
                proc.kill()
            await proc.wait()
    if proc.returncode:
        raise ValueError(errors.decode(errors="replace").strip() or f"{Path(args[0]).name} exited {proc.returncode}")
    return output


def patterns(values):
    hosts = [item.strip().lower().rstrip(".") for item in values.split(",") if item.strip()]
    if len(hosts) > 40 or any(not re.fullmatch(r"(?:\*\.)?[a-z0-9][a-z0-9.-]{0,251}", host) for host in hosts):
        raise ValueError("请输入域名或 *.example.com，最多 40 个。")
    return frozenset(hosts)


def matches(host, hosts):
    host = host.lower().rstrip(".")
    return host in hosts or any(host.endswith(pattern[1:]) for pattern in hosts if pattern.startswith("*."))


def elapsed(start, end):
    return round(max(0, end - start) * 1000, 1) if start is not None and end is not None else 0


def empty_body():
    return {"bytes": None, "format": "omitted", "text": ""}


class Recorder:
    def __init__(self, ports, allowed, decrypt):
        self.ports = ports
        self.allowed = allowed
        self.decrypt = decrypt
        self.device_decrypt = {}
        self.pending = deque(maxlen=256)
        self.connections = {}

    def device(self, conn):
        return CAPTURE_DEVICE.get() or (self.ports.get(conn.sockname[1]) if conn.sockname else None)

    def decrypts(self, device, host):
        return matches(host, self.decrypt) or matches(host, self.device_decrypt.get(device, ()))

    def set_decryption(self, domains, device, proxy, retry_host=None):
        targets = [(conn, key, host) for conn, (key, events) in self.connections.items() for host, kind in events
                   if kind == "tunnel" and (not self.decrypts(key, host) or (key == device and host == retry_host))]
        if device is None:
            self.decrypt = domains
        elif domains:
            self.device_decrypt[device] = domains
        else:
            self.device_decrypt.pop(device, None)
        # A TLS tunnel cannot be changed in place. Only reconnect tracked tunnels that have just become eligible.
        for conn, key, host in targets:
            if self.decrypts(key, host) and (handler := proxy.connections.get(conn)):
                with suppress(OSError, KeyError):
                    handler.close_connection(handler.client)

    def enqueue(self, capture, details):
        host = capture["host"]
        if self.allowed and not matches(host, self.allowed):
            return
        self.pending.append((capture["id"], capture["device"], host, encoded(capture), encoded(details)))

    def connection(self, client, host, kind="tunnel", description="HTTPS 连接", diagnostic=None):
        device = self.device(client)
        if not device or not host or (self.allowed and not matches(host, self.allowed)):
            return
        host = host.lower().rstrip(".")
        _, events = self.connections.setdefault(client.id, (device["udid"], set()))
        key = (host, kind)
        if key in events or len(events) >= 64:
            return
        events.add(key)
        url = f"https://{host}/" if ":" not in host else f"https://[{host}]/"
        self.enqueue({"id": str(uuid4()), "device": device["udid"], "deviceName": device["name"],
                      "host": host, "method": "CONNECT", "path": "/", "url": url, "status": 0,
                      "statusText": description, "durationMs": 0, "startedAt": time.time(), "kind": kind,
                      "diagnostic": diagnostic},
                     {"httpVersion": "", "responseVersion": "", "query": [], "requestHeaders": [],
                      "responseHeaders": [], "requestBody": empty_body(), "responseBody": empty_body(),
                      "requestMediaType": "", "responseMediaType": "", "timings": {
                          "receiveRequestMs": 0, "awaitResponseMs": 0, "receiveResponseMs": 0}})

    def client_disconnected(self, client):
        self.connections.pop(client.id, None)

    def http_connect(self, flow: http.HTTPFlow):
        host = flow.request.host
        device = self.device(flow.client_conn)
        if device and not self.decrypts(device["udid"], host):
            self.connection(flow.client_conn, host)

    def tls_clienthello(self, data):
        client = data.context.client
        device = self.device(client)
        host = data.client_hello.sni or (data.context.server.address or ("", 0))[0]
        if not device or not host or not self.decrypts(device["udid"], host) or (self.allowed and not matches(host, self.allowed)):
            data.ignore_connection = True
            self.connection(client, host)

    def tls_failed_client(self, data):
        client = data.context.client
        device = self.device(client)
        host = client.sni or (data.context.server.address or ("", 0))[0]
        if device and host and self.decrypts(device["udid"], host):
            error = (data.conn.error or "").lower()
            rejected_certificate = "certificate" in error or "unknown ca" in error
            description = "客户端未接受调试证书" if rejected_certificate else "客户端 TLS 握手失败"
            self.connection(client, host, "tls_error", description, "client_certificate" if rejected_certificate else None)

    def tls_failed_server(self, data):
        client = data.context.client
        device = self.device(client)
        host = client.sni or (data.context.server.address or ("", 0))[0]
        if device and host and self.decrypts(device["udid"], host):
            self.connection(client, host, "tls_error", "上游 TLS 握手失败")

    def response(self, flow: http.HTTPFlow):
        self.record(flow)

    def error(self, flow: http.HTTPFlow):
        self.record(flow)

    def record(self, flow):
        req, res = flow.request, flow.response
        device = self.device(flow.client_conn)
        if not device or req.method == "CONNECT" or (self.allowed and not matches(req.pretty_host, self.allowed)):
            return
        try:
            url, query = clean_url(req.pretty_url)
            stopped = res.timestamp_end if res else time.time()
            capture = {"id": flow.id, "device": device["udid"], "deviceName": device["name"],
                       "host": req.pretty_host.lower(), "method": req.method, "path": urlsplit(url).path,
                       "url": url, "status": res.status_code if res else 0, "statusText": res.reason if res else "连接失败",
                       "durationMs": elapsed(req.timestamp_start, stopped), "startedAt": req.timestamp_start,
                       "kind": "http" if res else "error"}
            detail = {"httpVersion": req.http_version, "responseVersion": res.http_version if res else "",
                      "query": query, "requestHeaders": clean_headers(req.headers), "requestBody": body(req),
                      "requestMediaType": req.headers.get("content-type", ""),
                      "responseHeaders": clean_headers(res.headers) if res else [], "responseBody": body(res) if res else empty_body(),
                      "responseMediaType": res.headers.get("content-type", "") if res else "",
                      "timings": {"receiveRequestMs": elapsed(req.timestamp_start, req.timestamp_end),
                                  "awaitResponseMs": elapsed(req.timestamp_end, res.timestamp_start if res else stopped),
                                  "receiveResponseMs": elapsed(res.timestamp_start, res.timestamp_end) if res else 0}}
            self.enqueue(capture, detail)
        except (ValueError, RecursionError, UnicodeError):
            # A malformed URL or body must not change the proxied response.
            pass


class AndroidRoutes:
    def __init__(self, root):
        self.path = root / "android-routes.json"
        self.entries = json.loads(self.path.read_text()) if self.path.exists() else {}
        self.adb = tool_path("adb")

    def save(self):
        draft = self.path.with_suffix(".tmp")
        draft.write_text(encoded(self.entries))
        draft.replace(self.path)

    async def command(self, serial, *args):
        if not self.adb:
            raise ValueError("ADB 未安装")
        return (await run(self.adb, "-s", serial, *args)).decode().strip()

    async def add(self, serial, port):
        if serial in self.entries:
            raise ValueError("设备上一次的代理还在等待恢复")
        original = await self.command(serial, "shell", "settings", "get", "global", PROXY_SETTING)
        host = await self.command(serial, "shell", "settings", "get", "global", "global_http_proxy_host")
        if original not in ("null", "", ":0") or host not in ("null", ""):
            raise ValueError("设备已有代理设置")
        reverse = await self.command(serial, "reverse", "--list")
        if any(len(line.split()) >= 2 and line.split()[-2] == f"tcp:{port}" for line in reverse.splitlines()):
            raise ValueError("设备代理端口已被占用")
        # The same device-side port lets us journal the route before either mutation.
        self.entries[serial] = {"port": port, "original": original}
        self.save()
        try:
            await self.command(serial, "reverse", "--no-rebind", f"tcp:{port}", f"tcp:{port}")
            await self.command(serial, "shell", "settings", "put", "global", PROXY_SETTING, f"127.0.0.1:{port}")
            if await self.command(serial, "shell", "settings", "get", "global", PROXY_SETTING) != f"127.0.0.1:{port}":
                raise ValueError("设备未启用抓包代理")
        except (OSError, ValueError, TimeoutError):
            await self.restore(serial)
            raise

    async def restore(self, serial):
        entry = self.entries[serial]
        port = entry["port"]
        try:
            current = await self.command(serial, "shell", "settings", "get", "global", PROXY_SETTING)
            if current == f"127.0.0.1:{port}":
                await self.command(serial, "shell", "settings", "put", "global", PROXY_SETTING, ":0")
                if entry["original"] in ("null", ""):
                    await self.command(serial, "shell", "settings", "delete", "global", PROXY_SETTING)
            spec = f"tcp:{port}"
            reverse = await self.command(serial, "reverse", "--list")
            if any(line.split()[-2:] == [spec, spec] for line in reverse.splitlines()):
                await self.command(serial, "reverse", "--remove", spec)
        except (OSError, ValueError, TimeoutError):
            return False
        del self.entries[serial]
        self.save()
        return True

    async def restore_all(self):
        for serial in list(self.entries):
            await self.restore(serial)


async def simulator_processes(devices):
    async def springboard(device):
        try:
            tasks = await run("xcrun", "simctl", "spawn", device["udid"], "launchctl", "list", timeout=4)
            for line in tasks.decode().splitlines():
                fields = line.split()
                if len(fields) == 3 and fields[2] == "com.apple.SpringBoard" and fields[0].isdigit():
                    return int(fields[0])
        except (OSError, ValueError, TimeoutError):
            return None

    springboards = await asyncio.gather(*(springboard(device) for device in devices))
    if not any(springboards):
        return {}
    listing = await run("/bin/ps", "-ax", "-o", "pid=,ppid=,comm=")
    processes = {}
    for line in listing.decode().splitlines():
        pid, parent, command = line.split(maxsplit=2)
        processes[int(pid)] = int(parent), command
    roots = {}
    for pid, device in zip(springboards, devices):
        parent = processes.get(pid, (0, ""))[0]
        if Path(processes.get(parent, (0, ""))[1]).name == "launchd_sim":
            roots[parent] = device
    found = {}
    for pid in processes:
        parent = pid
        while parent > 1 and parent in processes:
            if parent in roots:
                found[pid] = roots[parent]
                break
            parent = processes[parent][0]
    return found


class SimulatorRedirector:
    def __init__(self, manager, devices):
        self.devices = devices
        self.pids = {}
        self.redirector = None
        self.proxy = ServerInstance.make("local", manager)

    async def stream(self, stream):
        device = self.pids.get(stream.get_extra_info("pid"))
        if not device:
            stream.close()
            return
        token = CAPTURE_DEVICE.set(device)
        try:
            await self.proxy.handle_stream(stream)
        finally:
            CAPTURE_DEVICE.reset(token)

    async def start(self):
        from mitmproxy_rs.local import start_local_redirector
        self.redirector = await asyncio.wait_for(start_local_redirector(self.stream, self.stream), timeout=8)
        await self.update()

    async def update(self):
        self.pids = await simulator_processes(self.devices)
        self.redirector.set_intercept(",".join(map(str, sorted(self.pids))))

    def close(self):
        redirector, self.redirector = self.redirector, None
        self.pids = {}
        if redirector:
            try:
                redirector.set_intercept("")
            finally:
                redirector.close()


async def extension_state():
    extensions = await run("/usr/bin/systemextensionsctl", "list", timeout=4)
    entry = next((line.lower() for line in extensions.splitlines()
                  if b"org.mitmproxy.macos-redirector.network-extension" in line), None)
    if entry is None:
        return "missing"
    return "enabled" if b"[activated enabled]" in entry else "approval"


async def prepare_ios():
    from mitmproxy_rs.local import start_local_redirector
    if await extension_state() == "enabled":
        print("iOS 分流已获授权。")
        return

    async def discard(stream):
        stream.close()

    try:
        redirector = await asyncio.wait_for(start_local_redirector(discard, discard), timeout=10)
    except (RuntimeError, OSError, TimeoutError) as exc:
        print("在「系统设置 → 通用 → 登录项与扩展 → 网络扩展」批准 Mitmproxy Redirector 后重新抓包。")
        if str(exc):
            print(str(exc))
    else:
        redirector.set_intercept("")
        redirector.close()
        print("iOS 分流组件已启动，可以重新开始抓包。")


async def monitor_ios(redirector, routes, state, db):
    requested = False
    while True:
        try:
            if redirector.redirector:
                await redirector.update()
                status = "enabled"
            else:
                status = await extension_state()
                if status == "enabled":
                    await redirector.start()
                elif status == "missing" and not requested:
                    requested = True
                    await prepare_ios()
                    status = await extension_state()
        except (OSError, ValueError, TimeoutError, RuntimeError):
            with suppress(RuntimeError, OSError):
                redirector.close()
            status = "unavailable"

        ready = {device["udid"] for device in redirector.pids.values()}
        waiting = {"enabled": "connecting", "approval": "approval",
                   "missing": "unavailable", "unavailable": "unavailable"}[status]
        changed = False
        for route in routes:
            current = "active" if route["udid"] in ready else waiting
            if route["state"] != current:
                route["state"] = current
                changed = True
        if changed:
            put_state(db, state)
        await asyncio.sleep(2 if status == "enabled" else 4)


def allocate(devices):
    with ExitStack() as stack:
        ports = {}
        for device in devices:
            listener = stack.enter_context(socket.socket())
            listener.bind(("127.0.0.1", 0))
            ports[listener.getsockname()[1]] = device
        return ports


def apply_decryption(config, updated, recorder, state, db, proxy):
    try:
        signature = config.stat().st_mtime_ns
        if signature == updated:
            return updated
        request = json.loads(config.read_text())
        if request["pid"] == os.getpid():
            try:
                domains = request["domains"]
                if not isinstance(domains, str):
                    raise ValueError("解密域名格式无效。")
                device = request.get("device")
                if device is not None:
                    device = canonical_device(device)
                    if not any(route["udid"] == device and route["state"] == "active" for route in state["devices"]):
                        raise ValueError("设备尚未接入。")
                recorder.set_decryption(patterns(domains), device, proxy)
                state.update(decryptDomains=sorted(recorder.decrypt), decryptError="",
                             deviceDecryptDomains={key: sorted(value) for key, value in recorder.device_decrypt.items()})
            except ValueError as exc:
                state["decryptError"] = str(exc)
            put_state(db, state)
        return signature
    except (OSError, ValueError, TypeError, KeyError):
        return updated


def apply_https_actions(directory, recorder, state, db, proxy):
    requests = sorted(directory.glob("*.json"))
    if not requests:
        return
    actions = state.setdefault("httpsActions", {})
    for path in requests:
        try:
            request = json.loads(path.read_text())
            if request.get("pid") != os.getpid():
                continue
            device = canonical_device(request["device"])
            [host] = patterns(request["host"])
            if host.startswith("*.") or not any(route["udid"] == device and route["platform"] == "ios"
                                                and route["state"] == "active" for route in state["devices"]):
                raise ValueError("请选择已接入的 iOS 模拟器和具体域名。")
            domains = recorder.device_decrypt.get(device, frozenset()) | {host}
            if len(domains) > 40:
                raise ValueError("每台设备最多解密 40 个域名。")
            recorder.set_decryption(domains, device, proxy, retry_host=host)
            state["deviceDecryptDomains"][device] = sorted(domains)
            actions[path.stem] = {"applied": True}
        except (OSError, ValueError, TypeError, KeyError, AttributeError) as exc:
            actions[path.stem] = {"error": str(exc)}
        finally:
            with suppress(OSError):
                path.unlink(missing_ok=True)
    while len(actions) > 32:
        actions.pop(next(iter(actions)))
    put_state(db, state)


async def serve(args, root):
    allowed, decrypt = patterns(args.include), patterns(args.decrypt)
    db = writer(root)
    previous = db.execute("SELECT data FROM capture_state WHERE id = 1").fetchone()
    scopes = json.loads(previous[0]).get("deviceDecryptDomains", {}) if args.resume and previous else {}
    if not args.resume:
        db.execute("DELETE FROM requests")
    state = {"active": False, "devices": [], "ca": str(root / "ca/mitmproxy-ca-cert.pem"), "session": str(uuid4()),
             "decryptDomains": sorted(decrypt), "deviceDecryptDomains": scopes, "decryptError": ""}
    config = root / "decrypt-settings.json"
    https_actions = root / "https-actions"
    updated = None
    put_state(db, state)
    android = AndroidRoutes(root)
    await android.restore_all()
    inventory = await asyncio.gather(simulators(run), android_devices(run), return_exceptions=True)
    chosen = {canonical_device(device) for device in args.device}
    ios = [d for d in inventory[0] if not chosen or d["udid"] in chosen] if isinstance(inventory[0], list) else []
    avds = [d for d in inventory[1] if d["kind"] == "emulator" and (not chosen or d["udid"] in chosen)] \
        if isinstance(inventory[1], list) else []
    ports = allocate(avds + (ios if args.explicit_ios else []))
    if not ios and not avds:
        db.close()
        raise ValueError("请先启动模拟器。")
    master = DumpMaster(options.Options(confdir=str(root / "ca"), mode=[f"regular@127.0.0.1:{port}" for port in ports]),
                        with_termlog=False, with_dumper=False)
    master.options.update(connection_strategy="lazy", stream_large_bodies=str(BODY_LIMIT), upstream_cert=False)
    recorder = Recorder(ports, allowed, decrypt)
    recorder.device_decrypt = {key: frozenset(values) for key, values in scopes.items()}
    master.addons.add(recorder)
    redirector = SimulatorRedirector(master.addons.get("proxyserver"), ios)
    worker = asyncio.create_task(master.run())
    ios_monitor = None
    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(sig, stop.set)
    try:
        for _ in range(100):
            if worker.done():
                await worker
                raise ValueError("代理启动失败")
            proxy = master.addons.get("proxyserver")
            if proxy.is_running and len(proxy.servers) == len(ports) and all(server.is_running for server in proxy.servers):
                break
            await asyncio.sleep(.05)
        else:
            raise ValueError("代理启动超时")
        for port, device in ports.items():
            route = dict(device, port=port, state="active")
            if device["platform"] == "android":
                try:
                    await android.add(target_id(device["udid"]), port)
                except (OSError, ValueError, TimeoutError) as exc:
                    route.update(state="blocked", message=str(exc))
            state["devices"].append(route)
        ios_routes = [dict(device, state="connecting") for device in ios] if not args.explicit_ios else []
        state["devices"].extend(ios_routes)
        state["active"] = True
        put_state(db, state)
        if ios_routes:
            ios_monitor = asyncio.create_task(monitor_ios(redirector, ios_routes, state, db))
        while not stop.is_set() and not worker.done() and os.getppid() == args.parent:
            updated = apply_decryption(config, updated, recorder, state, db, proxy)
            apply_https_actions(https_actions, recorder, state, db, proxy)
            if recorder.pending:
                put_requests(db, list(recorder.pending))
                recorder.pending.clear()
            await asyncio.sleep(.18)
    finally:
        try:
            if ios_monitor:
                ios_monitor.cancel()
                with suppress(asyncio.CancelledError):
                    await ios_monitor
            with suppress(RuntimeError, OSError):
                redirector.close()
            await android.restore_all()
            if recorder.pending:
                put_requests(db, list(recorder.pending))
            state["active"] = False
            state["unrestored"] = list(android.entries)
            put_state(db, state)
        finally:
            with suppress(OSError):
                config.unlink(missing_ok=True)
            master.shutdown()
            with suppress(Exception):
                await worker
            db.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--parent", type=int, default=os.getppid())
    parser.add_argument("--include", default="")
    parser.add_argument("--decrypt", default="")
    parser.add_argument("--explicit-ios", action="store_true")
    parser.add_argument("--prepare-ios", action="store_true")
    parser.add_argument("--prepare-ca", action="store_true")
    parser.add_argument("--device", action="append", default=[])
    parser.add_argument("--resume", action="store_true")
    args = parser.parse_args()
    if args.prepare_ios:
        asyncio.run(prepare_ios())
        return
    os.umask(0o077)
    root = args.root.resolve()
    root.mkdir(parents=True, exist_ok=True)
    with (root / ".capture.lock").open("a+b") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            if args.prepare_ca and (root / "ca/mitmproxy-ca-cert.pem").is_file():
                return
            sys.exit("另一个工作台正在抓包。")
        if args.prepare_ca:
            certs.CertStore.from_store(root / "ca", "mitmproxy", 2048)
            return
        try:
            asyncio.run(serve(args, root))
        except (OSError, ValueError, TimeoutError, RuntimeError) as exc:
            sys.exit(str(exc))


if __name__ == "__main__":
    main()
