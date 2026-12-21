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

from capture_rules import ACTION_DIRECTORY, RULE_FILE, public_rule, write_json
from capture_tls import DebugHTTPSDiscovery, valid_https_host
from device_backend import android_devices, simulators, tool_path
from devices import canonical_device, target_id
from network_capture import BODY_LIMIT, ROOT, body, clean_headers, clean_url, encoded, put_requests, put_state, websocket_payload, writer

CAPTURE_DEVICE = ContextVar("capture_device", default=None)
PROXY_SETTING = "http_proxy"
ANDROID_SHUTDOWNS = "android-shutdowns"
MANAGED_TLS_RETRY_DELAYS = (30, 120)
NETWORK_PROFILES = {"mobile": (.12, 768_000, 256_000), "slow": (.35, 256_000, 96_000), "latency": (.7, 0, 0)}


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


HTTP_FAILURES = (
    ("timeout", "连接超时", ("timeout", "timed out")),
    ("dns", "域名解析失败", ("name resolution", "getaddrinfo", "name or service not known", "nodename nor servname", "no such host")),
    ("tls", "TLS 握手失败", ("certificate", "ssl", "tls")),
    ("client_closed", "客户端中断", ("closed by client", "client disconnected", "client closed", "killed by client", "cancel")),
    ("refused", "上游拒绝连接", ("connection refused",)),
    ("closed", "连接中断", ("closed", "reset", "broken pipe", "eof", "killed")),
    ("protocol", "HTTP 协议错误", ("protocol", "invalid http", "malformed")),
)


def http_failure(message):
    message = message.lower()
    for code, label, matches in HTTP_FAILURES:
        if any(part in message for part in matches):
            return code, label
    return "network", "网络失败"


def android_tls_devices(values):
    if not isinstance(values, dict):
        return {}
    return {key: name for key, name in list(values.items())[:64]
            if re.fullmatch(r"android:emulator-[0-9]{1,8}", key) and isinstance(name, str) and 1 <= len(name) <= 120}


def managed_android(device):
    return (device and device["kind"] == "emulator" and
            re.fullmatch(r"DeviceLoomAI_Android_16_[0-9a-f]{8}", device.get("avdName") or ""))


