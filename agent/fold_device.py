"""Change a simulator hinge and check the physical state reported by its guest."""
import argparse
import asyncio
import json
import math
from pathlib import Path
import re
import sys
from time import monotonic

from device_backend import adb
from devices import Leases, canonical_device, device_kind, target_id

HELPER = Path(__file__).resolve().parents[1] / "build/DeviceLoomAI.app/Contents/Resources/simgrid-fold"
POSES = ("closed", "half-open", "open")


async def output(*argv, timeout=12):
    process = await asyncio.create_subprocess_exec(*map(str, argv), stdout=asyncio.subprocess.PIPE,
                                                    stderr=asyncio.subprocess.PIPE)
    try:
        stdout, stderr = await asyncio.wait_for(process.communicate(), timeout)
    except (asyncio.CancelledError, asyncio.TimeoutError):
        if process.returncode is None:
            process.kill()
        await process.wait()
        raise
    if process.returncode:
        raise ValueError((stderr or stdout).decode(errors="replace").strip() or f"{argv[0]} exited {process.returncode}")
    return stdout.decode(errors="replace").strip()


async def guest(device, *args):
    if not HELPER.is_file():
        raise ValueError("Build DeviceLoomAI with ./build.sh to install the iOS Simulator hinge helper")
    return await output("xcrun", "simctl", "spawn", target_id(device), HELPER, *args)


async def panels(device):
    records = json.loads(await guest(device, "panels"))["displays"]
    if not any(p.get("primary") is True for p in records) or not any(p.get("primary") is False for p in records):
        raise ValueError("This simulator does not report both an outer and an inner integrated display")
    return records


async def active_panel(device):
    for _ in range(12):
        lit = [p for p in await panels(device) if p.get("backlightState") in {"activeOn", "activeDimmed"}]
        if len(lit) == 1 and isinstance(lit[0].get("displayId"), int):
            return lit[0]
        await asyncio.sleep(0.2)
    raise ValueError("The Duo does not have exactly one active panel; wake it or let its fold transition finish")


async def touch_panel(device, *points, space):
    """Send one tap or one drag to the identity of the lit integrated touchscreen."""
    panel = await active_panel(device)
    helper = HELPER.with_name("simgrid-duo-input")
    if not helper.is_file():
        raise ValueError("Build DeviceLoomAI with ./build.sh to install the Duo input helper")
    width, height = (n / panel["pointScale"] for n in panel["nativeSize"])
    rotation = panel["currentOrientation"]
    visual_width, visual_height = (height, width) if rotation in ("rot90", "rot270") else (width, height)
    positions = []
    for x, y in points:
        if space == "native":
            x, y = x / width, y / height
        else:
            if space == "visual":
                x, y = x / visual_width, y / visual_height
            if rotation == "rot90":
                x, y = y, 1 - x
            elif rotation == "rot180":
                x, y = 1 - x, 1 - y
            elif rotation == "rot270":
                x, y = 1 - y, x
            elif rotation != "rot0":
                raise ValueError("The active display did not report its orientation")
        if not 0 <= x <= 1 or not 0 <= y <= 1:
            raise ValueError("Touch coordinates lie outside the active display")
        positions.extend((str(x), str(y)))
    await output(helper, target_id(device), panel["uniqueId"], *positions)


async def ios_fold(device, pose):
    await panels(device)
    await guest(device, "set", pose)
    deadline = monotonic() + 14
    previous, last_angle = None, None
    while monotonic() < deadline:
        sample = json.loads(await guest(device, "hinge", "250"))
        last_angle = sample.get("angleDegrees")
        if sample.get("angleValid") is not True or not isinstance(last_angle, (int, float)) or not math.isfinite(last_angle):
            raise ValueError("No valid hinge reading from the selected simulator")
        within_target = {"closed": last_angle <= 1, "half-open": 1 < last_angle < 179,
                         "open": last_angle >= 179}[pose]
        if within_target and previous is not None and abs(last_angle - previous) <= 0.35:
            displays = await panels(device)
            active = [p for p in displays if p.get("backlightState") in {"activeOn", "activeDimmed"}]
            if len(active) == 1 and active[0].get("primary") == (pose == "closed"):
                return {"device": device, "pose": pose, "angleDegrees": last_angle, "activePanel": active[0]}
        previous = last_angle
        await asyncio.sleep(0.15)
    raise ValueError(f"Hinge change dispatched, but angle and lit panel did not settle in {pose}; last angle {last_angle}")


