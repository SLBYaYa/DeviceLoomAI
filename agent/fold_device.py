"""Change a simulator hinge and check the physical state reported by its guest."""
import argparse
import asyncio
import json
import math
import os
from pathlib import Path
import re
import sys
from time import monotonic

from device_backend import adb
from devices import Leases, canonical_device, device_kind, target_id

_HELPER_RESOURCE = Path("DeviceLoomAI.app/Contents/Resources/simgrid-fold")
_PROJECT = Path(__file__).resolve().parents[1]
_HELPER_LOCATIONS = (_PROJECT / "build" / _HELPER_RESOURCE, Path("/Applications") / _HELPER_RESOURCE,
                     Path.home() / "Applications" / _HELPER_RESOURCE)
if _PROJECT.name == "Runtime" and _PROJECT.parent.name == "Resources":
    _HELPER_LOCATIONS = (_PROJECT.parent / "simgrid-fold",) + _HELPER_LOCATIONS
HELPER = Path(os.environ["DEVICELOOM_FOLD_HELPER"]) if os.environ.get("DEVICELOOM_FOLD_HELPER") else next(
    (path for path in _HELPER_LOCATIONS if path.is_file()), _HELPER_LOCATIONS[0])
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
    command = ("xcrun", "simctl", "spawn", target_id(device), HELPER, *args)
    try:
        return await output(*command)
    except ValueError as error:
        # CoreMotion can time out on the first read after a panel switch under load.
        # Retry only the observation, never send the same hinge change twice.
        if args[0] not in ("hinge", "fold-confirm") or "delivered no hinge sample" not in str(error):
            raise
        return await output(*command)


async def panels(device):
    records = json.loads(await guest(device, "panels"))["displays"]
    if not any(p.get("primary") is True for p in records) or not any(p.get("primary") is False for p in records):
        raise ValueError("This simulator does not report both an outer and an inner integrated display")
    return records


def lit_panel(records):
    lit = [p for p in records if p.get("backlightState") in {"activeOn", "activeDimmed"}]
    return lit[0] if len(lit) == 1 and isinstance(lit[0].get("displayId"), int) else None


async def active_panel(device):
    for _ in range(12):
        if panel := lit_panel(await panels(device)):
            return panel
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
    fallback_window = 5
    try:
        result = json.loads(await guest(device, "fold-apply", pose))
        return {"device": device, **result}
    except ValueError as error:
        # Only a usage error proves the installed helper did not dispatch the event.
        if str(error).startswith("Usage: fold-helper"):
            await panels(device)
            await guest(device, "set", pose)
            return await confirm_fold(device, pose, 14)
        if not str(error).startswith("Hinge change dispatched"):
            raise
        if pose == "closed":
            # A sustained cover-only display identifies a closed Duo when
            # CoreMotion has no sample. Do not invent a sensor angle.
            if str(error).rstrip().endswith("last angle nan"):
                cover = lit_panel(await panels(device))
                if cover and cover["primary"]:
                    await asyncio.sleep(0.25)
                    active = lit_panel(await panels(device))
                    if active and active["primary"] and active["displayId"] == cover["displayId"]:
                        return {"device": device, "pose": pose, "activePanel": active}
            sample = json.loads(await guest(device, "hinge", "180"))
            active = lit_panel(await panels(device))
            # The hinge sensor can already report 0° while the inner panel stays lit.
            # Crossing the hinge range again gives the display a new close transition.
            if sample.get("angleValid") is True and sample["angleDegrees"] <= 1 and active and not active["primary"]:
                await guest(device, "set", "open")
                await confirm_fold(device, "open", fallback_window)
                await guest(device, "set", pose)
    return await confirm_fold(device, pose, fallback_window)


async def confirm_fold(device, pose, window):
    # Slow transitions and legacy helpers use two independently verified samples.
    deadline = monotonic() + window
    previous, last_angle = None, None
    while monotonic() < deadline:
        sample = json.loads(await guest(device, "hinge", "180"))
        last_angle = sample.get("angleDegrees")
        if sample.get("angleValid") is not True or not isinstance(last_angle, (int, float)) or not math.isfinite(last_angle):
            raise ValueError("No valid hinge reading from the selected simulator")
        within_target = {"closed": last_angle <= 1, "half-open": 115 <= last_angle <= 145,
                         "open": last_angle >= 179}[pose]
        if within_target and previous is not None and abs(last_angle - previous) <= 0.35:
            active = lit_panel(await panels(device))
            if active and active.get("primary") == (pose == "closed"):
                return {"device": device, "pose": pose, "angleDegrees": last_angle, "activePanel": active}
        previous = last_angle
        await asyncio.sleep(0.09)
    raise ValueError(f"Hinge change dispatched, but angle and lit panel did not settle in {pose}; last angle {last_angle}")


async def device_displays(device):
    result = json.loads(await output("xcrun", "devicectl", "device", "info", "displays",
                                     "--device", target_id(device), "--timeout", "5", "--json-output", "-",
                                     timeout=6))["result"]
    return [panel for panel in result["displays"] if "integrated" in panel.get("type", {"integrated": {}})]


async def orient(device, orientation):
    """Set rotation on the currently lit Duo panel, which has its own native orientation."""
    device = canonical_device(device)
    if device_kind(device) != "simulator":
        raise ValueError("Select a foldable iOS simulator")
    expected = {"portrait": "rot0", "landscape-left": "rot270", "landscape-right": "rot90"}
    inner_picker = {"portrait": "landscape-left", "landscape-left": "portrait-upside-down", "landscape-right": "portrait"}
    if orientation not in expected:
        raise ValueError("Select portrait, landscape-left, or landscape-right")
    try:
        displays = await device_displays(device)
        initial = lit_panel(displays)
        if initial is None or not any(p.get("primary") is False for p in displays):
            raise ValueError("No active foldable display")
        # The Duo's inner display is mounted a quarter turn from the cover display.
        cover = {"portrait": "portrait", "landscape-left": "landscapeLeft", "landscape-right": "landscapeRight"}
        inner = {"portrait": "landscapeLeft", "landscape-left": "portraitUpsideDown", "landscape-right": "portrait"}
        picker = (cover if initial["primary"] else inner)[orientation]
        result = json.loads(await output("xcrun", "devicectl", "device", "orientation", "set",
                                         "--device", target_id(device), picker, "--timeout", "5", "--json-output", "-",
                                         timeout=6))["result"]
        if result["deviceOrientation"] == picker:
            try:
                current = lit_panel(await device_displays(device))
            except (ValueError, KeyError, OSError, asyncio.TimeoutError):
                current = None
            # A headless Duo can acknowledge the host picker without delivering
            # it to the guest. Use the absolute guest picker once on the same
            # panel. A locked app is still allowed to keep its orientation.
            if (current and current.get("displayId") == initial["displayId"]
                    and current.get("primary") == initial["primary"]
                    and current.get("currentOrientation") != expected[orientation]
                    and not result.get("deviceIsOrientationLocked")):
                try:
                    await guest(device, "rotate", orientation if current["primary"] else inner_picker[orientation])
                    current = lit_panel(await device_displays(device)) or current
                except (ValueError, KeyError, OSError, asyncio.TimeoutError):
                    pass
            return {"device": device, "orientation": orientation, "activePanel": current or initial}
    except (ValueError, KeyError, OSError, asyncio.TimeoutError):
        pass  # Older Xcode versions can still use the simulator guest helper.
    try:
        result = json.loads(await guest(device, "orient", orientation))
        return {"device": device, **result}
    except ValueError as error:
        if not str(error).startswith("Usage: fold-helper"):
            raise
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
