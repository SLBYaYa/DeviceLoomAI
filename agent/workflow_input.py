"""Keyboard shortcuts and compound gestures on explicitly selected targets."""
from device_backend import adb
from devices import device_kind, target_id


async def open_ios_app_switcher(run, device):
    from fold_device import HELPER
    serial = target_id(device)
    if HELPER.is_file():
        return await run("xcrun", "simctl", "spawn", serial, str(HELPER), "home", "2")
    return await run("sim-use", "ios", "batch", "--device", serial, "--step", "button home",
                     "--step", "sleep 0.12", "--step", "button home")


async def clear_text(run, device):
    serial = target_id(device)
    if device_kind(device) == "android":
        await run(adb(), "-s", serial, "shell", "input", "keycombination", "113", "29")
        await run(adb(), "-s", serial, "shell", "input", "keyevent", "67")
    else:
        await run("sim-use", "ios", "key-combo", "--modifiers", "227", "--key", "4", "--device", serial)
        await run("sim-use", "ios", "key", "42", "--device", serial)


async def press_key(run, device, key):
    keys = {"enter": (40, 66), "delete": (42, 67), "backspace": (42, 67), "space": (44, 62),
            "tab": (43, 61), "escape": (41, 111), "back": (None, 4), "home": (None, 3)}
    if key not in keys:
        raise ValueError(f"Unsupported key {key}")
    ios, android = keys[key]
    if device_kind(device) == "android":
        await run(adb(), "-s", target_id(device), "shell", "input", "keyevent", str(android))
    elif key == "home":
        await run("sim-use", "button", "home", "--device", target_id(device))
    elif ios is not None:
        await run("sim-use", "ios", "key", str(ios), "--device", target_id(device))
    else:
        raise ValueError("iOS has no hardware Back button")


async def compound_tap(run, device, operation, x, y):
    serial = target_id(device)
    if operation == "two-finger-tap":
        await run("sim-use","tap","--fingers","2","-x",str(x),"-y",str(y),"--device",serial)
    elif device_kind(device) == "android":
        # The coordinates are converted to integers before building this adb shell command.
        tap = f"input tap {round(x)} {round(y)}"
        await run(adb(), "-s", serial, "shell", tap + " && " + tap)
    else:
        tap = f"tap -x {float(x)} -y {float(y)}"
        await run("sim-use","ios","batch","--device",serial,"--step",tap,"--step","sleep 0.05","--step",tap)

async def android_swipe(run, serial, x1, y1, x2, y2, ms):
    await run(adb(), "-s", serial, "shell", "input", "swipe",
              *[str(round(float(v))) for v in (x1, y1, x2, y2, ms)])