class Recorder:
    def __init__(self, ports, allowed, decrypt, automatic_https):
        self.ports = ports
        self.allowed = allowed
        self.decrypt = decrypt
        self.device_decrypt = {}
        self.untrusted_ios = set()
        self.automatic_https = automatic_https
        self.automatic_connections = {}
        self.certificate_passthrough = set()
        self.android_certificate_requests = set()
        self.android_tls_retries = {}
        self.network_profiles = {}
        self.debug_rules = []
        self.breakpoints = {}
        self.pending = deque(maxlen=256)
        self.pending_messages = deque(maxlen=256)
        self.connections = {}
        self.probe_path = "/.deviceloom-capture-check/" + uuid4().hex

    def device(self, conn):
        return CAPTURE_DEVICE.get() or (self.ports.get(conn.sockname[1]) if conn.sockname else None)

    def decrypts(self, device, host):
        return (device not in self.untrusted_ios and (device, host.lower().rstrip(".")) not in self.certificate_passthrough
                and (matches(host, self.decrypt) or matches(host, self.device_decrypt.get(device, ()))))

    def discovers_https(self, device, host):
        key = device["udid"]
        host = host.lower().rstrip(".")
        avd = device.get("avdName")
        enabled = device["kind"] in {"simulator", "emulator"} and not (
            avd and self.automatic_https.android_disabled.get(key) == avd)
        if not enabled or key in self.untrusted_ios or (key, host) in self.certificate_passthrough:
            return False
        retry = self.android_tls_retries.get((key, host))
        if self.automatic_https.enabled and managed_android(device) and retry and retry[1] <= time.monotonic():
            self.android_tls_retries[(key, host)] = (retry[0], float("inf"))
            self.automatic_https.retry(key, host)
        return self.automatic_https.eligible(key, host)

    def prepare_android_https(self, device):
        key = device["udid"]
        avd = device.get("avdName")
        if not managed_android(device) or not self.automatic_https.enabled or self.automatic_https.android_disabled.get(key) == avd:
            return
        # An emulator serial can have fallback decisions from another AVD or an older capture.
        self.automatic_https.retry_device(key)
        self.android_tls_retries = {attempt: retry for attempt, retry in self.android_tls_retries.items() if attempt[0] != key}
        self.android_certificate_requests.add((key, avd))

    def tunnel_diagnostic(self, device, host):
        key = device["udid"]
        scoped = self.device_decrypt.get(key, ())
        discovery = self.automatic_https
        if (key, host) in self.certificate_passthrough:
            return "https_certificate_passthrough"
        if not (matches(host, self.decrypt) or matches(host, scoped)):
            if not discovery.enabled:
                return "https_auto_disabled"
            if host in discovery.passthrough.get(key, ()):
                return "auto_tls_passthrough"
            avd = device.get("avdName")
            if avd and discovery.android_disabled.get(key) == avd:
                return "https_auto_disabled"
        if key in self.untrusted_ios:
            return "https_ios_certificate"
        return None

    def set_decryption(self, domains, device, proxy, retry_host=None):
        targets = [(conn, key, host) for conn, (key, events) in self.connections.items() for host, kind in events
                   if kind == "tunnel" and (not self.decrypts(key, host) or (key == device and host == retry_host))]
        if device is None:
            self.decrypt = domains
        elif domains:
            self.device_decrypt[device] = domains
        else:
            self.device_decrypt.pop(device, None)
        self.certificate_passthrough = {(key, host) for key, host in self.certificate_passthrough
                                        if (device is not None and key != device) or (retry_host and host != retry_host)}
        # A TLS tunnel cannot be changed in place. Only reconnect tracked tunnels that have just become eligible.
        for conn, key, host in targets:
            if (self.decrypts(key, host) or (key == device and host == retry_host)) and (handler := proxy.connections.get(conn)):
                with suppress(OSError, KeyError):
                    handler.close_connection(handler.client)

    def retry_decryption(self, device, host, proxy):
        scoped = self.device_decrypt.get(device, frozenset())
        discovery = self.automatic_https
        if not (matches(host, self.decrypt) or matches(host, scoped)
                or (discovery.enabled and valid_https_host(host))):
            raise ValueError("请开启 HTTPS 自动解密后重试。")
        self.untrusted_ios.discard(device)
        discovery.retry(device, host)
        self.set_decryption(scoped, device, proxy, retry_host=host)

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
        if kind == "tunnel" and diagnostic is None:
            diagnostic = self.tunnel_diagnostic(device, host)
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
        self.automatic_connections.pop(client.id, None)

    def http_connect(self, flow: http.HTTPFlow):
        host = flow.request.host
        device = self.device(flow.client_conn)
        if device and not self.decrypts(device["udid"], host) and not self.discovers_https(device, host):
            self.connection(flow.client_conn, host)

    def tls_clienthello(self, data):
        client = data.context.client
        device = self.device(client)
        destination, port = data.context.server.address or ("", 0)
        destination = destination.lower().rstrip(".")
        sni = data.client_hello.sni
        host = sni.lower().rstrip(".") if sni else destination
        protocols = data.client_hello.alpn_protocols
        https = any(protocol in {b"h2", b"http/1.1", b"http/1.0"} for protocol in protocols) or (not protocols and port == 443)
        if device and host and (not self.allowed or matches(host, self.allowed)):
            if self.decrypts(device["udid"], host):
                return
            if https and (host == destination or CAPTURE_DEVICE.get()) and self.discovers_https(device, host):
                self.automatic_connections[client.id] = (device["udid"], host)
                return
        data.ignore_connection = True
        self.connection(client, host, diagnostic=None if https else "tls_non_http")

    def automatic_tls_failed(self, client, rejected_certificate=False):
        attempt = self.automatic_connections.pop(client.id, None)
        if not attempt:
            return False
        device, host = attempt
        self.automatic_https.update(device, host, passthrough=True)
        if managed_android(self.device(client)):
            times, due = self.android_tls_retries.get(attempt, (0, float("inf")))
            if times < len(MANAGED_TLS_RETRY_DELAYS) and due == float("inf"):
                if attempt not in self.android_tls_retries and len(self.android_tls_retries) >= 256:
                    del self.android_tls_retries[next(iter(self.android_tls_retries))]
                self.android_tls_retries[attempt] = (times + 1, time.monotonic() + MANAGED_TLS_RETRY_DELAYS[times])
        if rejected_certificate:
            self.connection(client, host, "tls_error", "客户端未接受调试证书，后续连接将透传", "client_certificate")
        else:
            self.connection(client, host, "tls_error", "自动解密握手失败，后续连接将透传", "auto_tls_passthrough")
        return True

    def tls_failed_client(self, data):
        client = data.context.client
        device = self.device(client)
        error = (data.conn.error or "").lower()
        rejected_certificate = "certificate" in error or "unknown ca" in error
        automatic_failed = self.automatic_tls_failed(client, rejected_certificate)
        host = client.sni or (data.context.server.address or ("", 0))[0]
        explicit_failed = device and host and self.decrypts(device["udid"], host)
        if rejected_certificate and (automatic_failed or explicit_failed) and device and device["kind"] == "emulator" and device.get("avdName"):
            self.android_certificate_requests.add((device["udid"], device["avdName"]))
        if automatic_failed:
            return
        if explicit_failed:
            description = "客户端未接受调试证书" if rejected_certificate else "客户端 TLS 握手失败"
            self.connection(client, host, "tls_error", description, "client_certificate" if rejected_certificate else None)
            if rejected_certificate:
                self.certificate_passthrough.add((device["udid"], host.lower().rstrip(".")))

    def tls_failed_server(self, data):
        client = data.context.client
        if self.automatic_tls_failed(client):
            return
        device = self.device(client)
        host = client.sni or (data.context.server.address or ("", 0))[0]
        if device and host and self.decrypts(device["udid"], host):
            self.connection(client, host, "tls_error", "上游 TLS 握手失败")

    def condition(self, flow):
        device = self.device(flow.client_conn)
        if device and flow.request.method != "CONNECT" and (not self.allowed or matches(flow.request.pretty_host, self.allowed)):
            return NETWORK_PROFILES.get(self.network_profiles.get(device["udid"], self.network_profiles.get("*")))
        return None

    def rules_for(self, flow):
        device = self.device(flow.client_conn)
        if not device or not self.debug_rules:
            return ()
        req = flow.request
        key = (device["udid"], req.pretty_host.lower().rstrip("."), req.method, urlsplit(req.path).path)
        return [rule for rule in self.debug_rules if
                (rule["device"], rule["host"], rule["method"], rule["path"]) == key]

    @staticmethod
    def apply_fixture(flow, spec):
        flow.metadata["captureRule"] = "mock"
        payload = b"" if flow.request.method == "HEAD" else spec["body"].encode()
        flow.response = http.Response.make(spec["status"], payload, {"Content-Type": spec["media"]})

    async def pause(self, flow, stage):
        if len(self.breakpoints) >= 8:
            return
        token = str(uuid4())
        decision = asyncio.get_running_loop().create_future()
        device = self.device(flow.client_conn)
        message = flow.request if stage == "request" else flow.response
        preview = body(message) if message.raw_content is not None and len(message.raw_content) <= 8192 else {}
        self.breakpoints[token] = (decision, {"id": token, "stage": stage, "method": flow.request.method,
                                              "url": clean_url(flow.request.pretty_url)[0], "device": device["name"],
                                              "preview": preview.get("text", ""), "media": message.headers.get("content-type", "")[:120]})
        try:
            result = await asyncio.wait_for(decision, 30)
            if result["decision"] == "mock":
                self.apply_fixture(flow, result["response"])
            elif result["decision"] == "reject":
                self.apply_fixture(flow, {"status": 503, "body": "Paused request rejected", "media": "text/plain"})
            elif result["decision"] == "editRequest" and stage == "request":
                flow.request.headers["content-type"] = result["media"]
                flow.request.content = result["body"].encode()
        except TimeoutError:
            pass
        finally:
            self.breakpoints.pop(token, None)

    async def requestheaders(self, flow: http.HTTPFlow):
        request = flow.request
        if request.method == "GET" and request.path == self.probe_path and request.host == "127.0.0.1" \
                and request.port == 1 and self.device(flow.client_conn):
            flow.metadata["captureProbe"] = True
            flow.response = http.Response.make(204)
            return
        rules = self.rules_for(flow)
        for rule in rules:
            if rule["kind"] == "delay":
                delay = rule["delayMs"] / 1000
                flow.metadata["captureNetworkDelay"] = delay
                await asyncio.sleep(delay)
            elif rule["kind"] == "mock" and flow.response is None:
                self.apply_fixture(flow, rule["response"])

    async def request(self, flow: http.HTTPFlow):
        if flow.metadata.get("captureProbe"):
            return
        if flow.response is None and flow.request.raw_content is not None and any(
            rule["kind"] == "requestPause" for rule in self.rules_for(flow)
        ):
            await self.pause(flow, "request")
        condition = self.condition(flow)
        if condition:
            latency, _, upload = condition
            data = flow.request.raw_content
            delay = latency + (8 * len(data) / upload if upload and data else 0)
            flow.metadata["captureNetworkDelay"] = flow.metadata.get("captureNetworkDelay", 0) + delay
            await asyncio.sleep(delay)

    async def response(self, flow: http.HTTPFlow):
        if flow.metadata.get("captureSSE") or flow.metadata.get("captureProbe"):
            return
        if flow.response.raw_content is not None and flow.websocket is None and any(
            rule["kind"] == "responsePause" for rule in self.rules_for(flow)
        ):
            await self.pause(flow, "response")
        condition = self.condition(flow)
        if condition and condition[1] and flow.response.raw_content:
            delay = 8 * len(flow.response.raw_content) / condition[1]
            flow.metadata["captureNetworkDelay"] = flow.metadata.get("captureNetworkDelay", 0) + delay
            flow.metadata["captureResponseDelay"] = True
            await asyncio.sleep(delay)
        self.record(flow)

    def responseheaders(self, flow: http.HTTPFlow):
        response = flow.response
        req = flow.request
        if not self.device(flow.client_conn) or (self.allowed and not matches(req.pretty_host, self.allowed)):
            return
        if response.headers.get("content-type", "").split(";", 1)[0].strip().lower() != "text/event-stream" \
                or response.headers.get("content-encoding", "identity").lower() != "identity":
            return
        pending = bytearray()
        overflow = False
        event_data = bytearray()
        event_omitted = False
        has_data = False
        flow.metadata["captureSSE"] = True
        self.record(flow)

        def stream(data):
            nonlocal overflow, event_omitted, has_data
            # Chunks may split a UTF-8 sequence or the CRLF ending an event line.
            start = 0
            while start < len(data):
                end = data.find(b"\n", start)
                part = data[start:] if end < 0 else data[start:end]
                if not overflow and len(pending) + len(part) <= BODY_LIMIT:
                    pending.extend(part)
                else:
                    overflow = True
                if end < 0:
                    break
                line = bytes(pending).removesuffix(b"\r")
                if not overflow and not line:
                    if has_data and not event_omitted:
                        message = bytes(event_data)
                        self.pending_messages.append((flow.id, encoded({"timestamp": time.time(), "fromClient": False,
                            "type": "event", "bytes": len(message), **websocket_payload(message, True)})))
                    event_data.clear()
                    event_omitted = has_data = False
                elif not overflow and line.startswith(b"data:") and not event_omitted:
                    value = line[5:].removeprefix(b" ")
                    if len(event_data) + has_data + len(value) <= BODY_LIMIT:
                        if has_data:
                            event_data.extend(b"\n")
                        event_data.extend(value)
                        has_data = True
                    else:
                        event_omitted = True
                elif overflow:
                    event_omitted = True
                pending.clear()
                overflow = False
                start = end + 1
            return data

        response.stream = stream

    def error(self, flow: http.HTTPFlow):
        self.record(flow)

    def websocket_end(self, flow: http.HTTPFlow):
        self.pending_messages.append((flow.id, encoded({"timestamp": flow.websocket.timestamp_end or time.time(),
            "fromClient": bool(flow.websocket.closed_by_client), "type": "close", "bytes": 0, "format": "text",
            "text": f"关闭码 {flow.websocket.close_code or '—'}"})))

    async def websocket_message(self, flow: http.HTTPFlow):
        device = self.device(flow.client_conn)
        if not device or (self.allowed and not matches(flow.request.pretty_host, self.allowed)):
            return
        message = flow.websocket.messages[-1]
        data = message.content
        self.pending_messages.append((flow.id, encoded({"timestamp": message.timestamp, "fromClient": message.from_client,
                                                        "type": "text" if message.is_text else "binary", "bytes": len(data),
                                                        **websocket_payload(data, message.is_text)})))
        # Captured messages live in the bounded store. The proxy only needs the current message for forwarding.
        del flow.websocket.messages[:-1]
        condition = self.condition(flow)
        if condition:
            latency, download, upload = condition
            rate = upload if message.from_client else download
            await asyncio.sleep(latency / 2 + (8 * min(len(data), BODY_LIMIT) / rate if rate else 0))

    def record(self, flow):
        if flow.metadata.get("captureProbe"):
            return
        req, res = flow.request, flow.response
        device = self.device(flow.client_conn)
        if not device or req.method == "CONNECT" or (self.allowed and not matches(req.pretty_host, self.allowed)):
            return
        attempt = self.automatic_connections.get(flow.client_conn.id)
        if attempt and (attempt != (device["udid"], req.pretty_host.lower().rstrip(".")) or req.scheme != "https"):
            return
        try:
            url, query = clean_url(req.pretty_url)
            stopped = (res.timestamp_end if res and not flow.metadata.get("captureResponseDelay") else None) or time.time()
            error = getattr(flow, "error", None)
            failed = bool(error) or res is None
            diagnostic, status_text = http_failure(error.msg if error else "") if failed else (None, res.reason)
            capture = {"id": flow.id, "device": device["udid"], "deviceName": device["name"],
                       "host": req.pretty_host.lower(), "method": req.method, "path": urlsplit(url).path,
                       "url": url, "status": res.status_code if res else 0, "statusText": status_text, "diagnostic": diagnostic,
                       "durationMs": elapsed(req.timestamp_start, stopped), "startedAt": req.timestamp_start,
                       "kind": "error" if failed else "http", "websocket": flow.websocket is not None,
                       "eventStream": bool(flow.metadata.get("captureSSE")), "mocked": flow.metadata.get("captureRule") == "mock"}
            detail = {"httpVersion": req.http_version, "responseVersion": res.http_version if res else "",
                      "query": query, "requestHeaders": clean_headers(req.headers), "requestBody": body(req),
                      "requestMediaType": req.headers.get("content-type", ""),
                      "responseHeaders": clean_headers(res.headers) if res else [], "responseBody": body(res) if res else empty_body(),
                      "responseMediaType": res.headers.get("content-type", "") if res else "",
                      "simulatedDelayMs": round(flow.metadata.get("captureNetworkDelay", 0) * 1000, 1),
                      "timings": {"receiveRequestMs": elapsed(req.timestamp_start, req.timestamp_end),
                                  "awaitResponseMs": elapsed(req.timestamp_end, res.timestamp_start if res else stopped),
                                  "receiveResponseMs": elapsed(res.timestamp_start, res.timestamp_end) if res else 0}}
            self.enqueue(capture, detail)
            if attempt and not failed and self.discovers_https(device, attempt[1]):
                self.automatic_https.update(*attempt)
        except (ValueError, RecursionError, UnicodeError):
            # A malformed URL or body must not change the proxied response.
            pass


