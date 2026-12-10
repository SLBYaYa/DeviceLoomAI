"""Bounded device-side rendering and battery observations; timestamps use a monotonic host clock."""
import asyncio
import csv
import math
import re
import statistics
import time

from device_backend import adb, app_id
from devices import device_kind, target_id
from run_records import Run, write_json


def android_frames(output):
    """Yield completed Android HWUI frames using named columns (platform revisions differ)."""
    uptime = re.search(r"^Uptime:\s+(\d+)", output, re.MULTILINE)
    # The dump header is uptime in milliseconds, frame timestamps are device monotonic nanoseconds.
    # Some emulator GPU drivers return uninitialized completion values for in-flight frames.
    upper_bound = (int(uptime[1])+1000)*10**6 if uptime else 2**63-2
    window = "unknown"
    fields = []
    for line in output.splitlines():
        line = line.strip()
        if line.startswith("Window:"):
            window = line[7:].split(" (visibility=")[0].strip()
            fields = []
        elif line == "---PROFILEDATA---":
            fields = []
        elif line.startswith("Flags,"):
            fields = line.rstrip(",").split(",")
        elif fields and line[:1].isdigit():
            row = dict(zip(fields, line.rstrip(",").split(",")))
            try:
                flags = int(row["Flags"])
                vsync = int(row["IntendedVsync"])
                complete = int(row["FrameCompleted"])
                deadline = int(row.get("FrameDeadline", "0"))
            except (KeyError, ValueError):
                continue
            if flags != 0 or not 0 < vsync <= complete <= upper_bound:
                continue
            yield {"window": window, "vsync_ns": vsync, "completed_ns": complete,
                   "duration_ms": (complete-vsync)/1e6,
                   "missed_deadline": (complete > deadline) if vsync < deadline < 2**63-1 else None}


def frame_report(frames, elapsed):
    groups = {}
    for row in frames:
        groups.setdefault(row["window"], []).append(row)
    results = []
    for window, rows in groups.items():
        times = sorted(row["duration_ms"] for row in rows)
        deadlines = [row["missed_deadline"] for row in rows if row["missed_deadline"] is not None]
        results.append({"window": window, "frames": len(times), "observed_hwui_fps": round(len(times)/elapsed, 2),
                        "median_ms": round(statistics.median(times), 3),
                        "p95_ms": round(times[math.ceil(0.95*len(times))-1], 3), "worst_ms": round(times[-1], 3),
                        "frames_with_deadline": len(deadlines), "missed_deadlines": sum(deadlines) if deadlines else None})
    return sorted(results, key=lambda result: -result["frames"])


BATTERY_QUERY = ("dumpsys battery; echo device_qemu: $(getprop ro.kernel.qemu) $(getprop ro.boot.qemu); "
                 "for k in current_now voltage_now power_now; do "
                 "p=/sys/class/power_supply/battery/$k; "
                 "if v=$(cat \"$p\" 2>/dev/null); then echo \"sys_$k: $v\"; fi; done")


def android_battery(output):
    values = dict((k.strip(),v.strip()) for k, v in (line.split(":",1) for line in output.splitlines() if ":" in line))
    def number(key):
        value = values.get(key, "")
        return int(value) if re.fullmatch(r"-?\d+", value) else None
    level, scale = number("level"), number("scale")
    voltage, current = number("sys_voltage_now"), number("sys_current_now")
    millivolts = voltage/1000 if voltage and voltage > 0 else number("voltage")
    direct = number("sys_power_now")
    watts = abs(direct)/1e6 if direct is not None else (
        abs(current)*millivolts/1e9 if current is not None and millivolts and millivolts > 0 else None)
    temp = number("temperature")
    return {"level_percent": round(100*level/scale,2) if level is not None and scale and scale>0 else None,
            "status": {2:"charging",3:"discharging",4:"not_charging",5:"full"}.get(number("status"),"unknown"),
            "voltage_mv": millivolts, "current_ua": current, "battery_terminal_watts": watts,
            "temperature_c": temp/10 if temp is not None else None, "charge_counter_uah": number("Charge counter"),
            "virtual_device": "1" in values.get("device_qemu", "").split()}


def ios_battery(payload):
    level = payload.get("level")
    return {"level_percent": round(100*level,2) if isinstance(level,(float,int)) and 0<=level<=1 else None,
            "status": {1:"discharging",2:"charging",3:"full"}.get(payload.get("state"), "unknown")}


