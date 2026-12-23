"""Share an on-demand native preview between viewers and keep only the newest frame."""
import asyncio
import contextlib
import os
from pathlib import Path

from devices import device_kind, target_id

PROJECT = Path(__file__).resolve().parents[1]
PREVIEW = PROJECT / "build/dashboard/preview"
PANELS = PREVIEW.with_name("panels")
SCRCPY = PROJECT / "src/vendor/scrcpy/scrcpy-server-v5.0.1"
if PROJECT.name == "Runtime":
    SCRCPY = PROJECT.parent / SCRCPY.name
MAX_FRAME = 4 * 1024 * 1024


def command(device):
    if not os.access(PREVIEW, os.X_OK):
        return None
    kind = device_kind(device)
    if kind == "simulator" and os.access(PANELS, os.X_OK):
        return (PREVIEW, "ios", target_id(device), PANELS)
    if kind == "android" and SCRCPY.is_file():
        return (PREVIEW, "android", target_id(device), SCRCPY)
    return None


async def stop(process):
    if process.returncode is None:
        with contextlib.suppress(ProcessLookupError):
            process.terminate()
    try:
        await asyncio.wait_for(process.communicate(), 4)
    except asyncio.TimeoutError:
        with contextlib.suppress(ProcessLookupError):
            process.kill()
        await process.communicate()


class Source:
    def __init__(self, args):
        self.args = args
        self.latest = None
        self.changed = asyncio.Event()
        self.viewers = 0
        self.task = asyncio.create_task(self.read())

    async def read(self):
        process = None
        try:
            process = await asyncio.create_subprocess_exec(*self.args, stdin=asyncio.subprocess.DEVNULL,
                                                           stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
            while True:
                header = await process.stdout.readexactly(4)
                size = int.from_bytes(header, "big")
                if not 0 < size <= MAX_FRAME:
                    break
                self.latest = header + await process.stdout.readexactly(size)
                self.changed.set()
                self.changed = asyncio.Event()
        except (asyncio.IncompleteReadError, OSError):
            pass
        finally:
            self.latest = None
            self.changed.set()
            if process is not None:
                await stop(process)

    async def frames(self, active):
        previous = None
        while active():
            if self.latest is previous:
                try:
                    await asyncio.wait_for(self.changed.wait(), 1)
                except asyncio.TimeoutError:
                    # Keep still screens cheap, but detect disconnected clients promptly.
                    yield bytes(4)
                    continue
            if self.latest is None or not active():
                return
            previous = self.latest
            yield previous


class PreviewHub:
    def __init__(self):
        self.sources = {}
        self.last_issue = None
        self.postures = {}
        self.render_slots = asyncio.Semaphore(2)

    async def stream(self, device, args, active):
        source = self.sources.get(device)
        if source is None:
            source = self.sources[device] = Source(args)
        source.viewers += 1
        try:
            async for frame in source.frames(active):
                yield frame
        finally:
            source.viewers -= 1
            if not source.viewers and self.sources.pop(device, None) is source:
                source.task.cancel()
                # Starlette cancels the response task when the browser leaves.
                await asyncio.shield(asyncio.gather(source.task, return_exceptions=True))

    async def close(self):
        tasks = [s.task for s in self.sources.values()]
        self.sources.clear()
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)


class SimulatorHIDTimeout(ValueError):
    """A live Duo panel was detected but the simulator HID service did not respond."""


class LiveInput:
    """One persistent channel per claimed device, owned by its MCP process."""
    def __init__(self):
        self.channels = {}

    async def release(self, device):
        process = self.channels.pop(device, None)
        if process:
            await stop(process)

    async def prepare(self, device):
        args = command(device)
        if not args:
            return None
        process = self.channels.get(device)
        if not process or process.returncode is not None:
            try:
                mode = "tap" if args[1] == "ios" else "android-tap"
                process = await asyncio.create_subprocess_exec(args[0], mode, *args[2:],
                    stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
            except OSError:
                return None
            self.channels[device] = process
        return process

    async def tap(self, device, x, y, *geometry):
        return await self.send(device, x, y, *geometry)

    async def send(self, device, *fields):
        process = self.channels.get(device)
        if process is None or process.returncode is not None:
            return False
        try:
            line = " ".join(map(str, fields))
            process.stdin.write((line + "\n").encode("ascii"))
            await process.stdin.drain()
            checking = fields == ("ready",)
            result = await asyncio.wait_for(process.stdout.readline(), 5.5 if checking else 4)
            if checking and result == b"hid-timeout\n":
                raise SimulatorHIDTimeout("触控通道未就绪，请重试接管。")
            if result == b"unavailable\n":
                return False  # The helper explicitly reported that it sent no touch.
            if result != b"ok\n":
                raise ValueError("Device did not confirm the tap")
            return True
        except BaseException:
            # An interrupted delivery is ambiguous. Never send the same tap twice.
            await self.release(device)
            raise
