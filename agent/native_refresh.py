"""Persistent simulator edit sessions shared by the desktop, CLI and MCP."""
import asyncio
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import time
from uuid import uuid4

from devices import device_kind, target_id
from run_records import Run, root, write_json
from swiftui_reload import read_json
from workflow_runners import logged_command


SOURCE_TYPES = {".swift", ".m", ".mm"}
BUILD_TYPES = SOURCE_TYPES | {
    ".a", ".c", ".cc", ".cpp", ".entitlements", ".framework", ".gif", ".h", ".hpp",
    ".jpeg", ".jpg", ".json", ".metal", ".modulemap", ".otf", ".pdf", ".plist",
    ".png", ".storyboard", ".strings", ".stringsdict", ".svg", ".ttf", ".xcconfig",
    ".xcscheme", ".xcsettings", ".xcstrings", ".xcworkspacedata", ".xib",
}
IGNORED_FOLDERS = {"build", "DerivedData", "node_modules", ".build", ".git", ".logs"}
BUILD_FILENAMES = {"project.pbxproj", "project.xcproj", "Package.resolved", "Podfile", "Podfile.lock"}
SWIFT_DECLARATIONS = re.compile(
    r"(?m)^\s*(?:@\w+(?:\([^\n]*?\))?\s+)*"
    r"(?:(?:public|private|internal|fileprivate|open|package|final|static|class|"
    r"override|nonisolated|mutating|required|convenience|lazy|weak|unowned|"
    r"indirect|nonmutating|dynamic)\s+)*"
    r"(?:actor|class|struct|enum|protocol|extension|associatedtype|typealias|"
    r"case|let|var|func|init|deinit|subscript)\b[^\n]*"
)
DECLARATION_START = re.compile(r"\b(let|var|func|init|deinit|subscript)\b")
SWIFT_NONCODE = re.compile(
    r'//[^\n]*|/\*[\s\S]*?\*/|(?P<multiline>\#*)"""[\s\S]*?"""(?P=multiline)'
    r'|(?P<single>\#*)"(?:\\[^\n]|[^"\\\n])*"(?P=single)'
)
SWIFT_BRACE = re.compile(r"[{}]")
PERSISTENT_UI_WRITES = re.compile(
    r"(?m)^\s*(?:self\.)?([\w.]+\.(?:isHidden|isEnabled|alpha|transform|backgroundColor))\s*=(?!=)"
)


def state_path(device):
    if device_kind(device) != "simulator":
        raise ValueError("Native refresh requires an iOS simulator")
    return root().parent / "NativeRefresh" / (target_id(device) + ".json")


def source_signature(path, content):
    """A conservative source-change hint, not a Swift ABI check."""
    if path.suffix != ".swift":
        return ""
    source = content.decode(errors="replace")
    code = SWIFT_NONCODE.sub(lambda match: re.sub(r"[^\n]", " ", match[0]), source)
    starts = []
    ends = {}
    for brace in SWIFT_BRACE.finditer(code):
        if brace[0] == "{":
            starts.append(brace.start())
        elif starts:
            ends[starts.pop()] = brace.end()
    matches = list(SWIFT_DECLARATIONS.finditer(code))
    body_end = 0
    declarations = []
    for index, match in enumerate(matches):
        if match.start() < body_end:
            continue
        line = match.group().strip()
        kind = DECLARATION_START.search(line.split("{", 1)[0])
        if kind:
            limit = matches[index + 1].start() if index + 1 < len(matches) else len(code)
            depth = 0
            for offset in range(match.start(), limit):
                symbol = code[offset]
                if symbol in "([":
                    depth += 1
                elif symbol in ")]":
                    depth -= 1
                elif symbol == "{" and depth == 0:
                    body_end = ends.get(offset, body_end)
                    if kind[1] not in {"let", "var"}:
                        line = code[match.start():offset].strip()
                    break
            # Inspect original initializer text so literals retain their type hint.
            if kind[1] in {"let", "var"}:
                line = source[match.start():match.end()].strip()
        if kind and kind[1] in {"let", "var"}:
            # Keep the initializer type hint. A property initialized to a string
            # versus an integer can otherwise keep the same spelling before '='.
            prefix, sep, initializer = line.partition("=")
            if sep and ":" not in prefix:
                value = initializer.lstrip()
                hint = re.match(r'(?P<number>-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)|[A-Za-z_][\w.]*|["\[(.]', value)
                if hint and hint["number"]:
                    initializer_shape = "float" if any(char in hint[0] for char in ".eE") else "integer"
                elif hint and hint[0] in {"true", "false"}:
                    initializer_shape = "boolean"
                else:
                    initializer_shape = hint[0] if hint else value[:12]
                line = prefix + "=" + initializer_shape
            else:
                line = prefix
        declarations.append(" ".join(line.split("{", 1)[0].split()))
    return hashlib.sha256("\n".join(declarations).encode()).hexdigest()


