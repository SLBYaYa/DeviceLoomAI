"""Run a project's e2e engine through one claimed local target."""
import asyncio
import base64
from contextlib import asynccontextmanager, nullcontext
import hmac
import json
import math
from pathlib import Path
import secrets
import socket
from tempfile import NamedTemporaryFile

from devices import device_kind, target_id
from device_backend import adb, app_action, app_id, capture
from workflow_dsl import execute, ui
from workflow_runners import logged_command
from workflow_input import android_swipe, clear_text, press_key, compound_tap


def snapshot(data, keyboard=False):
    root = {"type": "Application", "children": []}
    stack = [(-1, root)]
    keyboard_shown = False
    for index, entry in enumerate(data["entries"]):
        depth = entry.get("depth", 0)
        while len(stack) > 1 and stack[-1][0] >= depth:
            stack.pop()
        role = entry.get("role", "")
        if role.lower() == "keyboard":
            keyboard_shown = True
        node = {"index": index, "type": role, "children": []}
        for key, field in (("text", "label"), ("value", "value"), ("accessibilityId", "uniqueId"), ("bounds", "frame")):
            if entry.get(field) is not None:
                node[key] = entry[field]
        if "text" in entry:
            node["text"] = entry["text"]
        if entry.get("contentDesc"):
            node["contentDesc"] = entry["contentDesc"]
        for state in entry.get("states", []):
            if state in {"focused", "selected", "checked", "editable", "scrollable", "clickable", "password"}:
                node[state] = True
            if state == "disabled":
                node["enabled"] = False
        if keyboard or role.lower() != "keyboard":
            stack[-1][1]["children"].append(node)
        stack.append((depth, node))
    screen = data["screen"]
    return {"platform": data["platform"], "app": {"bundleId": data.get("appPackage")},
            "viewport": {"width": screen["width"], "height": screen["height"]},
            "keyboardShown": keyboard_shown, "root": root}


def coordinate(body, key):
    value = body.get(key)
    if type(value) not in (int, float) or not math.isfinite(value) or not 0 <= value <= 20000:
        raise ValueError(f"Invalid {key}")
    return str(value)


async def dispatch(run, device, method, operation, body, query):
    serial = target_id(device)

    async def sim(*args):
        return await run("sim-use", *args, "--device", serial)

    if method == "GET":
        if operation == "e2e/snapshot":
            return snapshot(await ui(run, device), query.get("includeKeyboard") == "true")
        if operation == "state":
            data = await ui(run, device)
            return {"packageName": data.get("appPackage"), "keyboardShown": snapshot(data)["keyboardShown"]}
        if operation == "screenshot":
            return {"format": "png", "data": base64.b64encode(await capture(run, device)).decode()}
    elif method == "POST":
        if operation == "bridge/start":
            await ui(run, device)
        elif operation in {"launch-app", "kill-app"}:
            if body.get("arguments") or body.get("environment"):
                raise NotImplementedError("Custom launch arguments and environment are unsupported")
            await app_action(run, device, "launch" if operation == "launch-app" else "terminate", body["bundleId"])
        elif operation == "open-url":
            from workflow_dsl import validate
            await execute(run, device, validate({"action": "open_link", "url": body["url"]}))
        elif operation in {"tap", "long-press"}:
            args = ["-x", coordinate(body, "x"), "-y", coordinate(body, "y")]
            if operation == "long-press":
                args += ["--duration", str(float(coordinate(body, "duration")) / 1000)]
            if device_kind(device) == "android":
                x, y = (str(round(float(coordinate(body, k)))) for k in ("x","y"))
                touch = ["tap",x,y] if operation == "tap" else ["swipe",x,y,x,y,str(round(float(coordinate(body,"duration"))))]
                await run(adb(),"-s",serial,"shell","input",*touch)
            else:
                await sim(operation, *args)
        elif operation in {"double-tap", "two-finger-tap"}:
            await compound_tap(run, device, operation, float(coordinate(body,"x")), float(coordinate(body,"y")))
        elif operation == "swipe" and device_kind(device) == "android":
            await android_swipe(run, serial, *(coordinate(body,k) for k in ("fromX","fromY","toX","toY","duration")))
        elif operation == "swipe":
            await sim("swipe", "--from", coordinate(body, "fromX") + "," + coordinate(body, "fromY"),
                      "--to", coordinate(body, "toX") + "," + coordinate(body, "toY"), "--coordinate-space", "ui",
                      "--duration", str(float(coordinate(body, "duration")) / 1000))
        elif operation == "pinch":
            scale = float(coordinate(body, "scale"))
            if not 0 < scale <= 10:
                raise ValueError("Invalid pinch scale")
            await sim("gesture", "pinch-in" if scale < 1 else "pinch-out", "--scale", str(scale),
                      "--center-x", coordinate(body, "x"), "--center-y", coordinate(body, "y"))
        elif operation == "type":
            await execute(run, device, {"action":"type", "text":body["text"]})
        elif operation == "clear-text":
            await clear_text(run, device)
        elif operation == "press-key":
            await press_key(run, device, body["key"])
        elif operation == "go-home":
            await press_key(run, device, "home")
        else:
            raise NotImplementedError(operation)
        return {}
    raise NotImplementedError(operation)