class AndroidRoutes:
    def __init__(self, root):
        self.path = root / "android-routes.json"
        self.entries = json.loads(self.path.read_text()) if self.path.exists() else {}
        self.adb = tool_path("adb")
        self.lock = asyncio.Lock()

    def save(self):
        draft = self.path.with_suffix(".tmp")
        draft.write_text(encoded(self.entries))
        draft.replace(self.path)

    async def command(self, serial, *args):
        if not self.adb:
            raise ValueError("ADB 未安装")
        return (await run(self.adb, "-s", serial, *args)).decode().strip()

    async def identify(self, device):
        try:
            reply = await self.command(target_id(device["udid"]), "emu", "avd", "name")
            name = reply.splitlines()[0]
            if name != "OK" and not name.startswith("KO:"):
                device.update(name=name, avdName=name)
        except (OSError, ValueError, TimeoutError, IndexError):
            pass

    async def verify(self, serial, port):
        current = await self.command(serial, "shell", "settings", "get", "global", PROXY_SETTING)
        if current != f"127.0.0.1:{port}":
            raise ValueError("Android 系统代理已被更改")
        spec = f"tcp:{port}"
        reverse = await self.command(serial, "reverse", "--list")
        if not any(line.split()[-2:] == [spec, spec] for line in reverse.splitlines()):
            await self.command(serial, "reverse", "--no-rebind", spec, spec)
            return True
        return False

    async def connect(self, route, probe_path):
        serial, port = target_id(route["udid"]), route["port"]
        if serial in self.entries:
            reconnected = await self.verify(serial, port)
        else:
            await self.add(serial, port)
            reconnected = True
        if reconnected or route.get("check") != "passed":
            route["check"] = "passed" if await self.probe(serial, port, probe_path) else "failed"

    async def probe(self, serial, port, path):
        request = f"GET http://127.0.0.1:1{path} HTTP/1.1\r\nHost: 127.0.0.1:1\r\nConnection: close\r\n\r\n".encode()
        process = None
        try:
            async with asyncio.timeout(4):
                process = await asyncio.create_subprocess_exec(
                    self.adb, "-s", serial, "shell", "-T", "nc", "-w", "2", "-W", "2", "127.0.0.1", str(port),
                    stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
                )
                # Keep stdin open until the reply; the reverse tunnel can drop a request on EOF.
                process.stdin.write(request)
                await process.stdin.drain()
                reply = await process.stdout.readline()
                return reply.startswith(b"HTTP/1.1 204 ")
        except (OSError, TimeoutError):
            return False
        finally:
            if process:
                if process.returncode is None:
                    with suppress(ProcessLookupError):
                        process.kill()
                await process.wait()

    async def orphaned_managed_proxy(self, serial, original, host, reverse):
        match = re.fullmatch(r"127\.0\.0\.1:([1-9][0-9]{0,4})", original)
        if not match or host != "127.0.0.1" or int(match[1]) > 65535:
            return False
        port = match[1]
        if any(line.split()[-2:-1] == [f"tcp:{port}"] for line in reverse.splitlines()):
            return False
        device = {"udid": f"android:{serial}", "kind": "emulator"}
        await self.identify(device)
        if not managed_android(device):
            return False
        configured_port = await self.command(serial, "shell", "settings", "get", "global", "global_http_proxy_port")
        exclusions = await self.command(serial, "shell", "settings", "get", "global", "global_http_proxy_exclusion_list")
        if configured_port != port or exclusions not in ("null", ""):
            return False
        # Test the guest loopback because a custom proxy could listen inside the emulator.
        try:
            await self.command(serial, "shell", f"nc -w 1 127.0.0.1 {port} </dev/null >/dev/null")
        except ValueError as exc:
            return str(exc) == "nc: connect: Connection refused"
        return False

    async def add(self, serial, port):
        if serial in self.entries:
            raise ValueError("设备上一次的代理还在等待恢复")
        original = await self.command(serial, "shell", "settings", "get", "global", PROXY_SETTING)
        host = await self.command(serial, "shell", "settings", "get", "global", "global_http_proxy_host")
        pac = await self.command(serial, "shell", "settings", "get", "global", "global_proxy_pac_url")
        if pac not in ("null", ""):
            raise ValueError("设备已有代理设置")
        reverse = await self.command(serial, "reverse", "--list")
        if original not in ("null", "", ":0") or host not in ("null", ""):
            if not await self.orphaned_managed_proxy(serial, original, host, reverse):
                raise ValueError("设备已有代理设置")
            # Stopping capture should clear the dead proxy instead of bringing it back.
            original = ":0"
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

    async def shutdown(self, serial):
        if not isinstance(serial, str) or not re.fullmatch(r"emulator-[0-9]+", serial):
            raise ValueError("关机操作仅适用于 Android 模拟器。")
        if not self.adb:
            raise ValueError("ADB 未安装")
        devices = (await run(self.adb, "devices")).decode().splitlines()[1:]
        if not any(line.split()[:1] == [serial] for line in devices):
            return
        if serial in self.entries and not await self.restore(serial):
            raise ValueError("未能恢复该模拟器的抓包代理，请停止抓包后重试。")
        reply = await self.command(serial, "emu", "kill")
        if any(line.startswith("KO:") for line in reply.splitlines()):
            raise ValueError(reply)


