"""Authenticated loopback dashboard and HTTP device sessions."""
import argparse
import base64
import asyncio
import contextlib
import json
import os
import secrets
import socket
import subprocess
import sys
import time
import webbrowser
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit
from urllib.request import Request as HTTPRequest, urlopen

import uvicorn
from starlette.applications import Starlette
from starlette.middleware.base import BaseHTTPMiddleware
from starlette.requests import Request
from starlette.responses import FileResponse, JSONResponse, Response
from starlette.routing import Route

from control import Connection, STATE, hosts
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
TOOLS = frozenset({"list_devices", "claim_device", "release_device", "read_ui", "tap", "tap_id", "tap_point",
                   "run_e2e_project", "tap_fraction", "swipe", "ios_device_readiness", "connect_browser", "browser_contexts", "browser_windows",
                   "browser_navigate", "browser_source", "browser_find", "browser_tap", "set_fold_posture", "cloud_device_catalog", "cloud_device_start",
                   "aws_device_start", "cloud_device_stop", "cloud_device_ui", "cloud_device_screenshot", "cloud_device_tap", "shared_projects", "shared_runs", "share_run", "import_shared_run", "type_text", "paste_text", "launch_app", "screenshot"})


class Session:
    def __init__(self, host):
        self.host = host
        self.peer = Connection(host, viewer=host != "local")
        self.last = time.monotonic()
        self.busy = 0
        self.devices = set()
        self.inventory_time = 0.0


def make_app(token):
    sessions = {}
    active_agents = {}

    async def expire():
        while True:
            await asyncio.sleep(30)
            for key, session in list(sessions.items()):
                if not session.busy and time.monotonic() - session.last > 300:
                    sessions.pop(key)
                    await session.peer.close()

    @contextlib.asynccontextmanager
    async def lifespan(app):
        from server import run

        tasks = [asyncio.create_task(expire()), asyncio.create_task(poll(run))]
        try:
            yield
        finally:
            agents = list(active_agents.values())
            for task in [*tasks, *agents]:
                task.cancel()
            await asyncio.gather(*tasks, *agents, return_exceptions=True)
            await asyncio.gather(*(s.peer.close() for s in sessions.values()))

    async def static(request):
        name = request.path_params.get("asset", "index.html")
        if name not in ("index.html", "dashboard.css", "dashboard.js", "language.js"):
            return Response(status_code=404)
        if name == "index.html":
            html = (WEB / name).read_text(encoding="utf-8")
            html = html.replace('data-appearance="system"', f'data-appearance="{appearance.load(STATE)}"', 1)
            return Response(html, media_type="text/html")
        return FileResponse(WEB / name)

    async def api(request: Request):
        path = request.path_params["path"]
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
                return JSONResponse(["local", *sorted(set(hosts()) - {"local"})])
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
                return JSONResponse(sorted(TOOLS))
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
            host = json.loads(data).get("host", "local") if data else "local"
            if host != "local" and host not in hosts():
                raise ValueError("未配置此主机")
            session = Session(host)
            sessions[key] = session
            try:
                await asyncio.wait_for(asyncio.shield(session.peer.ready), timeout=30)
            except BaseException:
                sessions.pop(key, None)
                await session.peer.close()
                raise
            return JSONResponse({"session": key}, status_code=201)
        session = sessions.get(request.headers.get("X-SimGrid-Session", ""))
        if not session:
            return JSONResponse({"error": "设备会话已过期，请重新连接"}, status_code=409)
        session.last = time.monotonic()
        if request.method == "DELETE" and path == "sessions":
            if session.busy:
                return JSONResponse({"error": "设备操作执行中"}, status_code=409)
            sessions.pop(request.headers["X-SimGrid-Session"])
            await session.peer.close()
            return Response(status_code=204)
        session.busy += 1
        try:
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
                if body["tool"] not in TOOLS:
                    raise ValueError("此工具不在 HTTP 设备操作列表中")
                arguments = body.get("arguments", {})
                if body["tool"] == "claim_device":
                    if session.host != "local":
                        return JSONResponse(await session.peer.call("accept_control", arguments))
                    async def claim(device):
                        return await session.peer.call("claim_device", {"device": device})
                    return JSONResponse(await take_control(arguments["device"], claim))
                return JSONResponse(await session.peer.call(body["tool"], arguments))
            if request.method == "GET" and path == "screen":
                # Read-only viewing must also work while the CI runner holds the input lease.
                from device_backend import capture
                from server import run
                device = request.query_params["device"]
                if session.host != "local":
                    frame = await session.peer.call("watch_frame", {"device": device})
                    return Response(base64.b64decode(frame["png"]), media_type="image/png")
                if time.monotonic() - session.inventory_time > 10 or device not in session.devices:
                    devices = await session.peer.call("list_devices", {})
                    session.devices = {d["udid"] for d in devices}
                    session.inventory_time = time.monotonic()
                if device not in session.devices:
                    raise ValueError("设备已离线")
                return Response(await capture(run, device), media_type="image/png")
            return Response(status_code=404)
        finally:
            session.busy -= 1
            session.last = time.monotonic()

    app = Starlette(routes=[Route("/", static), Route("/static/{asset}", static),
                            Route("/api/{path:path}", api, methods=["GET", "POST", "DELETE"])], lifespan=lifespan)

    async def authenticate(request, call_next):
        if request.url.hostname not in ("127.0.0.1", "localhost", "::1"):
            return Response(status_code=403)
        origin = request.headers.get("origin")
        if origin and (urlsplit(origin).netloc != request.url.netloc or urlsplit(origin).scheme != request.url.scheme):
            return Response(status_code=403)
        if request.url.path.startswith("/api/"):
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


def serve(port):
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
        sock.bind(("127.0.0.1", port))
        token = secrets.token_urlsafe(40)
        tmp = STATE_FILE.with_suffix(".tmp")
        with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as stream:
            json.dump({"port": sock.getsockname()[1], "token": token}, stream)
        os.replace(tmp, STATE_FILE)
        try:
            config = uvicorn.Config(make_app(token), log_level="warning", access_log=False)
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