@asynccontextmanager
async def host(run, device):
    from starlette.applications import Starlette
    from starlette.responses import JSONResponse
    from starlette.routing import Route
    import uvicorn

    token = secrets.token_urlsafe(32)
    lock = asyncio.Lock()
    platform = "android" if device_kind(device) == "android" else "ios"

    async def endpoint(request):
        if not hmac.compare_digest(request.headers.get("x-api-key", "").encode(), token.encode()):
            return JSONResponse({"error": "Invalid run token"}, 403)
        route = request.path_params["path"]
        if request.method == "GET" and route == "health":
            return JSONResponse({"status": "ok", "host": "SimGrid"})
        if request.method == "GET" and route == "devices":
            return JSONResponse([{"id": device, "name": device, "platform": platform,
                                  "connectionState": "connected"}])
        prefix = "devices/" + device + "/"
        if not route.startswith(prefix):
            return JSONResponse({"error": "Unknown run device"}, 404)
        try:
            body = await request.json() if request.method == "POST" else {}
            if not isinstance(body, dict):
                raise ValueError("Expected a JSON object")
            async with lock:
                result = await dispatch(run, device, request.method, route[len(prefix):], body, request.query_params)
            return JSONResponse(result)
        except NotImplementedError as exc:
            return JSONResponse({"error": "Unsupported SimGrid operation: " + str(exc)}, 501)
        except (KeyError, ValueError, TypeError, OSError, TimeoutError) as exc:
            return JSONResponse({"error": str(exc) or "Device command timed out"}, 400)

    app = Starlette(routes=[Route("/api/v1/{path:path}", endpoint, methods=["GET", "POST", "DELETE"])])
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        server = uvicorn.Server(uvicorn.Config(app, access_log=False, log_config=None, lifespan="off",
                                               timeout_graceful_shutdown=5))
        server.capture_signals = nullcontext
        task = asyncio.create_task(server.serve(sockets=[sock]))
        try:
            while not server.started:
                if task.done():
                    await task
                    raise RuntimeError("Local test adapter did not start")
                await asyncio.sleep(0.01)
            yield f"http://127.0.0.1:{sock.getsockname()[1]}", token
        finally:
            server.should_exit = True
            await task


async def project_run(run, record, device, project, files, bundle_id):
    project = Path(project).expanduser().resolve()
    app_id(bundle_id)
    if not project.is_dir() or device_kind(device) == "iphone":
        raise ValueError("Provide a project directory and a simulator or Android target")
    pkg = project / "node_modules"
    manifest_path = pkg / "e2e/package.json"
    if not manifest_path.is_file():
        raise ValueError("Install the e2e runner in this project")
    if not (project / "simgrid.e2e.config.mjs").is_file():
        raise ValueError("Add simgrid.e2e.config.mjs with a default function that creates the project's device engine")
    manifest = json.loads(manifest_path.read_text())
    binary = manifest["bin"]
    cli = (pkg / "e2e" / (binary if isinstance(binary, str) else binary["e2e"])).resolve()
    tests = []
    for name in files:
        path = (project / name).resolve()
        if not path.is_relative_to(project) or not path.is_file():
            raise ValueError("Select existing tests inside the project")
        tests.append(path.relative_to(project).as_posix())
    if not tests:
        raise ValueError("Select at least one test file")
    output = record.path / "e2e"
    record.data["artifacts"]["log"] = "runner.log"
    async with host(run, device) as (url, token):
        config = {"platform": "android" if device_kind(device) == "android" else "ios", "device": device}
        source = ('import createEngine from "./simgrid.e2e.config.mjs";\n'
                  + 'const engine = createEngine({ ...' + json.dumps(config)
                  + ', hostUrl: process.env.SIMGRID_E2E_HOST_URL, token: process.env.SIMGRID_E2E_TOKEN });\n'
                  + 'export default { tests: ' + json.dumps(tests)
                  + ', targets: [{name: "simgrid", engine, app: {bundleId: ' + json.dumps(bundle_id) + '}}] };\n')
        with NamedTemporaryFile(dir=project, prefix=".simgrid-", suffix=".config.mts", delete=False) as stream:
            config_path = Path(stream.name)
        try:
            config_path.write_text(source)
            await logged_command(["node", cli, "run", "--config", config_path, "--workers", "1", "--output", output,
                                  "--reporter", "list", "--no-cache", *tests], record.path / "runner.log", cwd=project,
                                 env={"SIMGRID_E2E_HOST_URL": url, "SIMGRID_E2E_TOKEN": token, "E2E_TELEMETRY_DISABLED": "1"})
        finally:
            config_path.unlink(missing_ok=True)
            report = output / "report.json"
            if report.is_file():
                record.data["artifacts"]["e2e_report"] = "e2e/report.json"
                report_data = json.loads(report.read_text())
                for case in report_data.get("run", {}).get("results", []):
                    attempts = case.get("attempts", [])
                    item = {"name": " / ".join(case["titlePath"]), "status": case["status"],
                            "duration_ms": sum(a.get("durationMs", 0) for a in attempts),
                            "file": case.get("file"), "line": case.get("source", {}).get("line"),
                            "attempts": len(attempts), "artifacts": {}}
                    if attempts:
                        final = attempts[-1]
                        if final.get("error"):
                            item["error"] = final["error"].get("message", "Test failed")
                        for artifact in final.get("artifacts", []):
                            relative = artifact.get("path")
                            if not isinstance(relative, str):
                                continue
                            path = (output / "results" / relative).resolve()
                            if path.is_relative_to(output) and path.is_file():
                                kind = artifact.get("kind", "artifact")
                                name = "screen" if kind == "screenshot" else kind
                                if name in item["artifacts"]:
                                    name = f"{name}-{len(item['artifacts']) + 1}"
                                item["artifacts"][name] = path.relative_to(record.path).as_posix()
                    record.data["steps"].append(item)
                record.save()