async def process_android_shutdowns(root, android, state, db, ports):
    for path in (root / ANDROID_SHUTDOWNS).glob("*.request"):
        try:
            payload = json.loads(path.read_text())
            if payload["expiresAt"] < time.time():
                raise TimeoutError("关闭请求已过期，请重试。")
            serial = payload["serial"]
            async with android.lock:
                await android.shutdown(serial)
                for route in state["devices"]:
                    if route["udid"] == "android:" + serial:
                        route["state"] = "stopped"
                        route.pop("check", None)
                        ports.pop(route.get("port"), None)
            put_state(db, state)
            result = {"ok": True}
        except (OSError, ValueError, TypeError, KeyError, TimeoutError) as exc:
            result = {"error": str(exc)}
        with suppress(OSError):
            write_json(path.with_suffix(".result"), result)
            path.unlink(missing_ok=True)


async def shutdown_android(root, serial):
    # Separate processes share the route journal. Only the lock holder may restore the route.
    request = root / ANDROID_SHUTDOWNS / (str(uuid4()) + ".request")
    reply = request.with_suffix(".result")
    deadline = time.monotonic() + 36
    submitted = False
    try:
        with (root / ".capture.lock").open("a+b") as lock:
            while time.monotonic() < deadline:
                if reply.is_file():
                    result = json.loads(reply.read_text())
                    if not result.get("ok"):
                        raise ValueError(result.get("error", "关闭 Android 模拟器失败。"))
                    return
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    if not submitted:
                        write_json(request, {"serial": serial, "expiresAt": time.time() + deadline - time.monotonic()})
                        submitted = True
                else:
                    if reply.exists():
                        continue
                    request.unlink(missing_ok=True)
                    await AndroidRoutes(root).shutdown(serial)
                    return
                await asyncio.sleep(.12)
            raise TimeoutError("关闭 Android 模拟器超时，请刷新设备列表。")
    finally:
        for path in (request, reply):
            path.unlink(missing_ok=True)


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


