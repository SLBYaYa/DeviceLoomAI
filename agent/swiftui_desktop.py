"""Run a single desktop-owned watch on an opted-in simulator component."""
import argparse
import asyncio
from datetime import datetime
import os
import signal
import subprocess
import sys

from devices import canonical_device
from swiftui_reload import SwiftUIWatches, component_source, read_json, reload, slot_host


async def command(*arguments):
    result = await asyncio.to_thread(subprocess.run, arguments, capture_output=True, timeout=5)
    if result.returncode:
        raise ValueError((result.stderr or result.stdout).decode(errors="replace").strip())
    return result.stdout


def write_status(message):
    print(f"{datetime.now():%H:%M:%S}  {message}", flush=True)


async def monitor(args):
    device = canonical_device(args.device)
    key = (device, args.bundle, args.slot)
    paths = [str(path) for path in component_source(args.sources, args.view_type)]
    folder, host = await slot_host(command, *key)
    state_path = folder / "host.json"
    watches = SwiftUIWatches()
    stopped = asyncio.Event()
    for sig in (signal.SIGINT, signal.SIGTERM):
        asyncio.get_running_loop().add_signal_handler(sig, stopped.set)

    async def wait_for_stop():
        while not stopped.is_set() and (args.owner_pid is None or os.getppid() == args.owner_pid):
            await asyncio.sleep(0.1)

    async def apply(_):
        if read_json(state_path).get("session") != host["session"]:
            raise ValueError("调试页面已关闭或 App 已重启")
        return await reload(command, *key, paths, args.view_type, expected_host=host["session"])

    write_status("正在编译 " + args.view_type)
    startup = asyncio.create_task(watches.start(*key, paths, args.view_type, apply, slot_folder=folder, continue_on_error=True))
    stop = asyncio.create_task(wait_for_stop())
    try:
        await asyncio.wait((startup, stop), return_when=asyncio.FIRST_COMPLETED)
        if not startup.done():
            return
        startup.result()
        status, task = watches.active[key]
        previous = None
        while not stop.done():
            if read_json(state_path).get("session") != host["session"]:
                write_status("调试页面已关闭或 App 已重启。打开页面后可启动新的监听。")
                return
            if task.done():
                task.result()
                return
            change = (status["status"], status.get("last_run"), status.get("error"))
            if previous != change:
                previous = change
                if status["status"] == "compiling":
                    write_status("已保存源码，正在编译")
                elif status["status"] == "failed":
                    write_status("更新失败，保留上一版画面。修正后保存即可重试。\n" + status["error"])
                else:
                    write_status(f"已应用 · App PID {status['app_pid']} · {status['duration_ms']} ms")
            await asyncio.sleep(0.1)
    finally:
        for task in (startup, stop):
            if not task.done():
                task.cancel()
        await asyncio.gather(startup, stop, return_exceptions=True)
        await watches.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True)
    parser.add_argument("--bundle", required=True)
    parser.add_argument("--slot", required=True)
    parser.add_argument("--type", dest="view_type", required=True)
    parser.add_argument("--owner-pid", type=int)
    parser.add_argument("sources", nargs="+")
    try:
        asyncio.run(monitor(parser.parse_args()))
    except (OSError, RuntimeError, ValueError, subprocess.TimeoutExpired) as error:
        write_status(str(error))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