class DeviceMetrics:
    def __init__(self):
        self.jobs = {}

    async def start(self, canonical, package, seconds, interval, run, driver):
        if not 1 <= seconds <= 120 or not 0.5 <= interval <= 5 or interval > seconds:
            raise ValueError("Choose 1–120 seconds and a sample period between 0.5 and 5 seconds, no longer than the capture")
        if device_kind(canonical) == "simulator":
            raise ValueError("iOS Simulator does not expose physical battery telemetry. Use recording frame analysis for its display.")
        if package and device_kind(canonical) != "android":
            raise ValueError("For iPhone frame metrics select the iOS Instruments frames profile")
        if package:
            app_id(package)
        if canonical in self.jobs and not self.jobs[canonical]["task"].done():
            raise ValueError("This device already has an active metrics capture")
        target = target_id(canonical)
        client = [adb(), "-s", target, "shell"] if device_kind(canonical) == "android" else None

        async def read():
            if not client:
                data = await driver.mobile(canonical, "batteryInfo", {})
                return ios_battery(data), [], 0
            battery = run(*client, BATTERY_QUERY, timeout=20)
            if package:
                battery, gfx = await asyncio.gather(battery, run(*client, "dumpsys", "gfxinfo", package, "framestats", timeout=20))
                if b"No process found" in gfx:
                    raise ValueError("The selected Android package is not running")
                output = gfx.decode(errors="replace")
                uptime = re.search(r"^Uptime:\s+(\d+)", output, re.MULTILINE)
                return android_battery(battery.decode(errors="replace")), list(android_frames(output)), int(uptime[1])*10**6 if uptime else 0
            return android_battery((await battery).decode(errors="replace")), [], 0

        # Exclude all retained frames present before the measurement window.
        battery, baseline, baseline_uptime_ns = await read()
        start = time.monotonic()
        marker = asyncio.Event()
        observed = {(r["window"],r["vsync_ns"]) for r in baseline}
        frames = []
        samples = [dict(elapsed_s=0.0, **battery)]
        record = Run("metrics", package or "Device battery", canonical)
        is_emulator = device_kind(canonical) == "android" and (target.startswith("emulator-") or battery["virtual_device"])

        async def collect():
            try:
                while True:
                    remaining = seconds - (time.monotonic()-start)
                    if remaining > 0 and not marker.is_set():
                        try:
                            await asyncio.wait_for(marker.wait(), timeout=min(interval,remaining))
                        except asyncio.TimeoutError:
                            pass
                    battery, batch, _ = await read()
                    elapsed = time.monotonic()-start
                    samples.append(dict(elapsed_s=round(elapsed,4), **battery))
                    for row in batch:
                        key = (row["window"], row["vsync_ns"])
                        if key not in observed and row["vsync_ns"] >= baseline_uptime_ns:
                            observed.add(key)
                            frames.append(row)
                    if marker.is_set() or elapsed >= seconds:
                        break
                power_samples = [s for s in samples if s.get("battery_terminal_watts") is not None]
                # Integrate only adjacent valid readings. Never infer current from charger limits.
                measured_wh = sum((b["elapsed_s"]-a["elapsed_s"])*(a["battery_terminal_watts"]+b["battery_terminal_watts"])/7200
                                  for a,b in zip(samples,samples[1:]) if a.get("battery_terminal_watts") is not None and b.get("battery_terminal_watts") is not None)
                result = {"id": record.path.name, "state": "finished", "directory": str(record.path),
                          "device": canonical, "package": package, "elapsed_seconds": round(elapsed,3), "samples": len(samples),
                          "windows": frame_report(frames, elapsed),
                          "frame_status": ("captured" if frames else "no_completed_hwui_frames") if package else "not_requested",
                          "power_samples":len(power_samples),
                          "battery": samples[-1], "simulated_battery": is_emulator,
                          "battery_terminal_energy_wh": round(measured_wh,7) if len(samples)==len(power_samples) and not is_emulator else None}
                write_json(record.path/"metrics.json",result)
                write_json(record.path/"battery.json",samples)
                record.data["artifacts"].update(summary="metrics.json",battery="battery.json")
                if package:
                    with (record.path/"frames.csv").open("w",newline="") as stream:
                        writer=csv.DictWriter(stream,fieldnames=["window","vsync_ns","completed_ns","duration_ms","missed_deadline"])
                        writer.writeheader()
                        writer.writerows(frames)
                    record.data["artifacts"]["rendering"]="frames.csv"
                record.finish("passed")
                return result
            except Exception as error:
                reason = str(error) or type(error).__name__
                record.finish("failed",reason)
                return {"id":record.path.name,"state":"failed","error":reason,"directory":str(record.path)}
            except asyncio.CancelledError:
                record.finish("cancelled","Capture interrupted")
                raise

        self.jobs[canonical] = {"record":record, "stop":marker, "task":asyncio.create_task(collect())}
        return self.status(canonical)

    def status(self, device):
        job = self.jobs.get(device)
        if not job:
            raise ValueError("No metrics capture for this device")
        if job["task"].done():
            return job["task"].result()
        return {"id": job["record"].path.name, "state":"sampling", "directory": str(job["record"].path)}

    async def stop(self, device):
        job=self.jobs.get(device)
        if job:
            job["stop"].set()
            return await asyncio.shield(job["task"])

    async def release(self, device):
        try:
            await self.stop(device)
        finally:
            self.jobs.pop(device,None)


metrics = DeviceMetrics()