async def monitor_ios(root, redirector, recorder, chosen, state, db):
    requested = False
    available = {device["udid"] for device in redirector.devices}
    while True:
        changed = False
        try:
            devices = [device for device in await simulators(run) if not chosen or device["udid"] in chosen]
        except (OSError, ValueError, TimeoutError):
            devices = redirector.devices
        current = {device["udid"] for device in devices}
        if current != available:
            routes = {route["udid"]: route for route in state["devices"] if route["platform"] == "ios"}
            for device in devices:
                key = device["udid"]
                if key not in routes:
                    state["devices"].append(dict(device, state="connecting"))
                if key not in available:
                    recorder.untrusted_ios.add(key)
            await prepare_simulator_certificates(root, devices, recorder, state, recorder.decrypt)
            redirector.devices = devices
            available = current
            changed = True
        try:
            if not available:
                redirector.close()
                status = "enabled"
            elif redirector.redirector:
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
        for route in state["devices"]:
            if route["platform"] != "ios":
                continue
            route_state = ("active" if route["udid"] in ready else waiting) if route["udid"] in available else "stopped"
            if route["state"] != route_state:
                route["state"] = route_state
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


def proxy_modes(ports):
    return [f"regular@127.0.0.1:{port}" for port in ports]


async def monitor_android(master, proxy, android, recorder, ports, chosen, state, db):
    while True:
        await asyncio.sleep(5)
        try:
            inventory = await android_devices(run)
        except (OSError, ValueError, TimeoutError):
            continue
        devices = {d["udid"]: d for d in inventory if d["kind"] == "emulator" and (not chosen or d["udid"] in chosen)}
        async with android.lock:
            routes = {route["udid"]: route for route in state["devices"] if route["platform"] == "android"}
            previous = encoded(list(routes.values()))
            new_devices = []
            for key, route in routes.items():
                if key not in devices:
                    route["state"] = "stopped"
                    route.pop("message", None)
                    route.pop("check", None)
                    ports.pop(route.get("port"), None)
            for key, device in devices.items():
                port = routes.get(key, {}).get("port")
                if ports.get(port, {}).get("udid") != key:
                    serial = target_id(key)
                    if serial in android.entries and not await android.restore(serial):
                        route = routes.get(key)
                        if route:
                            route.update(state="blocked", message="上次抓包的代理还在等待恢复")
                        continue
                    await android.identify(device)
                    new_devices.append(device)
            for port, device in allocate(new_devices).items():
                key = device["udid"]
                routes.setdefault(key, {}).update(device, port=port, state="connecting")
                ports[port] = device
            modes = proxy_modes(ports)
            if modes != master.options.mode:
                master.options.update(mode=modes)
                await proxy.setup_servers()
            for key in devices:
                route = routes.get(key)
                if not route or ports.get(route.get("port"), {}).get("udid") != key:
                    continue
                port = route["port"]
                try:
                    if not proxy.servers[f"regular@127.0.0.1:{port}"].is_running:
                        ports.pop(port, None)
                        raise ValueError("本机抓包代理未启动")
                    await android.connect(route, recorder.probe_path)
                    if route.get("state") != "active":
                        recorder.prepare_android_https(route)
                    route["state"] = "active"
                    route.pop("message", None)
                except (OSError, ValueError, TimeoutError) as exc:
                    route.pop("check", None)
                    route.update(state="blocked", message=str(exc))
            known = {device["udid"] for device in state["devices"]}
            state["devices"].extend(route for key, route in routes.items() if key not in known)
            if previous != encoded(list(routes.values())):
                put_state(db, state)


