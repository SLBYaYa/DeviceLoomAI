"""Device navigation, development fixtures, recording, and bounded log snapshots."""
import json
import shlex
import xml.etree.ElementTree as ET
from typing import Literal
from urllib.parse import urlsplit
from pathlib import Path
from tempfile import TemporaryDirectory

from device_backend import adb, app_id
from devices import canonical_device, device_kind, target_id
from performance import metrics
import video_diagnostics
from workflow_input import open_ios_app_switcher


def register(mcp, leases, queues, run, iphone, recordings, live_input=None):
    @mcp.tool()
    async def start_device_metrics(device: str, package: str | None = None, seconds: int = 10,
                                   interval_seconds: float = 1.0) -> dict:
        """Start bounded battery sampling. Supply an Android package to capture its new HWUI frame timings and FPS."""
        async with queues[canonical_device(device)]:
            return await metrics.start(leases.require(device), package, seconds, interval_seconds, run, iphone)

    @mcp.tool()
    async def device_metrics_status(device: str) -> dict:
        """Read the current metrics job or its completed timing, battery and artifact summary."""
        async with queues[canonical_device(device)]:
            return metrics.status(leases.require(device))

    @mcp.tool()
    async def stop_device_metrics(device: str) -> dict:
        """Finish a sampling window early and write frame and battery data to the run."""
        async with queues[canonical_device(device)]:
            job = await metrics.stop(leases.require(device))
            if job is None:
                raise ValueError("No metrics capture for this device")
            return job

    @mcp.tool()
    async def analyze_recording(path: str, start_seconds: float = 0, duration_seconds: float = 180,
                                threshold_percent: float = 0.35, marker_seconds: float | None = None) -> dict:
        """Measure adjacent frame differences and PTS deltas. Optional marker uses the recording's own time base."""
        return await video_diagnostics.analyze(run, path, start_seconds, duration_seconds, threshold_percent, marker_seconds)

    @mcp.tool()
    async def recording_frame(path: str, frame: int, start_seconds: float = 0):
        """Extract an exact PNG by decoded frame index, relative to the analysis segment start."""
        from mcp.server.fastmcp import Image
        return Image(data=await video_diagnostics.snapshot(run, path, frame, start_seconds), format="png")

    @mcp.tool()
    async def record_screen(device: str, seconds: int = 15) -> dict:
        """Start a bounded screen recording and return immediately. Continue interacting during capture."""
        async with queues[canonical_device(device)]:
            return await recordings.start(leases.require(device), seconds)

    @mcp.tool()
    async def recording_status(device: str) -> dict:
        """Read capture status and the output file path."""
        async with queues[canonical_device(device)]:
            return recordings.status(leases.require(device))

    @mcp.tool()
    async def stop_recording(device: str) -> dict:
        """Stop early, flush the video and return its output file path."""
        async with queues[canonical_device(device)]:
            return await recordings.stop(leases.require(device))

    @mcp.tool()
    async def press_button(device: str, button: Literal["home", "back", "recents"] = "home") -> str:
        """Press Home on iOS or Android, Back on Android, or Recents on iOS Simulator and Android."""
        async with queues[canonical_device(device)]:
            canonical = leases.require(device)
            target, kind = target_id(canonical), device_kind(canonical)
            if live_input and button in ("home", "back", "recents") and await live_input.send(canonical, button):
                return canonical
            if kind == "android":
                await run(adb(), "-s", target, "shell", "input", "keyevent",
                          {"home": "KEYCODE_HOME", "back": "KEYCODE_BACK", "recents": "KEYCODE_APP_SWITCH"}[button])
            elif kind == "simulator" and button == "recents":
                await open_ios_app_switcher(run, canonical)
            elif button != "home":
                raise ValueError("On iOS use home")
            elif kind == "iphone":
                await iphone.mobile(canonical, "pressButton", {"name": "home"})
            else:
                await run("sim-use", "button", "home", "--device", target)
            return canonical

    @mcp.tool()
    async def open_url(device: str, url: str) -> str:
        """Open a web URL or application deep link on the claimed device."""
        if not urlsplit(url).scheme or any(ord(c) < 32 for c in url):
            raise ValueError("Supply an absolute URL with a scheme")
        async with queues[canonical_device(device)]:
            canonical = leases.require(device)
            target, kind = target_id(canonical), device_kind(canonical)
            if kind == "android":
                result = await run(adb(), "-s", target, "shell", "am", "start", "-a",
                                   "android.intent.action.VIEW", "-d", shlex.quote(url))
            elif kind == "simulator":
                result = await run("xcrun", "simctl", "openurl", target, url)
            else:
                result = await run("xcrun", "devicectl", "device", "process", "openURL", "--device", target, url)
            return f"{canonical}\n{result.decode(errors='replace')}"

    @mcp.tool()
    async def read_logs(device: str, lines: int = 100) -> str:
        """Read recent simulator unified logs (last 5s), Android logcat, or iPhone Appium syslog."""
        if not 1 <= lines <= 1000:
            raise ValueError("Choose 1 to 1000 log lines")
        async with queues[canonical_device(device)]:
            canonical = leases.require(device)
            target, kind = target_id(canonical), device_kind(canonical)
            if kind == "android":
                data = await run(adb(), "-s", target, "logcat", "-d", "-t", str(lines))
            elif kind == "simulator":
                data = await run("xcrun", "simctl", "spawn", target, "log", "show", "--last", "5s", "--style", "compact")
            else:
                entries = await iphone.command(canonical, "POST", "/se/log", {"type": "syslog"})
                data = "\n".join(str(e.get("message", "")) for e in entries[-lines:]).encode()
            return "\n".join(data.decode(errors="replace").splitlines()[-lines:])

    @mcp.tool()
    async def set_appearance(device: str, appearance: Literal["light", "dark"]) -> str:
        """Select a light/dark interface on an iOS simulator, Android device or connected iPhone."""
        async with queues[canonical_device(device)]:
            canonical = leases.require(device)
            target, kind = target_id(canonical), device_kind(canonical)
            if kind == "simulator":
                await run("xcrun", "simctl", "ui", target, "appearance", appearance)
            elif kind == "android":
                await run(adb(), "-s", target, "shell", "cmd", "uimode", "night", "yes" if appearance == "dark" else "no")
            else:
                await iphone.mobile(canonical, "setAppearance", {"style": appearance})
            return canonical

    @mcp.tool()
    async def set_location(device: str, latitude: float, longitude: float) -> str:
        """Simulate a location on an iOS development target or Android emulator."""
        if not -90 <= latitude <= 90 or not -180 <= longitude <= 180:
            raise ValueError("Invalid geographic coordinates")
        async with queues[canonical_device(device)]:
            canonical = leases.require(device)
            target, kind = target_id(canonical), device_kind(canonical)
            if kind == "android":
                if not target.startswith("emulator-"):
                    raise ValueError("Android location simulation requires an emulator")
                result = await run(adb(), "-s", target, "emu", "geo", "fix", str(longitude), str(latitude))
                if b"KO:" in result:
                    raise ValueError(result.decode(errors="replace"))
            elif kind == "simulator":
                await run("xcrun", "simctl", "location", target, "set", f"{latitude},{longitude}")
            else:
                await run("xcrun", "devicectl", "device", "simulate", "location", "coordinate", "--device", target,
                          "--latitude", str(latitude), "--longitude", str(longitude))
            return canonical

    @mcp.tool()
    async def clear_location(device: str) -> str:
        """End location simulation on iOS."""
        async with queues[canonical_device(device)]:
            canonical = leases.require(device)
            kind, target = device_kind(canonical), target_id(canonical)
            if kind == "iphone":
                await run("xcrun", "devicectl", "device", "simulate", "location", "clear", "--device", target)
            elif kind == "simulator":
                await run("xcrun", "simctl", "location", target, "clear")
            else:
                raise ValueError("Android emulator geo fix sets a coordinate and has no clear operation")
            return canonical

    @mcp.tool()
    async def simulate_biometric(device: str, success: bool) -> str:
        """Simulate an enrolled biometric response on a development iOS simulator (recent Xcode)."""
        async with queues[canonical_device(device)]:
            canonical = leases.require(device)
            if device_kind(canonical) != "simulator":
                raise ValueError("Select an iOS simulator with biometrics enabled")
            await run("xcrun", "devicectl", "device", "simulate", "biometrics", "--device", canonical,
                      "--success" if success else "--failure")
            return canonical

    @mcp.tool()
    async def simulate_push(device: str, bundle_id: str, payload: dict) -> str:
        """Deliver an APNs fixture to the bundle in a claimed iOS simulator."""
        async with queues[canonical_device(device)]:
            canonical = leases.require(device)
            if device_kind(canonical) != "simulator":
                raise ValueError("Push fixtures require an iOS simulator")
            with TemporaryDirectory() as tmp:
                path = Path(tmp) / "payload.apns"
                path.write_text(json.dumps(payload))
                await run("xcrun", "simctl", "push", canonical, app_id(bundle_id), str(path))
            return canonical

    @mcp.tool()
    async def android_performance(device: str, package: str) -> dict:
        """Return Android's memory report and latest CPU snapshot rows for the selected package."""
        import re
        async with queues[canonical_device(device)]:
            canonical = leases.require(device)
            if device_kind(canonical) != "android":
                raise ValueError("Choose an Android target")
            package = app_id(package)
            client = [adb(), "-s", target_id(canonical), "shell", "dumpsys"]
            memory = (await run(*client, "meminfo", package)).decode(errors="replace")
            if "No process found" in memory:
                raise ValueError("The requested package is not running")
            cpu = (await run(*client, "cpuinfo")).decode(errors="replace")
            process = re.compile(r"/" + re.escape(package) + r"(?=[:\s])")
            return {"device": canonical, "package": package, "memory": memory,
                    "cpu": [line.strip() for line in cpu.splitlines() if process.search(line)]}

    @mcp.tool()
    async def profile_ios_process(device: str, pid: int, metric: Literal["cpu","allocations","frames","power"], seconds: int = 5) -> dict:
        """Capture a bounded Instruments trace of a specific process on an iOS development target."""
        from run_records import Run
        if not 1 <= seconds <= 30 or pid <= 0:
            raise ValueError("Choose a process ID > 0 and a duration between 1 and 30 seconds")
        async with queues[canonical_device(device)]:
            canonical = leases.require(device)
            if device_kind(canonical) == "android":
                raise ValueError("Select an iOS target")
            if metric in {"frames", "power"} and device_kind(canonical) == "simulator":
                raise ValueError("These Instruments templates need a supported physical iOS device; this simulator exposes no hardware graphics or power source")
            template = {"cpu": "Time Profiler", "allocations": "Allocations",
                        "frames": "Animation Hitches", "power": "Power Profiler"}[metric]
            record = Run("profile", metric, canonical)
            output = record.path / "Profile.trace"
            tables = {}
            try:
                message = await run("xcrun", "xctrace", "record", "--no-prompt", "--device", target_id(canonical),
                                    "--attach", str(pid), "--template", template, "--time-limit",
                                    f"{seconds}s", "--output", str(output), timeout=seconds+100)
                if b"[Error]" in message or b"Recording failed with errors" in message:
                    raise ValueError(message.decode(errors="replace").strip())
                if not output.exists():
                    raise ValueError("Instruments did not produce the requested trace")
                if metric in {"frames", "power"}:
                    toc = record.path / "tables.xml"
                    await run("xcrun", "xctrace", "export", "--input", str(output), "--toc", "--output", str(toc))
                    names = {node.attrib["schema"] for node in ET.parse(toc).iter("table") if "schema" in node.attrib}
                    tables = {"table_catalog": str(toc), "trace_table_schemas": sorted(names)}
                    record.data["artifacts"]["tables"] = toc.name
            except BaseException as exc:
                record.finish("failed", str(exc) or "Capture interrupted")
                raise
            record.data["artifacts"]["trace"] = output.name
            record.finish("passed")
            return {"id": record.path.name, "device": canonical, "pid": pid, "metric": metric, "trace": str(output), **tables}
