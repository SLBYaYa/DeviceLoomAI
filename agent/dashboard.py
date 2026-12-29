"""Local dashboard and HTTP device sessions with optional LAN sharing."""
import argparse
import base64
import asyncio
import contextlib
import ipaddress
import json
import os
import re
import secrets
import socket
import subprocess
import sys
import time
import webbrowser
import weakref
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit
from urllib.request import Request as HTTPRequest, urlopen

import uvicorn
from starlette.applications import Starlette
from starlette.middleware.base import BaseHTTPMiddleware
from starlette.requests import Request
from starlette.responses import FileResponse, JSONResponse, Response, StreamingResponse
from starlette.routing import Route

from control import Connection, STATE, hosts
from dashboard_lan import CONTROL_TOOLS, GUEST_ROUTES, VIEW_TOOLS, LanShare
from devices import canonical_device, device_busy
import dashboard_preview
import dashboard_annotations
from holds import take_control
from team_sync import projects, poll
import device_agent
import editor_setup
import appearance
import team_client
from team_projects import hosted_project
from run_records import Run
import workflow_library as library
from run_archive import details, history, inside, run_directory

WEB = Path(__file__).parent / "web"
STATE_FILE = STATE / "dashboard.json"
TOOLS = frozenset({"press_button", "rotate_display", "list_devices", "claim_device", "release_device", "read_ui", "tap", "tap_id", "tap_point",
                   "run_e2e_project", "tap_fraction", "touch_fraction", "swipe", "ios_device_readiness", "connect_browser", "browser_contexts", "browser_windows",
                   "browser_navigate", "browser_source", "browser_find", "browser_tap", "set_fold_posture", "cloud_device_catalog", "cloud_device_start",
                   "aws_device_start", "cloud_device_stop", "cloud_device_ui", "cloud_device_screenshot", "cloud_device_tap", "shared_projects", "shared_runs", "share_run", "import_shared_run", "type_text", "paste_text", "launch_app", "screenshot"})


class Session:
    def __init__(self, host, *, inventory=None):
        self.host = host
        self.peer = Connection(host, viewer=host != "local", inventory=inventory)
        self.last = self.heartbeat = time.monotonic()
        self.busy = 0
        self.devices = {}
        self.frames = dashboard_annotations.Frames()
        self.inventory_time = 0.0
        self.preview = None
        self.viewing = None
        self.frame_time = 0
        self.controls = {}
        self.inputs = {}  # Guest input peers own exactly one device each.
        self.taken = set()
        self.input_lock = asyncio.Lock()
        self.epoch = 0
        self.closing = False

    def remember_devices(self, devices):
        self.devices = {d["udid"]: d.get("name") or d["udid"] for d in devices}
        self.inventory_time = time.monotonic()

    async def release_idle_guest(self):
        # Stream activity is not evidence of a responsive controller. The page
        # sends an independent heartbeat every second while visible.
        if not self.busy and not self.closing and self.controls and time.monotonic() - self.heartbeat > 20:
            for device, owner in list(self.controls.items()):
                with contextlib.suppress(ValueError, RuntimeError, OSError, TimeoutError):
                    await self.interrupt(device, owner)

    async def close(self):
        self.closing = True
        async with self.input_lock:
            peers = {self.peer, *self.inputs.values()}
            self.inputs.clear()
            self.controls.clear()
            await asyncio.gather(*(p.close() for p in peers))

    async def release_input(self, device):
        peer = self.inputs.pop(device, self.peer)
        self.controls.pop(device, None)
        try:
            return await peer.call("release_device", {"device": device})
        finally:
            if peer is not self.peer:
                await peer.close()

    async def interrupt(self, device=None, owner=None):
        if device is None:
            self.preview = self.viewing = None
            self.frames = dashboard_annotations.Frames()
        elif not owner or self.controls.get(device) != owner:
            raise ValueError("控制状态已改变。")
        self.epoch += 1
        async with self.input_lock:
            for key, identity in list(self.controls.items()):
                if device is None or (key == device and owner == identity):
                    await self.release_input(key)