async def stage_android_certificates(root, android, requests, state, db):
    certificate = str(root / "ca/mitmproxy-ca-cert.pem")
    attempted = set()
    while True:
        for device, avd in requests - attempted:
            if not any(route["udid"] == device and route.get("avdName") == avd and route["state"] == "active"
                       for route in state["devices"]):
                continue
            attempted.add((device, avd))
            serial = target_id(device)
            try:
                name = (await android.command(serial, "emu", "avd", "name")).splitlines()
                if not name or name[0] != avd:
                    continue
                await android.command(serial, "push", certificate, "/sdcard/Download/DeviceLoomAI-Capture.crt")
                status = "ready"
            except (OSError, ValueError, TimeoutError):
                status = "failed"
            state["androidCertificate"][device] = {"avd": avd, "status": status}
            put_state(db, state)
        await asyncio.sleep(.5)


def saved_scopes(path, previous):
    try:
        if path.is_file():
            raw = json.loads(path.read_text())
        else:
            raw = json.loads(previous[0]).get("deviceDecryptDomains", {}) if previous else {}
    except (OSError, ValueError, TypeError, AttributeError):
        return {}
    scopes = {}
    if isinstance(raw, dict):
        for device, domains in raw.items():
            if isinstance(domains, list):
                with suppress(ValueError, TypeError):
                    scopes[canonical_device(device)] = patterns(",".join(domains))
    return scopes


def serialize_scopes(scopes):
    return {key: sorted(hosts) for key, hosts in scopes.items() if hosts}


def save_scopes(path, scopes):
    draft = path.with_suffix('.tmp')
    draft.write_text(encoded(serialize_scopes(scopes)))
    draft.replace(path)


async def prepare_simulator_certificates(root, devices, recorder, state, domains):
    targets = [device["udid"] for device in devices if device["platform"] == "ios"
               and device["udid"] in recorder.untrusted_ios
               and (recorder.automatic_https.enabled or domains or recorder.device_decrypt.get(device["udid"]))]
    if not targets:
        return
    certificate = root / "ca/mitmproxy-ca-cert.pem"

    async def trust(device):
        try:
            await run("xcrun", "simctl", "keychain", device, "add-root-cert", str(certificate), timeout=12)
        except (OSError, TimeoutError, ValueError):
            state["iosCertificate"][device] = "failed"
        else:
            recorder.untrusted_ios.discard(device)
            state["iosCertificate"][device] = "ready"

    await asyncio.gather(*(trust(device) for device in targets))


