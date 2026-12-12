"""Build and launch the workspace's native reload plugin for an iOS Simulator."""
import asyncio
from contextlib import asynccontextmanager
import hashlib
import platform
import re
from pathlib import Path
import time
from uuid import uuid4

from device_backend import app_id
from devices import device_kind, target_id
from swiftui_reload import read_json, slot_lock
from workflow_runners import logged_command


PACKAGE = Path(__file__).resolve().parents[1] / "scripts/native-debug"
PATCHES = {
    "DLKit": PACKAGE / "patches/dlkit-readable-symbol-tables.patch",
    "InjectionLite": PACKAGE / "patches/injectionlite-refresh.patch",
}


async def debug_library(run, cache_root, log):
    toolchain = await run("xcrun", "xcodebuild", "-version")
    developer = await run("xcrun", "--sdk", "iphonesimulator", "--show-sdk-path")
    arch = platform.machine()
    digest = hashlib.sha256(toolchain + developer + arch.encode())
    inputs = [PACKAGE / "Package.swift", PACKAGE / "Package.resolved"]
    inputs += sorted(path for path in (PACKAGE / "Sources").rglob("*") if path.is_file())
    for path in [*inputs, *PATCHES.values()]:
        digest.update(str(path.relative_to(PACKAGE)).encode() + b"\0" + path.read_bytes())
    build = cache_root / "DeviceLoomNativeDebug" / digest.hexdigest()[:24]
    build.mkdir(parents=True, exist_ok=True)
    library = build / "Build/Products/Debug-iphonesimulator/PackageFrameworks/DeviceLoomDebug.framework/DeviceLoomDebug"
    ready = build / "ready"
    async with plugin_build_lock(build):
        if ready.is_file() and library.is_file():
            log.write_text(f"Reusing the native Debug plugin at {library}\n")
        else:
            package = build / "PackageSource"
            for source in inputs:
                destination = package / source.relative_to(PACKAGE)
                destination.parent.mkdir(parents=True, exist_ok=True)
                destination.write_bytes(source.read_bytes())
            command = ["xcrun", "xcodebuild", "-scheme", "DeviceLoomDebug", "-configuration", "Debug",
                       "-destination", "generic/platform=iOS Simulator", "-derivedDataPath", build,
                       "-onlyUsePackageVersionsFromResolvedFile", f"ARCHS={arch}", "ONLY_ACTIVE_ARCH=YES"]
            await logged_command([*command, "-resolvePackageDependencies"], log, cwd=package, timeout=600)
            for name, patch in PATCHES.items():
                checkout = build / "SourcePackages/checkouts" / name
                try:
                    await run("git", "-C", checkout, "apply", "--reverse", "--check", patch)
                except (ValueError, OSError):
                    await logged_command(["git", "apply", patch], log, cwd=checkout, timeout=30)
            await logged_command([*command, "-disableAutomaticPackageResolution", "build"],
                                 log, cwd=package, timeout=600)
            if not library.is_file():
                raise ValueError(f"The native reload plugin was not built. See {log}")
            ready.touch()
    return library


@asynccontextmanager
async def plugin_build_lock(build):
    deadline = time.monotonic() + 600
    while True:
        try:
            lock = slot_lock(build / "build.lock", "Another process is building the native reload plugin")
        except ValueError:
            if time.monotonic() >= deadline:
                raise
            await asyncio.sleep(0.25)
            continue
        break
    with lock:
        yield


async def launch_native_debug(run, device, bundle, project_root, library, build_log):
    if device_kind(device) != "simulator":
        raise ValueError("The native hot reload plugin supports local iOS Debug simulators")
    if "," in str(project_root) or ":" in str(library):
        raise ValueError("Native hot reload requires a project path without commas and a plugin path without colons")
    target, bundle = target_id(device), app_id(bundle)
    base = ["xcrun", "simctl"]
    container = Path((await run(*base, "get_app_container", target, bundle, "data")).decode().strip()).resolve()
    caches = container / "Library/Caches"
    caches.mkdir(parents=True, exist_ok=True)
    nonce = uuid4().hex
    log = caches / "DeviceLoomNativeDebug.log"
    errors = caches / "DeviceLoomNativeDebug.stderr.log"
    reply = caches / "DeviceLoomNativeDebug.json"
    raw = await run(*base, "launch", "--terminate-running-process", f"--stdout={log}", f"--stderr={errors}",
                    target, bundle, "-HotReloadingBuildLogsDir", str(build_log), env={
                        "SIMCTL_CHILD_DYLD_INSERT_LIBRARIES": str(library),
                        "SIMCTL_CHILD_DEVICELOOM_NATIVE_DEBUG": nonce,
                        "SIMCTL_CHILD_INJECTION_DIRECTORIES": str(project_root),
                        "SIMCTL_CHILD_INJECTION_NOGENERICS": "1",
                        "SIMCTL_CHILD_INJECTION_NOKEYPATHS": "1",
                    })
    match = re.search(rf"^{re.escape(bundle)}: (\d+)$", raw.decode(errors="replace"), re.MULTILINE)
    if not match:
        raise ValueError("Simulator did not report the launched app PID")
    pid = int(match[1])
    for _ in range(75):
        status = read_json(reply)
        if status.get("session") == nonce and status.get("pid") == pid and status.get("stage") in {"ready", "applied"}:
            return {"pid": pid, "session": nonce, "bundle_id": bundle, "log": str(log), "errors": str(errors),
                    "status_file": str(reply), "protocol": status.get("protocol", 1)}
        await asyncio.sleep(0.1)
    raise ValueError(f"The app did not acknowledge the native Debug plugin. See {errors}")