def make_app(token, *, interface=None, control=False, preview_hub=None, claim_locks=None, resume_share=None):
    sessions = {}
    if claim_locks is None:
        claim_locks = weakref.WeakValueDictionary()
    previews = preview_hub or dashboard_preview.PreviewHub()
    active_agents = {}
    guest = interface is not None
    sharing = None if guest else LanShare()
    tools = (CONTROL_TOOLS if control else VIEW_TOOLS) if guest else TOOLS

    standby = None

    def warm_control():
        nonlocal standby
        # At most one unused controller for the entire share. No device is claimed
        # until the visitor asks. Never return a used connection to the pool.
        if guest and control and standby is None and not app.state.paused:
            from server import list_devices
            standby = Connection("local", inventory=list_devices)
            standby.warm()

    async def discard_standby():
        nonlocal standby
        unused, standby = standby, None
        if unused:
            await unused.close()

    def guest_app(token, **options):
        # Serialize host/guest handoffs without sharing credentials or session access.
        return make_app(token, preview_hub=previews, claim_locks=claim_locks, **options)

    def local_sessions():
        for session in sessions.values():
            if session.host == "local" and not session.closing:
                yield session, False
        shared = sharing.guest_app
        if shared:
            for session in shared.state.sessions.values():
                if not session.closing:
                    yield session, True

    def previous_controller(device, requester):
        # A share can replace another guest of that share, never an automation
        # process or the host. The local dashboard may also reclaim guest input.
        candidates = sessions.values() if guest else (s for s, _ in local_sessions())
        return next((s for s in candidates if s is not requester and device in s.controls), None)

    @contextlib.asynccontextmanager
    async def input_guard(session, device, takeover):
        async with contextlib.AsyncExitStack() as stack:
            previous = None
            if takeover:
                await stack.enter_async_context(claim_locks.setdefault(device, asyncio.Lock()))
                previous = previous_controller(device, session)
            # Two visitors may be exchanging different devices at the same time.
            for target in sorted([session, previous] if previous else [session], key=id):
                await stack.enter_async_context(target.input_lock)
            yield previous if previous and device in previous.controls else None

    async def claim_live(session, device, previous, interactive):
        nonlocal standby
        if interactive and device in session.controls:
            return device
        if previous:
            previous.taken.add(device)
            if guest:
                # Transfer only the selected channel, keeping its kernel lease.
                # The native ready barrier ends any previous touch before new input.
                session.inputs[device] = previous.inputs.pop(device)
                previous.controls.pop(device)
            else:
                await previous.release_input(device)
        if guest and device not in session.inputs:
            session.inputs[device], standby = standby or Connection("local"), None
        peer = session.inputs.get(device, session.peer)

        async def claim(key):
            return await peer.call("claim_device", {"device": key, "interactive": interactive})

        try:
            result = await take_control(device, claim)
        except BaseException:
            if guest:
                await session.inputs.pop(device).close()
            raise
        if interactive:
            session.taken.discard(device)
            session.controls[device] = secrets.token_hex(12)
            session.heartbeat = time.monotonic()
        return result

    def sharing_state():
        owners, viewers = {}, {}
        for session, remote in local_sessions():
            for device, identity in session.controls.items():
                owners[device] = {"id": identity, "guest": remote}
            if remote and session.viewing and (session.preview or time.monotonic() - session.frame_time < 2):
                viewers[session.viewing] = viewers.get(session.viewing, 0) + 1
        return {**sharing.status(), "owners": owners, "viewers": viewers,
                "lastIssue": previews.last_issue, "postures": previews.postures}

    async def expire():
        while True:
            await asyncio.sleep(3 if guest else 30)
            if standby and (app.state.paused or not any(s.preview for s in sessions.values())):
                await discard_standby()
            for key, session in list(sessions.items()):
                session.frames.prune()
                if guest:
                    await session.release_idle_guest()
                if not session.busy and time.monotonic() - session.last > 300:
                    if sessions.pop(key, None) is session:
                        await session.close()

    @contextlib.asynccontextmanager
    async def lifespan(app):
        nonlocal resume_share
        from server import run

        tasks = [asyncio.create_task(expire())]
        if not guest:
            tasks.append(asyncio.create_task(poll(run)))
        try:
            # Only an in-process host upgrade can supply a running share. The
            # link is not persisted and a normal app launch stays private.
            if sharing and resume_share:
                url = urlsplit(resume_share["url"])
                await sharing.start(url.port, resume_share["control"], guest_app, resume=resume_share)
                resume_share = None
            yield
        finally:
            await discard_standby()
            if sharing:
                await sharing.stop()
            if preview_hub is None:
                await previews.close()
            agents = list(active_agents.values())
            for task in [*tasks, *agents]:
                task.cancel()
            await asyncio.gather(*tasks, *agents, return_exceptions=True)
            await asyncio.gather(*(s.close() for s in sessions.values()))

    async def static(request):
        name = request.path_params.get("asset", "index.html")
        if name not in ("index.html", "dashboard.css", "dashboard.js", "language.js"):
            return Response(status_code=404)
        if name == "index.html":
            html = (WEB / name).read_text(encoding="utf-8")
            html = html.replace('data-appearance="system"', f'data-appearance="{appearance.load(STATE)}"', 1)
            if guest:
                access = "control" if control else "view"
                html = re.sub(r"<!-- host-only -->.*?<!-- /host-only -->", "", html, flags=re.DOTALL)
                html = html.replace("<body>", f'<body data-guest="{access}">', 1)
            return Response(html, media_type="text/html")
        return FileResponse(WEB / name)

    async def api(request: Request):
        path = request.path_params["path"]
        if guest:
            # Exact routes only. Control permission never grants access to stored runs or files.
            if path not in GUEST_ROUTES.get(request.method, ()):
                return Response(status_code=403)
        elif path == "lan":
            if request.method == "POST":
                body = await request.json()
                if not isinstance(body, dict):
                    return Response(status_code=400)
                return JSONResponse(await sharing.start(request.scope["server"][1], body.get("control") is True, guest_app))
            if request.method == "DELETE":
                return JSONResponse(await sharing.stop())
            return JSONResponse(sharing.status())
        elif path == "lan/state" and request.method == "GET":
            return JSONResponse(sharing_state())
        elif path in ("lan/pause", "lan/resume") and request.method == "POST":
            return JSONResponse(await sharing.pause(path == "lan/pause"))
        elif path == "lan/interrupt" and request.method == "POST":
            body = await request.json()
            device, owner = canonical_device(body["device"]), body["id"]
            # A stale button must never release a new controller or an unrelated CLI job.
            for target, _ in local_sessions():
                if owner and target.controls.get(device) == owner:
                    await target.interrupt(device, owner)
                    return JSONResponse(sharing_state())
            return JSONResponse({"error": "控制状态已改变。"}, status_code=409)
        if path == "appearance":
            if request.method == "GET":
                return JSONResponse({"mode": appearance.load(STATE)})
            if request.method == "POST":
                body = await request.json()
                return JSONResponse({"mode": appearance.save(STATE, body["mode"])})
            return Response(status_code=405)
        if path == "editor/setup":
            if request.method == "GET":
                return JSONResponse(editor_setup.detected())
            if request.method == "POST":
                body = await request.json()
                return JSONResponse(await asyncio.to_thread(editor_setup.write_config, body["project"], body["editor"]))
        if path == "team/manage":
            body = await request.json()
            project = hosted_project(body["project"])
            if project is None:
                raise ValueError("请选择使用 SimGrid 团队服务的项目")
            operation = body.get("operation")
            if operation == "status":
                status = await team_client.request(project)
                if status["role"] == "owner":
                    status["members"] = await team_client.request(project, suffix="/members")
                return JSONResponse(status)
            if operation == "quota":
                return JSONResponse(await team_client.request(project, "PATCH", body={"quota_bytes":body["quota_bytes"]}))
            if operation == "member":
                return JSONResponse(await team_client.request(project, "POST", "/members", {
                    "member":body["member"],"role":body["role"],"rotate":body.get("rotate",False)}))
            if operation == "revoke":
                await team_client.request(project, "DELETE", "/members", {"member":body["member"]})
                return Response(status_code=204)
            raise ValueError("Unknown team management operation")
        if path == "device-agent" and request.method == "POST":
            from server import run
            if len(active_agents) >= 12:
                return JSONResponse({"error":"运行中的 Agent 会话过多"}, status_code=429)
            body = await request.json()
            task = body["task"].strip()
            provider = body["provider"]
            if not task or len(task) > 8000 or provider not in {"codex","model"}:
                raise ValueError("请输入任务并选择模型")
            devices, project = device_agent.allowed(body["devices"], body.get("project",""), body.get("scheme",""), body.get("package",""))
            record = Run("agent", task.splitlines()[0][:100], ", ".join(devices))
            work = asyncio.create_task(device_agent.run_agent(run, record, task, devices, project, provider))
            active_agents[record.path.name] = work
            work.add_done_callback(lambda _: active_agents.pop(record.path.name, None))
            return JSONResponse({"id":record.path.name}, status_code=202)
        if path.startswith("device-agent/") and request.method == "DELETE":
            identifier = path.partition("/")[2]
            work = active_agents.get(identifier)
            if work is not None:
                work.cancel()
                await asyncio.gather(work, return_exceptions=True)
            return Response(status_code=204)
        if request.method == "GET":
            if path == "sync":
                from team_sync import snapshot
                return JSONResponse(await asyncio.to_thread(snapshot))
            if path == "hosts":
                return JSONResponse(["local"] if guest else ["local", *sorted(set(hosts()) - {"local"})])
            if path == "ping":
                return JSONResponse({"name": "SimGrid"})
            if path == "runs":
                records, groups = await asyncio.gather(asyncio.to_thread(history), asyncio.to_thread(projects))
                for record in records:
                    if record["id"] in groups:
                        record["project"] = groups[record["id"]]
                return JSONResponse(records)
            if path.startswith("runs/"):
                run_id, sep, relative = path[5:].partition("/")
                if not sep:
                    return JSONResponse(await asyncio.to_thread(details, run_id))
                file = inside(run_directory(run_id), relative)
                if not file.is_file():
                    return Response(status_code=404)
                return FileResponse(file, filename=file.name, media_type="application/octet-stream")
            if path == "workflows":
                return JSONResponse(library.files())
            if path.startswith("workflows/"):
                return JSONResponse({"source": library.location(path[10:]).read_text()})
            if path == "tools":
                return JSONResponse(sorted(tools))
        if request.method == "POST" and path == "workflows":
            body = await request.json()
            await asyncio.to_thread(library.save, body["name"], body["source"])
            return JSONResponse({"name": body["name"]})
        if request.method == "POST" and path == "draft":
            from server import run
            body = await request.json()
            return JSONResponse(await library.draft(run, body["instruction"], body.get("source", ""), body.get("failed_run", ""), body.get("provider", "codex")))
        if request.method == "POST" and path == "project":
            body = await request.json()
            run_directory(body["id"])
            name = body["project"].strip()
            if len(name) > 150:
                raise ValueError("项目名过长")
            await asyncio.to_thread(projects, (body["id"], name))
            return JSONResponse({"project": name})
        if request.method == "POST" and path == "sessions":
            if len(sessions) >= 32:
                return JSONResponse({"error": "活跃会话过多"}, status_code=429)
            key = secrets.token_urlsafe(32)
            data = await request.body()
            options = json.loads(data) if data else {}
            if not isinstance(options, dict):
                return Response(status_code=400)
            host = options.get("host", "local")
            if host != "local" and (guest or host not in hosts()):
                raise ValueError("未配置此主机")
            inventory = None
            if guest:
                from server import list_devices
                inventory = list_devices
            session = Session(host, inventory=inventory)
            sessions[key] = session
            response = {"session": key, "tools": sorted(tools)}
            try:
                if not guest:
                    await asyncio.wait_for(asyncio.shield(session.peer.ready), timeout=30)
                elif options.get("includeDevices") is True:
                    # Overlap one shared MCP warmup with discovery. No input lease
                    # or device-specific touch channel until an explicit claim.
                    warm_control()
                    devices = await session.peer.call("list_devices", {})
                    session.remember_devices(devices)
                    response.update(devices=devices, paused=app.state.paused)
            except BaseException:
                sessions.pop(key, None)
                await session.close()
                raise
            return JSONResponse(response, status_code=201)
        session_key = request.headers.get("X-SimGrid-Session", "")
        session = sessions.get(session_key)
        if not session or session.closing:
            return JSONResponse({"error": "设备会话已过期，请重新连接"}, status_code=409)
        session.last = session.heartbeat = time.monotonic()
        if request.method == "GET" and path == "live":
            device = request.query_params.get("device")
            state = {"paused": app.state.paused, "controlled": device in session.controls}
            if device in session.taken:
                state["takenOver"] = True
            if not app.state.paused and device in session.devices:
                if device in previews.postures:
                    state["posture"] = previews.postures[device]
                if not state["controlled"] and session.host == "local":
                    transferable = (not guest or control) and previous_controller(device, session) is not None
                    state["occupied"] = transferable or device_busy(device)
                    state["transferable"] = transferable
            return JSONResponse(state)
        if request.method == "DELETE" and path == "sessions":
            if request.query_params.get("leaving") == "1" and session.busy:
                # pagehide cannot retry a 409. Drain the last in-flight gesture before
                # releasing its input channel and lease.
                session.closing = True
                session.preview = None
                return Response(status_code=202)
            if session.busy:
                return JSONResponse({"error": "设备操作执行中"}, status_code=409)
            sessions.pop(request.headers["X-SimGrid-Session"])
            await session.close()
            return Response(status_code=204)
        epoch = session.epoch
        def unavailable():
            return app.state.revoked or app.state.paused or session.closing or session.epoch != epoch

        def interrupted(device=None):
            taken = device in session.taken and not app.state.paused
            message = "其他人已接管，你可以继续观看。" if taken else "控制状态已改变。"
            return JSONResponse({"error": "共享已暂停。" if app.state.paused else message,
                                 "paused": app.state.paused, "interrupted": True, "takenOver": taken}, status_code=409)

        session.busy += 1
        try:
            if request.method == "POST" and path == "annotations":
                if session.host != "local":
                    return Response(status_code=403)
                if unavailable():
                    return interrupted()
                payload = bytearray()
                async for chunk in request.stream():
                    if len(payload) + len(chunk) > 4096:
                        return Response(status_code=413)
                    payload.extend(chunk)
                async with previews.render_slots:
                    issue, number = await session.frames.submit(json.loads(payload), guest, lambda: not unavailable())
                if guest:
                    previews.last_issue = issue
                return JSONResponse({"saved": True, "issue_number": number}, status_code=201)
            if request.method == "POST" and path == "execute":
                if session.host != "local":
                    raise ValueError("在工作流文件所在的主机执行测试")
                body = await request.json()
                workflow_file = library.location(body["name"])
                arguments = {"device": body["device"], "path": str(workflow_file)}
                if workflow_file.suffix == ".mobflow":
                    if body.get("planner") not in ("codex", "model"):
                        raise ValueError("自然语言工作流需选择模型")
                    arguments["planner"] = body["planner"]
                return JSONResponse(await session.peer.call("run_workflow", arguments))
            if request.method == "POST" and path == "call":
                body = await request.json()
                if body["tool"] not in tools:
                    if guest:
                        return Response(status_code=403)
                    raise ValueError("此工具不在 HTTP 设备操作列表中")
                arguments = body.get("arguments", {})
                tool = body["tool"]
                if guest and tool == "list_devices" and arguments:
                    return Response(status_code=400)
                if tool in ("press_button", "rotate_display", "claim_device", "release_device", "tap_fraction", "touch_fraction", "read_ui", "set_fold_posture"):
                    if not isinstance(arguments, dict):
                        return Response(status_code=400)
                    device = arguments.get("device")
                    if guest or device is not None:
                        device = canonical_device(device)
                        arguments["device"] = device
                    interactive = guest or body.get("live") is True
                    takeover = tool == "claim_device" and interactive and session.host == "local"
                    identity = request.headers.get("X-SimGrid-Control", session.controls.get(device))
                    async with input_guard(session, device, takeover) as previous:
                        if unavailable():
                            return interrupted(device)
                        if tool == "claim_device":
                            if session.host != "local":
                                result = await session.peer.call("accept_control", arguments)
                                if interactive:
                                    session.controls.setdefault(device, secrets.token_hex(12))
                            else:
                                result = await claim_live(session, device, previous, interactive)
                            if unavailable():
                                return interrupted(device)
                        else:
                            if (guest and not identity) or identity != session.controls.get(device):
                                return interrupted(device)
                            if tool == "release_device":
                                result = await session.release_input(device)
                            else:
                                result = await session.inputs.get(device, session.peer).call(tool, arguments)
                            if tool == "set_fold_posture" and session.host == "local" and isinstance(result, dict):
                                previews.postures[device] = {"pose": result.get("pose"), "angle": result.get("angleDegrees"),
                                                            "revision": secrets.token_hex(8)}
                            if app.state.paused:
                                return interrupted()
                        headers = {}
                        if tool == "claim_device" and interactive:
                            headers["X-SimGrid-Control"] = session.controls[device]
                        return JSONResponse(result, headers=headers)
                result = await session.peer.call(body["tool"], arguments)
                if body["tool"] == "list_devices":
                    session.remember_devices(result)
                return JSONResponse(result)
            if request.method == "GET" and path == "screen":
                if unavailable():
                    return interrupted()
                # Read-only viewing must also work while the CI runner holds the input lease.
                from device_backend import capture
                from server import run
                device = request.query_params["device"]
                if session.host != "local":
                    frame = await session.peer.call("watch_frame", {"device": device})
                    return Response(base64.b64decode(frame["png"]), media_type="image/png")
                if time.monotonic() - session.inventory_time > 10 or device not in session.devices:
                    devices = await session.peer.call("list_devices", {})
                    session.remember_devices(devices)
                if device not in session.devices:
                    raise ValueError("设备已离线")
                if unavailable():
                    return interrupted()
                frame_id = dashboard_annotations.stream_id()
                name = session.devices[device]
                headers = {"X-Preview-Id": frame_id}
                if request.query_params.get("live") == "1" and (args := dashboard_preview.command(device)):
                    # One active view per browser session. Never accept a device supplied
                    # by the URL without checking this host's current inventory first.
                    if guest and not session.inputs:
                        warm_control()
                    session.preview = marker = object()
                    session.viewing = device
                    def active():
                        if app.state.paused or app.state.revoked or session.closing or sessions.get(session_key) is not session or session.preview is not marker:
                            return False
                        session.last = time.monotonic()
                        return True
                    async def stream():
                        index = 0
                        try:
                            async for frame in previews.stream(device, args, active):
                                if active():
                                    if len(frame) > 4:
                                        index += 1
                                        session.frames.remember(f"{frame_id}.{index}", device, name, frame, offset=4)
                                    yield frame
                        finally:
                            if session.preview is marker:
                                session.preview = session.viewing = None
                    return StreamingResponse(stream(), headers=headers,
                                             media_type="application/x-deviceloom-jpeg")
                image = await capture(run, device)
                if unavailable():
                    return interrupted()
                session.viewing, session.frame_time = device, time.monotonic()
                session.frames.remember(frame_id, device, name, image)
                return Response(image, headers=headers, media_type="image/png")
            return Response(status_code=404)
        finally:
            session.busy -= 1
            session.last = time.monotonic()
            if session.closing and not session.busy:
                sessions.pop(session_key, None)
                await session.close()

    app = Starlette(routes=[Route("/", static), Route("/static/{asset}", static),
                            Route("/api/{path:path}", api, methods=["GET", "POST", "DELETE"])], lifespan=lifespan)
    app.state.revoked = False
    app.state.paused = False
    app.state.sessions = sessions

    async def authenticate(request, call_next):
        host = request.headers.get("host", "").lower()
        if guest:
            port = request.scope["server"][1]
            if (app.state.revoked or host != f"{interface.ip}:{port}" or not request.client
                    or ipaddress.ip_address(request.client.host) not in interface.network):
                return Response(status_code=403)
        elif not re.fullmatch(r"(?:127\.0\.0\.1|localhost|\[::1\])(?::\d{1,5})?", host):
            return Response(status_code=403)
        origin = request.headers.get("origin")
        if origin and origin != f"{request.url.scheme}://{host}":
            return Response(status_code=403)
        if request.scope["path"].startswith("/api/"):
            provided = request.headers.get("authorization", "")
            if not secrets.compare_digest(provided.encode(), ("Bearer " + token).encode()):
                return Response(status_code=401)
        try:
            response = await call_next(request)
        except FileNotFoundError:
            response = JSONResponse({"error": "找不到文件或所需工具"}, status_code=404)
        except (TypeError, ValueError, RuntimeError, KeyError, OSError, TimeoutError) as exc:
            response = JSONResponse({"error": str(exc)}, status_code=400)
        response.headers.update({"Cache-Control": "no-store", "X-Content-Type-Options": "nosniff",
            "Referrer-Policy": "no-referrer", "Content-Security-Policy":
            "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' blob:; object-src 'none'; frame-ancestors 'none'"})
        return response

    app.add_middleware(BaseHTTPMiddleware, dispatch=authenticate)
    return app