async def orient(device, orientation):
    """Set rotation on the currently lit Duo panel, which has its own native orientation."""
    device = canonical_device(device)
    if device_kind(device) != "simulator":
        raise ValueError("Select a foldable iOS simulator")
    expected = {"portrait": "rot0", "landscape-left": "rot270", "landscape-right": "rot90"}
    if orientation not in expected:
        raise ValueError("Select portrait, landscape-left, or landscape-right")
    inner_picker = {"portrait": "landscape-left", "landscape-left": "portrait-upside-down", "landscape-right": "portrait"}
    deadline, dispatched = monotonic() + 10, None
    while monotonic() < deadline:
        lit = [p for p in await panels(device) if p.get("backlightState") in {"activeOn", "activeDimmed"}]
        if len(lit) == 1:
            panel = lit[0]
            if panel.get("currentOrientation") == expected[orientation]:
                return {"device": device, "orientation": orientation, "activePanel": panel}
            if panel.get("displayId") != dispatched:
                await guest(device, "rotate", orientation if panel["primary"] else inner_picker[orientation])
                dispatched = panel["displayId"]
        await asyncio.sleep(0.4)
    raise ValueError(f"The lit panel did not confirm {orientation}. The foreground app may not support it.")


async def android_fold(device, pose):
    target = target_id(device)
    if not target.startswith("emulator-"):
        raise ValueError("A foldable Android emulator is required")
    argv = (adb(), "-s", target)
    states = dict(re.findall(r"identifier=(\d+), name='([A-Z_]+)'", await output(*argv, "shell", "cmd", "device_state", "print-states")))
    posture, wanted = {"closed": ("1", "CLOSED"), "half-open": ("2", "HALF_OPENED"), "open": ("3", "OPENED")}[pose]
    if wanted not in states.values():
        raise ValueError(f"The selected Android emulator does not advertise {wanted}; select a foldable AVD")
    result = await output(*argv, "emu", "posture", posture)
    if "KO:" in result:
        raise ValueError(result)
    deadline = monotonic() + 15
    while monotonic() < deadline:
        current = await output(*argv, "shell", "cmd", "device_state", "print-state")
        state_id = re.search(r"\d+", current)
        if state_id and states.get(state_id[0]) == wanted:
            sample = await output(*argv, "emu", "sensor", "get", "hinge-angle0")
            angle = re.search(r"hinge-angle0\s*=\s*(-?\d+(?:\.\d+)?)", sample)
            if not angle:
                raise ValueError("Android guest committed the posture but the emulator did not return a hinge angle")
            return {"device": device, "pose": pose, "angleDegrees": float(angle[1]), "deviceState": wanted}
        await asyncio.sleep(0.25)
    raise ValueError(f"Android guest did not confirm {wanted}")


async def fold(device: str, pose: str, *, android: bool = False) -> dict:
    """Caller owns the lease; interactive CLI acquires it before invoking this operation."""
    if pose not in POSES:
        raise ValueError("Select closed, half-open, or open")
    canonical = canonical_device("android:" + device if android and not device.startswith("android:") else device)
    kind = device_kind(canonical)
    if kind == "android":
        return await android_fold(canonical, pose)
    if kind != "simulator":
        raise ValueError("A foldable simulator or emulator is required")
    return await ios_fold(canonical, pose)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True)
    operation = parser.add_mutually_exclusive_group(required=True)
    operation.add_argument("pose", choices=POSES, nargs="?")
    operation.add_argument("--orientation", choices=("portrait", "landscape-left", "landscape-right"))
    args = parser.parse_args()
    leases = Leases(Path.home() / "Library/Application Support/SimGrid/leases")
    try:
        device = leases.claim(args.device)
        action = orient(device, args.orientation) if args.orientation else fold(device, args.pose)
        print(json.dumps(asyncio.run(action)))
    except (OSError, ValueError, KeyError, asyncio.TimeoutError) as error:
        print(str(error) or type(error).__name__, file=sys.stderr)
        return 1
    finally:
        leases.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
