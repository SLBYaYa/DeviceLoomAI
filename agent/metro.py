"""Own one loopback Metro/Expo development server per claimed target."""
import asyncio
from http.client import HTTPConnection, HTTPException
import os
from pathlib import Path
import signal
import socket

from devices import device_kind, target_id
from device_backend import adb
from run_records import Run


def process_options():
    return {"start_new_session": True} if os.name == "posix" else {}


async def terminate(proc):
    if proc.returncode is not None:
        return
    def send(sig):
        if os.name == "posix":
            try:
                os.killpg(proc.pid, sig)
                return
            except ProcessLookupError:
                return
            except PermissionError:
                # Darwin may reject group signalling while a detached child finishes exiting.
                pass
        try:
            if sig == signal.SIGTERM:
                proc.terminate()
            else:
                proc.kill()
        except ProcessLookupError:
            pass
    send(signal.SIGTERM)
    try:
        await asyncio.wait_for(proc.wait(), 5)
    except asyncio.TimeoutError:
        send(getattr(signal, "SIGKILL", signal.SIGTERM))
        await proc.wait()


async def ready(port):
    def check():
        conn = HTTPConnection("127.0.0.1", port, timeout=1)
        try:
            conn.request("GET", "/status")
            response = conn.getresponse()
            return response.status == 200 and response.read(128).strip() == b"packager-status:running"
        except (OSError, HTTPException):
            return False
        finally:
            conn.close()
    return await asyncio.to_thread(check)


class MetroSessions:
    def __init__(self):
        self.active = {}

    async def stop(self, device):
        session = self.active.pop(device, None)
        if not session:
            return None
        process, record, cleanup = session
        exited = process.returncode
        try:
            await terminate(process)
        finally:
            if cleanup:
                try:
                    await cleanup()
                except (ValueError, OSError, TimeoutError) as error:
                    record.data["reverse_cleanup_error"] = str(error)
            record.finish("failed" if exited else "passed", f"Server exited {exited}" if exited else None)
        return record.result()

    async def start(self, run, device, project, engine, port, reverse):
        if device in self.active:
            if self.active[device][0].returncode is None:
                raise ValueError("Stop the existing dev server for this device first")
            await self.stop(device)
        source = Path(project).expanduser().resolve()
        if engine not in {"expo", "react-native"} or not (source / "package.json").is_file():
            raise ValueError("Use a React Native or Expo project with installed dependencies")
        executable = source / "node_modules/.bin" / (engine + (".cmd" if os.name == "nt" else ""))
        if not executable.is_file():
            raise ValueError(f"Install the project's {engine} CLI dependency")
        if not 0 <= port <= 65535:
            raise ValueError("Invalid port")
        kind = device_kind(device)
        if reverse and kind != "android":
            raise ValueError("ADB reverse requires Android")
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", port))
            port = probe.getsockname()[1]
        args = [executable, "start", "--port", str(port)]
        args += ["--localhost"] if engine == "expo" else ["--host", "127.0.0.1"]
        record = Run("metro", source.name, device)
        record.data["artifacts"]["log"] = "metro.log"
        record.data.update(engine=engine, port=port, project=str(source))
        record.save()
        cleanup = None
        process = None
        try:
            with (record.path / "metro.log").open("wb") as stream:
                process = await asyncio.create_subprocess_exec(*args, cwd=source,
                    env={**os.environ, "CI": "1", "REACT_NATIVE_PACKAGER_HOSTNAME": "127.0.0.1"},
                    stdin=asyncio.subprocess.DEVNULL, stdout=stream, stderr=asyncio.subprocess.STDOUT, **process_options())
            async def wait():
                while process.returncode is None:
                    if await ready(port):
                        return
                    await asyncio.sleep(.2)
                raise ValueError(f"Dev server exited {process.returncode}")
            await asyncio.wait_for(wait(), timeout=75)
            if reverse:
                mapping = "tcp:" + str(port)
                binary, serial = adb(), target_id(device)
                await run(binary, "-s", serial, "reverse", "--no-rebind", mapping, mapping)
                async def cleanup():
                    await run(binary, "-s", serial, "reverse", "--remove", mapping)
            self.active[device] = (process, record, cleanup)
            return record.result()
        except BaseException as error:
            if process:
                await terminate(process)
            record.finish("cancelled" if isinstance(error, asyncio.CancelledError) else "failed",
                          str(error) or type(error).__name__)
            raise

sessions = MetroSessions()