async def apply_decryption(config, updated, recorder, state, db, proxy, scopes_path):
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
                domains = patterns(domains)
                if device is None:
                    await prepare_simulator_certificates(config.parent, state["devices"], recorder, state, domains)
                else:
                    save_scopes(scopes_path, {**recorder.device_decrypt, device: domains})
                recorder.set_decryption(domains, device, proxy)
                state.update(decryptDomains=sorted(recorder.decrypt), decryptError="",
                             deviceDecryptDomains=serialize_scopes(recorder.device_decrypt))
            except (OSError, ValueError) as exc:
                state["decryptError"] = str(exc)
            put_state(db, state)
        return signature
    except (OSError, ValueError, TypeError, KeyError):
        return updated


async def apply_automatic_https(config, updated, recorder, state):
    try:
        signature = config.stat().st_mtime_ns
        if signature == updated:
            return updated
        request = json.loads(config.read_text())
        if request.get("pid") == os.getpid() and isinstance(request.get("enabled"), bool):
            discovery = recorder.automatic_https
            turned_on = request["enabled"] and not discovery.enabled
            discovery.enabled = request["enabled"]
            if "androidDisabled" in request:
                discovery.android_disabled = android_tls_devices(request["androidDisabled"])
            retried = android_tls_devices(request.get("retryAndroid"))
            for route in state["devices"]:
                key, avd = route["udid"], route.get("avdName")
                if not avd or retried.get(key) != avd or route["state"] != "active":
                    continue
                recorder.certificate_passthrough = {(target, host) for target, host in recorder.certificate_passthrough if target != key}
                discovery.retry_device(key)
                recorder.prepare_android_https(route)
            if turned_on:
                devices = [route for route in state["devices"] if route["state"] != "stopped"]
                for route in devices:
                    if route["state"] == "active":
                        recorder.prepare_android_https(route)
                await prepare_simulator_certificates(config.parent, devices, recorder, state, recorder.decrypt)
        return signature
    except (OSError, ValueError, TypeError, AttributeError):
        return updated


def publish_automatic_https(discovery, state):
    status = discovery.status()
    if not discovery.dirty and all(value == state["automaticHTTPS"].get(key) for key, value in status.items()):
        return False
    snapshot = {**status, **discovery.snapshot()}
    if discovery.dirty:
        try:
            discovery.flush()
        except OSError:
            snapshot["error"] = "暂时无法保存自动解密记录。"
    if snapshot == state["automaticHTTPS"]:
        return False
    state["automaticHTTPS"] = snapshot
    return True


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
            host = request["host"].lower().rstrip(".")
            if not valid_https_host(host) or not any(route["udid"] == device and route["platform"] == "ios"
                                                and route["state"] == "active" for route in state["devices"]):
                raise ValueError("请选择已接入的 iOS 模拟器和具体域名。")
            recorder.retry_decryption(device, host, proxy)
            state["iosCertificate"][device] = "ready"
            actions[path.stem] = {"applied": True}
        except (OSError, ValueError, TypeError, KeyError, AttributeError) as exc:
            actions[path.stem] = {"error": str(exc)}
        finally:
            with suppress(OSError):
                path.unlink(missing_ok=True)
    while len(actions) > 32:
        actions.pop(next(iter(actions)))
    put_state(db, state)


def apply_network_profiles(config, updated, recorder, state, db):
    try:
        signature = config.stat().st_mtime_ns
        if signature == updated:
            return updated
        request = json.loads(config.read_text())
        if request.get("pid") == os.getpid():
            devices = {device["udid"] for device in state["devices"]}
            recorder.network_profiles = {key: value for key, value in request["profiles"].items()
                                         if (key == "*" or key in devices) and (value == "normal" or value in NETWORK_PROFILES)}
            state["networkProfiles"] = recorder.network_profiles
            put_state(db, state)
        return signature
    except (OSError, ValueError, AttributeError, TypeError, KeyError):
        return updated


def sync_debug_rules(root, previous, recorder, state, db):
    config = root / RULE_FILE
    changed = False
    try:
        revision = config.stat().st_mtime_ns
        if revision != previous:
            value = json.loads(config.read_text())
            if value.get("pid") == os.getpid():
                active_devices = {device["udid"] for device in state["devices"] if device["state"] == "active"}
                recorder.debug_rules = [rule for rule in value["rules"] if rule["device"] in active_devices]
                state["debugRules"] = [public_rule(rule) for rule in recorder.debug_rules]
                changed = True
            previous = revision
    except (OSError, TypeError, ValueError, KeyError):
        pass
    for path in (root / ACTION_DIRECTORY).glob("*.json"):
        try:
            result = json.loads(path.read_text())
            target = recorder.breakpoints.get(result["id"])
            if result.get("pid") == os.getpid() and target and not target[0].done():
                target[0].set_result(result)
        except (OSError, ValueError, KeyError, TypeError):
            pass
        finally:
            with suppress(OSError):
                path.unlink(missing_ok=True)
    paused = [entry for _, entry in recorder.breakpoints.values()]
    if paused != state.get("breakpoints", []):
        state["breakpoints"] = paused
        changed = True
    if changed:
        put_state(db, state)
    return previous


