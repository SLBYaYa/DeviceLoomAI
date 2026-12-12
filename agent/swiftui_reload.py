"""Recompile a developer-owned SwiftUI component in an opted-in Debug simulator app."""
import asyncio
import json
import os
from pathlib import Path
import re
import shutil
import sys
from tempfile import TemporaryDirectory
from uuid import UUID, uuid4

from device_backend import app_id
from devices import canonical_device, device_kind, target_id
from run_records import Run
from workflow_runners import logged_command


def read_json(path):
    try:
        value = json.loads(path.read_bytes())
    except (ValueError, FileNotFoundError):
        return {}
    return value if isinstance(value, dict) else {}


async def slot_host(run, device, bundle, slot):
    if sys.platform != "darwin" or device_kind(device) != "simulator":
        raise ValueError("Native SwiftUI component reload requires a local iOS simulator")
    if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}", slot):
        raise ValueError("Invalid SwiftUI slot name")
    target = target_id(device)
    raw = await run("xcrun", "simctl", "get_app_container", target, app_id(bundle), "data")
    container = Path(raw.decode().strip()).resolve(strict=True)
    folder = container / "Library/Caches/SimGridLiveView" / slot
    if folder.resolve() != folder or not folder.is_dir():
        raise ValueError(f"Mount SimGridLiveView(\"{slot}\") in the running Debug simulator app first")
    host = read_json(folder / "host.json")
    if (host.get("protocol") != 1 or host.get("bundle") != bundle or host.get("slot") != slot or
        host.get("arch") not in {"arm64", "x86_64"} or not re.fullmatch(r"\d+(\.\d+){0,2}", str(host.get("os"))) or
        not isinstance(host.get("pid"), int) or not host.get("session")):
        raise ValueError("No compatible live view is mounted in this simulator app")
    UUID(host["session"])
    return folder, host


async def exchange(folder, host, identifier, action):
    with slot_lock(folder / "exchange.lock", "Another update is being applied to this component"):
        return await exchange_locked(folder, host, identifier, action)


