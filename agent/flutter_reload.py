"""Keep Flutter's daemon attached while its MCP session owns the target."""
import asyncio
import json
import os
from pathlib import Path

from devices import target_id
from run_records import Run
from metro import process_options, terminate


class FlutterDaemon:
    def __init__(self, proc, log, project):
        self.proc = proc
        self.log = log
        self.project = project
        self.app_id = None
        self.started = asyncio.get_running_loop().create_future()
        self.replies = {}
        self.number = 0
        self.reader = asyncio.create_task(self._read())

    async def _read(self):
        try:
            while raw := await self.proc.stdout.readline():
                try:
                    events = json.loads(raw)
                except (ValueError, UnicodeDecodeError):
                    events = []
                if not isinstance(events, list):
                    events = []
                # Run artifacts only describe this app; discovery notifications include unrelated phones.
                hidden = {"app.debugPort", "device.added", "device.removed", "device.changed"}
                if not any(e.get("event") in hidden for e in events):
                    self.log.write(raw)
                    self.log.flush()
                for event in events:
                    if event.get("event") == "app.started" and not self.started.done():
                        self.app_id = event["params"]["appId"]
                        self.started.set_result(self.app_id)
                    reply = self.replies.get(event.get("id"))
                    if reply is not None and not reply.done():
                        if "error" in event:
                            reply.set_exception(ValueError(str(event["error"])))
                        else:
                            reply.set_result(event.get("result"))
        finally:
            for future in [self.started, *self.replies.values()]:
                if not future.done():
                    future.set_exception(ValueError("Flutter exited before confirming the operation"))

    async def request(self, method, **args):
        self.number += 1
        number = self.number
        pending = self.replies[number] = asyncio.get_running_loop().create_future()
        try:
            req = {"id":number, "method":method, "params":{"appId":self.app_id, **args}}
            self.proc.stdin.write((json.dumps([req]) + "\n").encode())
            await self.proc.stdin.drain()
            return await asyncio.wait_for(pending, timeout=120)
        finally:
            self.replies.pop(number, None)
            if not pending.done():
                pending.cancel()

    async def close(self):
        try:
            if self.proc.returncode is None and self.app_id:
                try:
                    await asyncio.wait_for(self.request("app.detach"), 8)
                except (ValueError, OSError, asyncio.TimeoutError):
                    pass
        finally:
            try:
                await terminate(self.proc)
                await self.reader
            finally:
                self.log.close()


class FlutterSessions:
    def __init__(self):
        self.active = {}

    async def stop(self, device):
        daemon = self.active.pop(device, None)
        if daemon is not None:
            await daemon.close()

    async def operation(self, device, project, *, launch=False):
        source = Path(project).expanduser().resolve()
        if not (source / "pubspec.yaml").is_file():
            raise ValueError("Provide a Flutter project with pubspec.yaml")
        daemon = self.active.get(device)
        if daemon is not None and daemon.proc.returncode is not None:
            await self.stop(device)
            daemon = None
        if daemon is not None and (launch or source != daemon.project):
            raise ValueError("Detach the active Flutter session before launching another app")
        record = Run("flutter-run" if launch else "flutter-reload", source.name, device)
        created = daemon is None
        try:
            if created:
                record.data["artifacts"]["log"] = "flutter.log"
                record.save()
                log = (record.path / "flutter.log").open("ab")
                try:
                    proc = await asyncio.create_subprocess_exec(
                        "flutter", "run" if launch else "attach", "--machine", "-d", target_id(device), cwd=source,
                        env={**os.environ, "FLUTTER_SUPPRESS_ANALYTICS":"true"}, **process_options(),
                        stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=log, limit=1024*1024)
                except BaseException:
                    log.close()
                    raise
                daemon = self.active[device] = FlutterDaemon(proc, log, source)
                await asyncio.wait_for(daemon.started, timeout=900 if launch else 120)
            if not launch:
                result = await daemon.request("app.restart", fullRestart=False)
                if not isinstance(result, dict) or result.get("code") != 0:
                    raise ValueError(f"Hot reload failed: {result}")
                record.data["reload"] = result
        except BaseException as error:
            if created:
                await self.stop(device)
            message = str(error) or type(error).__name__
            if isinstance(error, asyncio.CancelledError):
                record.finish("cancelled", "Cancelled")
                raise
            record.finish("failed", message)
            raise ValueError(f"{message}. Run: {record.path}") from error
        record.finish("passed")
        return record.result()


sessions = FlutterSessions()


async def flutter_operation(device, project, *, launch=False):
    return await sessions.operation(device, project, launch=launch)