async def serve(args, root):
    allowed, decrypt = patterns(args.include), patterns(args.decrypt)
    db = writer(root)
    previous = db.execute("SELECT data FROM capture_state WHERE id = 1").fetchone()
    scopes_path = root / "tls-scopes.json"
    scopes = saved_scopes(scopes_path, previous)
    discovery = DebugHTTPSDiscovery(root / "auto-tls-scopes.json", args.auto_debug_https,
                                    android_tls_devices(json.loads(args.android_disabled_https)))
    if not scopes_path.exists():
        save_scopes(scopes_path, scopes)
    if not args.resume:
        db.executescript("BEGIN IMMEDIATE; DELETE FROM websocket_messages; DELETE FROM request_marks; DELETE FROM requests; COMMIT;")
    state = {"active": False, "devices": [], "ca": str(root / "ca/mitmproxy-ca-cert.pem"), "session": str(uuid4()),
             "decryptDomains": sorted(decrypt), "deviceDecryptDomains": serialize_scopes(scopes), "decryptError": "",
             "iosCertificate": {}, "androidCertificate": {}, "networkProfiles": {},
             "automaticHTTPS": {**discovery.status(), **discovery.snapshot()}}
    config = root / "decrypt-settings.json"
    auto_config = root / "auto-https-settings.json"
    network_config = root / "network-profile.json"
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
    if not (root / "ca/mitmproxy-ca-cert.pem").is_file():
        certs.CertStore.from_store(root / "ca", "mitmproxy", 2048)
    master = DumpMaster(options.Options(confdir=str(root / "ca"), mode=proxy_modes(ports)),
                        with_termlog=False, with_dumper=False)
    master.options.update(connection_strategy="lazy", stream_large_bodies=str(BODY_LIMIT), upstream_cert=False)
    recorder = Recorder(ports, allowed, decrypt, discovery)
    recorder.device_decrypt = scopes
    recorder.untrusted_ios = {device["udid"] for device in ios}
    master.addons.add(recorder)
    redirector = SimulatorRedirector(master.addons.get("proxyserver"), ios)
    worker = asyncio.create_task(master.run())
    monitors = []
    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(sig, stop.set)
    try:
        await prepare_simulator_certificates(root, ios, recorder, state, decrypt)
        if stop.is_set():
            return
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
            if device["platform"] == "android":
                await android.identify(device)
            route = dict(device, port=port, state="active")
            if device["platform"] == "android":
                try:
                    await android.connect(route, recorder.probe_path)
                    recorder.prepare_android_https(route)
                except (OSError, ValueError, TimeoutError) as exc:
                    route.update(state="blocked", message=str(exc))
            state["devices"].append(route)
        ios_routes = [dict(device, state="connecting") for device in ios] if not args.explicit_ios else []
        state["devices"].extend(ios_routes)
        state["active"] = True
        put_state(db, state)
        if not args.explicit_ios:
            monitors.append(asyncio.create_task(monitor_ios(root, redirector, recorder, chosen, state, db)))
        if android.adb and (not chosen or any(key.startswith("android:") for key in chosen)):
            monitors.append(asyncio.create_task(monitor_android(master, proxy, android, recorder, ports, chosen, state, db)))
            monitors.append(asyncio.create_task(stage_android_certificates(root, android, recorder.android_certificate_requests, state, db)))
        profile_updated = debug_updated = auto_updated = None
        while not stop.is_set() and not worker.done() and os.getppid() == args.parent:
            await process_android_shutdowns(root, android, state, db, ports)
            updated = await apply_decryption(config, updated, recorder, state, db, proxy, scopes_path)
            auto_updated = await apply_automatic_https(auto_config, auto_updated, recorder, state)
            profile_updated = apply_network_profiles(network_config, profile_updated, recorder, state, db)
            debug_updated = sync_debug_rules(root, debug_updated, recorder, state, db)
            apply_https_actions(https_actions, recorder, state, db, proxy)
            if recorder.pending or recorder.pending_messages:
                put_requests(db, list(recorder.pending), list(recorder.pending_messages))
                recorder.pending.clear()
                recorder.pending_messages.clear()
            if publish_automatic_https(discovery, state):
                put_state(db, state)
            await asyncio.sleep(.18)
    finally:
        try:
            for monitor in monitors:
                monitor.cancel()
            for monitor in monitors:
                with suppress(asyncio.CancelledError):
                    await monitor
            with suppress(RuntimeError, OSError):
                redirector.close()
            await android.restore_all()
            if recorder.pending or recorder.pending_messages:
                put_requests(db, list(recorder.pending), list(recorder.pending_messages))
            state["active"] = False
            state["networkProfiles"] = {}
            state["debugRules"] = []
            state["breakpoints"] = []
            state["unrestored"] = list(android.entries)
            publish_automatic_https(discovery, state)
            put_state(db, state)
        finally:
            with suppress(OSError):
                config.unlink(missing_ok=True)
                auto_config.unlink(missing_ok=True)
                network_config.unlink(missing_ok=True)
                (root / RULE_FILE).unlink(missing_ok=True)
            for future, _ in recorder.breakpoints.values():
                if not future.done():
                    future.set_result({"decision": "continue"})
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
    parser.add_argument("--auto-debug-https", action="store_true")
    parser.add_argument("--android-disabled-https", default="{}")
    parser.add_argument("--explicit-ios", action="store_true")
    parser.add_argument("--prepare-ios", action="store_true")
    parser.add_argument("--prepare-ca", action="store_true")
    parser.add_argument("--device", action="append", default=[])
    parser.add_argument("--resume", action="store_true")
    parser.add_argument("--shutdown-android", metavar="SERIAL")
    args = parser.parse_args()
    if args.prepare_ios:
        asyncio.run(prepare_ios())
        return
    os.umask(0o077)
    root = args.root.resolve()
    root.mkdir(parents=True, exist_ok=True)
    if args.shutdown_android:
        try:
            asyncio.run(shutdown_android(root, args.shutdown_android))
        except (OSError, ValueError, TimeoutError) as exc:
            sys.exit(str(exc))
        return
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