def read_service():
    try:
        state = json.loads(STATE_FILE.read_text())
        url = "http://127.0.0.1:" + str(int(state["port"]))
        with urlopen(HTTPRequest(url + "/api/ping", headers={"Authorization": "Bearer " + state["token"]}), timeout=1) as res:
            if json.load(res)["name"] == "SimGrid":
                return url + "/#" + state["token"]
    except (OSError, ValueError, KeyError):
        return None


def serve(port, *, token=None, resume_share=None):
    STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
    with (STATE / "dashboard.lock").open("a") as lock, socket.socket() as sock:
        if os.name == "nt":
            import msvcrt
            lock.seek(0)
            try:
                msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
            except PermissionError:
                return
        else:
            import fcntl
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind(("127.0.0.1", port))
        token = token or secrets.token_urlsafe(40)
        tmp = STATE_FILE.with_suffix(".tmp")
        with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as stream:
            json.dump({"port": sock.getsockname()[1], "token": token}, stream)
        os.replace(tmp, STATE_FILE)
        try:
            config = uvicorn.Config(make_app(token, resume_share=resume_share), log_level="warning", access_log=False, proxy_headers=False)
            asyncio.run(uvicorn.Server(config).serve(sockets=[sock]))
        finally:
            STATE_FILE.unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["serve", "open", "url"], default="open", nargs="?")
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--language", choices=["en", "zh-Hans"], default="en")
    args = parser.parse_args()
    if args.action == "serve":
        serve(args.port)
    else:
        url = read_service()
        if not url:
            subprocess.Popen([sys.executable, __file__, "serve", "--port", str(args.port)],
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                             start_new_session=True)
            for _ in range(80):
                time.sleep(0.15)
                url = read_service()
                if url:
                    break
        if not url:
            sys.exit("运行台启动失败。请直接运行 dashboard.py serve 查看错误。")
        if args.action == "url":
            print(url)
        else:
            parts = urlsplit(url)
            webbrowser.open(urlunsplit(parts._replace(query="lang=" + args.language)))
