"""One bounded asynchronous video capture per leased target."""
import asyncio
import signal
import time

from device_backend import adb, simulator_display_args
from devices import device_kind, target_id
from run_records import Run


async def adb_command(*args, timeout=20):
    process = await asyncio.create_subprocess_exec(*args, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
    try:
        data, _ = await asyncio.wait_for(process.communicate(), timeout)
    finally:
        if process.returncode is None:
            process.kill()
            await process.wait()
    if process.returncode:
        raise ValueError(data.decode(errors="replace").strip())
    return data


class Recordings:
    def __init__(self):
        self.active = {}

    async def start(self, device, seconds):
        if not 1 <= seconds <= 180:
            raise ValueError("Choose a recording duration between 1 and 180 seconds")
        previous = self.active.get(device)
        if previous and not previous["task"].done():
            raise ValueError("A screen recording is already running on this device")
        target, kind = target_id(device), device_kind(device)
        client = [adb(), "-s", target] if kind == "android" else []
        display = await simulator_display_args(device) if kind == "simulator" else []
        record = Run("recording", "Screen recording", device)
        folder = record.path
        video = folder / "screen.mp4"
        if kind == "iphone":
            args = ["xcrun", "devicectl", "device", "capture", "screen-record", "--device", target, "--destination", str(video)]
        elif kind == "simulator":
            args = ["xcrun", "simctl", "io", target, "recordVideo", "--codec=h264", *display, str(video)]
        else:
            # Only our generated token enters device-shell commands. Keep the video on the
            # device until screenrecord has finalized the MP4, including on an early stop.
            remote = "/data/local/tmp/simgrid-" + folder.name
            cmd = f'echo $$ > {remote}.pid && exec screenrecord --time-limit {seconds} {remote}.mp4'
            args = [*client, "shell", cmd]
        log = folder / "recording.log"
        record.data["artifacts"]["log"] = log.name
        try:
            with log.open("wb") as stream:
                process = await asyncio.create_subprocess_exec(*args, stdin=asyncio.subprocess.DEVNULL,
                                                              stdout=stream, stderr=asyncio.subprocess.STDOUT)
        except (OSError, asyncio.CancelledError) as exc:
            record.finish("failed", str(exc) or "Recording interrupted")
            raise
        stop = asyncio.Event()

        async def finish():
            timer = asyncio.create_task(stop.wait())
            finished = asyncio.create_task(process.wait())
            success = False
            try:
                await asyncio.wait([timer, finished], timeout=seconds, return_when=asyncio.FIRST_COMPLETED)
                if process.returncode is None:
                    if kind == "android":
                        # Stop only this capture, even if the shell has recycled the PID.
                        if stop.is_set():
                            script = (f'for i in 1 2 3 4 5 6 7 8 9 10; do '
                                      f'p=$(cat {remote}.pid 2>/dev/null); '
                                      f'if [ -n "$p" ] && tr "\\000" "\\n" < /proc/"$p"/cmdline '
                                      f'| grep -Fxq {remote}.mp4; then kill -INT "$p"; exit; fi; sleep 0.2; done')
                            await adb_command(*client, "shell", script)
                        # At the normal deadline screenrecord finishes by itself.
                    else:
                        process.send_signal(signal.SIGINT)
                    await asyncio.wait_for(asyncio.shield(finished), timeout=25)
                if kind == "android" and process.returncode in (0, 130):
                    await adb_command(*client, "pull", remote + ".mp4", str(video), timeout=120)
                success = process.returncode in (0, -signal.SIGINT, 130) and video.is_file() and video.stat().st_size > 0
            except (OSError, ValueError, asyncio.TimeoutError) as exc:
                with log.open("a") as stream:
                    print(str(exc) or "Recording timed out", file=stream)
            finally:
                if process.returncode is None:
                    process.kill()
                await finished
                if kind == "android":
                    try:
                        await adb_command(*client, "shell", "rm", "-f", remote + ".mp4", remote + ".pid")
                    except (OSError, ValueError, asyncio.TimeoutError):
                        pass
                timer.cancel()
                await asyncio.gather(timer, return_exceptions=True)
            if success:
                record.data["artifacts"]["video"] = video.name
                record.finish("passed")
            else:
                record.finish("failed", "Video capture failed. See recording.log")
            return {"udid": device, "id": folder.name, "status": "finished" if success else "failed",
                    "video": str(video), "log": str(log)}

        task = asyncio.create_task(finish())
        self.active[device] = {"task": task, "stop": stop, "video": str(video), "started": time.monotonic()}
        return self.status(device)

    def status(self, device):
        active = self.active.get(device)
        if not active:
            raise ValueError("No recording has been started on this device")
        if active["task"].done():
            return active["task"].result()
        return {"udid": device, "status": "recording", "video": active["video"],
                "elapsed_seconds": round(time.monotonic() - active["started"], 2)}

    async def stop(self, device):
        if device not in self.active:
            raise ValueError("No recording has been started on this device")
        entry = self.active[device]
        entry["stop"].set()
        return await asyncio.shield(entry["task"])