def slot_lock(path, busy):
    import fcntl

    descriptor = os.open(path, os.O_RDONLY | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    stream = os.fdopen(descriptor, "rb")
    try:
        fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BaseException as error:
        stream.close()
        if isinstance(error, BlockingIOError):
            raise ValueError(busy) from None
        raise
    return stream


async def exchange_locked(folder, host, identifier, action):
    if read_json(folder / "host.json").get("session") != host["session"]:
        raise ValueError("The view was unmounted or the app restarted")
    request = {"id":identifier, "session":host["session"], "action":action}
    temporary = folder / (identifier + ".request")
    temporary.write_text(json.dumps(request))
    os.replace(temporary, folder / "request.json")
    async def receipt():
        while True:
            if read_json(folder / "host.json").get("session") != host["session"]:
                raise ValueError("The view was unmounted or the app restarted")
            result = read_json(folder / "reply.json")
            if result.get("session") == host["session"] and result.get("id") == identifier:
                if not result.get("ok"):
                    raise ValueError(str(result.get("error") or "The app rejected the component"))
                return {"app_pid":result["pid"], "slot":host["slot"], "action":action}
            await asyncio.sleep(.05)
    try:
        return await asyncio.wait_for(receipt(), 10)
    except asyncio.TimeoutError as error:
        raise ValueError("No response from the opted-in view. Keep the target app running in the foreground.") from error


def component_source(files, view_type):
    if not re.fullmatch(r"[A-Za-z_][A-Za-z_0-9]*(\.[A-Za-z_][A-Za-z_0-9]*)*", view_type):
        raise ValueError("Provide a Swift type name with init(simGrid: [String:Any])")
    if not files:
        raise ValueError("Provide one or more component Swift source files")
    paths = [Path(name).expanduser().resolve(strict=True) for name in files]
    if any(not path.is_file() or path.suffix != ".swift" for path in paths):
        raise ValueError("Components must be Swift source files")
    return paths


async def reload(run, device, bundle, slot, sources, view_type, *, expected_host=None):
    paths = component_source(sources, view_type)
    folder, host = await slot_host(run, device, bundle, slot)
    if expected_host is not None and host["session"] != expected_host:
        raise ValueError("The selected SwiftUI component session has ended")
    record = Run("swiftui-reload", view_type, device)
    record.data["artifacts"]["log"] = "swiftc.log"
    record.save()
    identifier = str(uuid4()).upper()
    library = folder / (identifier + ".dylib")
    try:
        with TemporaryDirectory() as tmp:
            build = Path(tmp)
            entry = build / ("Entry_" + uuid4().hex + ".swift")
            entry.write_text('import SwiftUI\n@_cdecl("simgrid_make_view")\n@MainActor\n'
                             'public func makeView(_ pointer: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {\n'
                             '    let data = Unmanaged<NSDictionary>.fromOpaque(pointer).takeUnretainedValue()\n'
                             f'    let view = AnyView({view_type}(simGrid: data as! [String:Any]))\n'
                             '    return Unmanaged.passRetained(view as AnyObject).toOpaque()\n}\n')
            sdk = (await run("xcrun", "--sdk", "iphonesimulator", "--show-sdk-path")).decode().strip()
            binary = build / library.name
            await logged_command(["xcrun", "--sdk", "iphonesimulator", "swiftc", "-sdk", sdk, "-target",
                                  f"{host['arch']}-apple-ios{host['os']}-simulator", "-emit-library",
                                  "-module-name", "SimGridComponent_" + identifier.replace("-", ""),
                                  "-DDEBUG", "-DSIMGRID_LIVE_PREVIEW", *paths, entry, "-o", binary],
                                 record.path / "swiftc.log", timeout=180)
            await logged_command(["/usr/bin/codesign", "--force", "--sign", "-", binary], record.path / "swiftc.log")
            if read_json(folder / "host.json").get("session") != host["session"]:
                raise ValueError("The view unmounted or the app restarted during compilation")
            shutil.copyfile(binary, library)
            result = await exchange(folder, host, identifier, "reload")
            record.data.update(result)
    except BaseException as error:
        record.finish("cancelled" if isinstance(error, asyncio.CancelledError) else "failed",
                      str(error) or type(error).__name__)
        raise
    finally:
        library.unlink(missing_ok=True)
    record.finish("passed")
    return record.result()


def signature(sources):
    result = []
    for source in sources:
        try:
            stat = Path(source).stat()
            result.append((stat.st_ino, stat.st_size, stat.st_mtime_ns))
        except FileNotFoundError:
            result.append(None)
    return tuple(result)


class SwiftUIWatches:
    def __init__(self):
        self.active = {}

    async def stop(self, key):
        entry = self.active.pop(key, None)
        if entry:
            entry[1].cancel()
            await asyncio.gather(entry[1], return_exceptions=True)

    async def stop_device(self, device):
        for key in list(self.active):
            if key[0] == device:
                await self.stop(key)

    async def close(self):
        for key in list(self.active):
            await self.stop(key)

    async def start(self, device, bundle, slot, sources, view_type, apply, *, slot_folder=None, continue_on_error=False):
        key = (device, bundle, slot)
        if key in self.active:
            raise ValueError("Stop the current watch on this slot before starting another")
        previous = signature(sources)
        lock = slot_lock(slot_folder / "watch.lock", "This component is already being watched") if slot_folder else None
        status = {"bundle":bundle, "slot":slot, "sources":sources, "view_type":view_type,
                  "last_run":None, "app_pid":None, "status":"compiling"}

        async def update(background):
            status.update(status="compiling", error=None)
            try:
                result = await apply(background)
                status.update(status="watching", last_run=result["id"], app_pid=result["app_pid"],
                              duration_ms=result.get("duration_ms"))
            except (ValueError, OSError, TimeoutError) as error:
                if not background and not continue_on_error:
                    raise
                status.update(status="failed", error=str(error))

        async def watch():
            nonlocal previous
            while True:
                await asyncio.sleep(.35)
                current = signature(sources)
                if current == previous:
                    continue
                await asyncio.sleep(.2)
                if signature(sources) != current:
                    continue
                previous = current
                await update(True)
        try:
            await update(False)
            task = asyncio.create_task(watch())
            if lock is not None:
                task.add_done_callback(lambda _: lock.close())
            self.active[key] = (status, task)
        except BaseException:
            if lock is not None:
                lock.close()
            raise
        return dict(status)


watches = SwiftUIWatches()


def register(mcp, leases, queues, run):
    @mcp.tool()
    async def reload_swiftui(device: str, bundle_id: str, slot: str, sources: list[str], view_type: str) -> dict:
        """Compile SwiftUI component sources and update a named SimGridLiveView in a running Debug simulator app. The component accepts init(simGrid: [String:Any])."""
        async with queues[canonical_device(device)]:
            return await reload(run, leases.require(device), bundle_id, slot, sources, view_type)

    @mcp.tool()
    async def reset_swiftui(device: str, bundle_id: str, slot: str) -> dict:
        """Restore the original content of an opted-in SwiftUI slot in the existing app process."""
        async with queues[canonical_device(device)]:
            folder, host = await slot_host(run, leases.require(device), bundle_id, slot)
            return await exchange(folder, host, str(uuid4()).upper(), "reset")

    @mcp.tool()
    async def watch_swiftui(device: str, bundle_id: str, slot: str, sources: list[str], view_type: str) -> dict:
        """Load the SwiftUI component now and recompile on file saves until this watch or device claim ends."""
        canonical = canonical_device(device)
        paths = [str(path) for path in component_source(sources, view_type)]

        async def apply(acquire):
            if acquire:
                async with queues[canonical]:
                    return await reload(run, leases.require(canonical), bundle_id, slot, paths, view_type,
                                        expected_host=host["session"])
            return await reload(run, leases.require(canonical), bundle_id, slot, paths, view_type,
                                expected_host=host["session"])
        async with queues[canonical]:
            leases.require(canonical)
            folder, host = await slot_host(run, canonical, bundle_id, slot)
            return await watches.start(canonical, bundle_id, slot, paths, view_type, apply, slot_folder=folder)

    @mcp.tool()
    async def swiftui_watch_status(device: str) -> list[dict]:
        """List active component watches and their most recent compilation or error for this device."""
        canonical = canonical_device(device)
        async with queues[canonical]:
            leases.require(canonical)
            return [dict(entry[0]) for key, entry in watches.active.items() if key[0] == canonical]

    @mcp.tool()
    async def stop_swiftui_watch(device: str, bundle_id: str, slot: str) -> dict:
        """Stop automatic component recompilation on save; keep the currently displayed component."""
        canonical = canonical_device(device)
        async with queues[canonical]:
            leases.require(canonical)
            await watches.stop((canonical, bundle_id, slot))
            return {"slot":slot, "status":"stopped"}

    return watches.close