def project_files(project_root):
    try:
        listing = subprocess.run(["git", "-C", project_root, "ls-files", "--cached", "--others",
                                  "--exclude-standard", "-z"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                 check=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        listing = None
    if listing is not None:
        for value in set(listing.split(b"\0")):
            if not value:
                continue
            name = os.fsdecode(value)
            filename = os.path.basename(name)
            if (os.path.splitext(filename)[1] in BUILD_TYPES or filename in BUILD_FILENAMES
                    or ".xcassets/" in name):
                path = project_root / name
                try:
                    info = path.lstat()
                except FileNotFoundError:
                    continue
                if stat.S_ISREG(info.st_mode):
                    yield path, info
        return

    folders = [(project_root, False)]
    while folders:
        directory, assets = folders.pop()
        try:
            with os.scandir(directory) as entries:
                for entry in entries:
                    name = entry.name
                    if name.startswith(".") or entry.is_symlink():
                        continue
                    if entry.is_dir(follow_symlinks=False):
                        if name not in IGNORED_FOLDERS:
                            folders.append((entry.path, assets or name.endswith(".xcassets")))
                    elif (assets or os.path.splitext(name)[1] in BUILD_TYPES or name in BUILD_FILENAMES
                          ) and entry.is_file(follow_symlinks=False):
                        yield Path(entry.path), entry.stat(follow_symlinks=False)
        except FileNotFoundError:
            # An editor may replace a directory while we walk the workspace.
            continue


def snapshot(project_root, previous=None):
    previous = previous or {}
    result = {}
    for path, info in project_files(project_root):
        name = os.path.relpath(path, project_root)
        try:
            stamp = [info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns]
            old = previous.get(name)
            if old and old["stamp"] == stamp and (path.suffix != ".swift" or "ui_writes" in old):
                result[name] = old
            else:
                entry = {"stamp": stamp}
                if path.suffix in SOURCE_TYPES:
                    data = path.read_bytes()
                    entry.update(digest=hashlib.sha256(data).hexdigest(), shape=source_signature(path, data))
                    if path.suffix == ".swift":
                        entry["ui_writes"] = sorted(set(PERSISTENT_UI_WRITES.findall(data.decode(errors="replace"))))
                result[name] = entry
        except FileNotFoundError:
            continue
    return result


def changes(before, after, built_writes=None):
    edited = {}
    rebuild = []
    for name in sorted(before.keys() | after.keys()):
        if Path(name).suffix == ".md":
            continue
        old, new = before.get(name), after.get(name)
        if old == new:
            continue
        if old and new and "digest" in new and old.get("digest") == new["digest"]:
            continue
        # The original binary may set this property on an object that will stay
        # alive after a patch. Removing that assignment cannot undo its effect.
        removed_writes = set((built_writes or {}).get(name, [])) - set((new or {}).get("ui_writes", []))
        swift = Path(name)
        if (old and new and swift.suffix == ".swift" and swift.name != "Package.swift"
                and old.get("shape") == new.get("shape") and "digest" in new and not removed_writes):
            edited[name] = new["digest"]
        else:
            rebuild.append(name)
    return edited, rebuild


def remember(device, project, scheme, native_reload, launch, *, previous=None, custom=False):
    project = Path(project).expanduser().resolve(strict=True)
    path = state_path(device)
    path.parent.mkdir(parents=True, exist_ok=True)
    files = snapshot(project.parent) if previous is None else previous
    built_writes = {name: entry["ui_writes"] for name, entry in files.items() if entry.get("ui_writes")}
    write_json(path, {"project": str(project), "scheme": scheme, "native_reload": native_reload,
                      "launch": launch, "custom": custom, "files": files, "built_writes": built_writes})


async def request_refresh(launch, files, invalidate=None):
    status_file = Path(launch["status_file"])
    session, pid = launch["session"], launch["pid"]
    status = read_json(status_file)
    if status.get("session") != session or status.get("pid") != pid or status.get("protocol") not in {2, 3}:
        raise ValueError("The original app is no longer running with this refresh session")
    if invalidate and status["protocol"] < 3:
        raise ValueError("Start the app with the current native Debug plugin to invalidate its layout cache")
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        raise ValueError("The original app process has exited") from None
    request_id = uuid4().hex
    directory = status_file.parent
    write_json(directory / "DeviceLoomRefreshRequest.json", {"id": request_id, "session": session, "files": files,
                                                             "invalidate": invalidate})
    reply = directory / "DeviceLoomRefreshReply.json"

    async def result():
        while True:
            value = read_json(reply)
            if value.get("id") == request_id and value.get("session") == session and value.get("pid") == pid:
                return value["files"]
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                raise ValueError("The app process exited during refresh") from None
            await asyncio.sleep(.06)

    try:
        return await asyncio.wait_for(result(), min(60, max(25, len(files) * 6 + 6)))
    except TimeoutError:
        raise ValueError("The app did not acknowledge the refresh request") from None


async def rebuild_with_make(run, device, state, baseline):
    """Reuse an explicitly registered project's existing make build/install contract."""
    from native_debug import debug_library, launch_native_debug

    recipe = state["custom"]
    project = Path(state["project"])
    derived = Path(recipe["derived"])
    config = Path(recipe["xcconfig"])
    record = Run("build", state["scheme"], device)
    log = record.path / "make.log"
    xcode_log = record.path / "xcodebuild.log"
    record.data["artifacts"].update(log=log.name, xcode_log=xcode_log.name)
    arguments = [f"SIM_UDID={target_id(device)}", "CONFIGURATION=Debug", f"DERIVED_DATA_PATH={derived}",
                 f"APP_SCHEME={state['scheme']}"]
    try:
        await logged_command(["make", "build", *arguments, f"BUILD_LOG={xcode_log}"], log,
                             cwd=project.parent, env={"XCODE_XCCONFIG_FILE": str(config)})
        built = derived / "Build/Products/Debug-iphonesimulator" / recipe["app"]
        bundle = plistlib.loads((built / "Info.plist").read_bytes())["CFBundleIdentifier"]
        await logged_command(["make", "install", *arguments, "SKIP_BUILD=1",
                              f"BUILD_LOG={record.path / 'install.log'}"], log, cwd=project.parent)
        activity = max((derived / "Logs/Build").glob("*.xcactivitylog"), key=lambda path: path.stat().st_mtime_ns)
        plugin = await debug_library(run, root().parent, record.path / "native-debug-build.log")
        launch = await launch_native_debug(run, device, bundle, project.parent, plugin, activity)
        await asyncio.to_thread(remember, device, project, state["scheme"], state.get("native_reload"),
                                launch, previous=baseline, custom=recipe)
    except Exception as error:
        record.finish("failed", str(error))
        raise
    record.finish("passed")
    return {"id": record.data["id"], "native_reload": launch}


async def launch_with_make(run, device, project, scheme, app_name):
    from xcode import project_arguments

    arguments = project_arguments(project, scheme, device)
    project_path = Path(arguments[1])
    if not any((project_path.parent / name).is_file() for name in ("Makefile", "makefile", "GNUmakefile")):
        raise ValueError("The selected Xcode project has no adjacent Makefile")
    if Path(app_name).name != app_name or not app_name.endswith(".app"):
        raise ValueError("Provide the Make build product name, for example IMWE.app")
    cache_key = hashlib.sha256(repr(arguments).encode()).hexdigest()[:24]
    directory = root().parent / "DerivedData" / ("make-" + cache_key)
    directory.mkdir(parents=True, exist_ok=True)
    flags = directory / "DeviceLoomNativeDebug.xcconfig"
    flags.write_text("EMIT_FRONTEND_COMMAND_LINES = YES\nCOMPILATION_CACHE_ENABLE_CACHING = NO\n"
                     "OTHER_LDFLAGS[sdk=iphonesimulator*] = $(inherited) -Xlinker -interposable\n")
    state = {"project": str(project_path), "scheme": scheme, "custom": {
        "derived": str(directory), "app": app_name, "xcconfig": str(flags)
    }}
    sources = await asyncio.to_thread(snapshot, project_path.parent)
    return await rebuild_with_make(run, device, state, sources)


async def current_ui(run, device):
    data = await run("sim-use", "ui", "--device", target_id(device), "--json", "--no-raw", timeout=8)
    return json.loads(data)["data"]


def ui_element(data, identifier):
    return next((entry for entry in data["entries"] if entry.get("uniqueId") == identifier), None)


def preserved_element(before, after):
    if before is None or after is None:
        return False
    keys = ("label", "value", "role")
    if any(before.get(key) != after.get(key) for key in keys):
        return False
    old, new = before.get("frame") or {}, after.get("frame") or {}
    return all(k in old and k in new and abs(old[k] - new[k]) <= 2 for k in ("x", "y"))


async def verify_refresh(run, device, *, expect, appear, disappear, preserve, before, bundle):
    delay = 0.18
    for attempt in range(4):
        try:
            data = await current_ui(run, device)
            outline = data.get("outline", "")
            checks = {"target_app_visible": data.get("appPackage") == bundle} if bundle else {}
            if expect:
                checks["expected_text"] = expect in outline
            if appear:
                checks["appeared"] = ui_element(data, appear) is not None
            if disappear:
                checks["disappeared"] = ui_element(data, disappear) is None
            if preserve:
                checks["preserved"] = preserved_element(before, ui_element(data, preserve))
            result = {"matched": all(checks.values()), "checks": checks, "outline": outline}
        except (OSError, ValueError, TimeoutError, KeyError) as error:
            result = {"matched": False, "error": str(error) or "UI read timed out"}
        if result["matched"] or attempt == 3:
            return result
        await asyncio.sleep(delay)
        delay *= 2


async def refresh(run, device, *, expect=None, rebuild=True, appear=None, disappear=None, preserve=None, invalidate=None):
    from xcode import perform

    started = time.monotonic()
    path = state_path(device)
    state = read_json(path)
    if not state:
        return {"mode": "setup", "reason": "Build and launch an Xcode project on this simulator first"}
    project, scheme = state["project"], state["scheme"]
    project_root = Path(project).parent
    current = await asyncio.to_thread(snapshot, project_root, state["files"])
    edited, structural = changes(state["files"], current, state.get("built_writes"))
    launch = state.get("launch") or {}
    result = {"mode": "needs_build", "files": sorted([*edited, *structural])}
    should_verify = any((expect, appear, disappear, preserve))
    if invalidate and not re.fullmatch(r"[A-Za-z0-9_.:-]{1,128}", invalidate):
        raise ValueError("Specify an in-app layout notification name of up to 128 characters")
    notification = state.get("invalidate") if invalidate is None else invalidate or None
    if appear and appear == disappear:
        raise ValueError("The same element cannot be expected to appear and disappear")
    before = ui_element(await current_ui(run, device), preserve) if preserve else None
    if preserve and before is None:
        raise ValueError(f"Cannot find the element to preserve: {preserve}")
    if state.get("custom"):
        result["custom_build"] = True
    if structural or len(edited) > 12:
        result["reason"] = "The changed files require a build"
    elif launch.get("protocol") not in {2, 3}:
        result["reason"] = "The app must be started with the current Debug refresh runtime"
    else:
        try:
            files = {str(project_root / name): digest for name, digest in edited.items()}
            states = await request_refresh(launch, files, notification)
            if all(states.get(name) == "applied" for name in files):
                result.update(mode="hot_reload" if edited else "layout_refresh", pid=launch["pid"])
            elif "superseded" in states.values():
                return {**result, "mode": "superseded", "status": "failed" if should_verify else "superseded",
                        "reason": "Source was saved again during this refresh",
                        "duration_ms": round((time.monotonic() - started) * 1000)}
            else:
                result["reason"] = "At least one source file could not be patched"
        except (OSError, ValueError) as error:
            result["reason"] = str(error)
    verification = dict(expect=expect, appear=appear, disappear=disappear, preserve=preserve, before=before,
                        bundle=launch.get("bundle_id"))
    if should_verify and result["mode"] in {"hot_reload", "layout_refresh"}:
        result["verification"] = await verify_refresh(run, device, **verification)
        if not result["verification"]["matched"] and rebuild and state.get("custom") is not True:
            result.update(mode="needs_build", reason="The current view did not match after refreshing")

    if result["mode"] == "needs_build" and rebuild and state.get("custom") is not True:
        if state.get("custom"):
            built = await rebuild_with_make(run, device, state, current)
        else:
            built = await perform(run, project, scheme, device, test=False, native_reload=state.get("native_reload"))
        result.update(mode="incremental_build", build_id=built["id"],
                      pid=(built.get("native_reload") or {}).get("pid"))
        if should_verify:
            verification["bundle"] = (built.get("native_reload") or {}).get("bundle_id") or verification["bundle"]
            result["verification"] = await verify_refresh(run, device, **verification)
    elif result["mode"] in {"hot_reload", "layout_refresh"}:
        state["files"] = current
        state["invalidate"] = notification
        write_json(path, state)
    result["duration_ms"] = round((time.monotonic() - started) * 1000)
    if should_verify:
        result["status"] = "passed" if result.get("verification", {}).get("matched") else "failed"
    return result
