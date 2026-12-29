"""Targeted discovery, capture, application and fixture operations on local devices."""
import asyncio
import json
import os
import re
import plistlib
import shlex
import shutil
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

from devices import canonical_device, device_kind, target_id


def tool_path(name):
    paths = [os.environ.get("PATH", ""), "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
             str(Path.home() / ".local/bin"), str(Path.home() / "go/bin")]
    if name == "adb":
        roots = [os.environ.get("ANDROID_HOME"), os.environ.get("ANDROID_SDK_ROOT"), Path.home() / "Library/Android/sdk",
                 Path.home() / "Android/Sdk", Path("/opt/homebrew/share/android-commandlinetools"),
                 Path("/usr/local/share/android-commandlinetools")]
        if sys.platform == "darwin":
            managed_root = os.environ.get("DEVICELOOM_ANDROID_ROOT") or Path.home() / "Library/Application Support/SimGrid/Android"
            roots.append(Path(managed_root) / "sdk")
        if os.environ.get("LOCALAPPDATA"):
            roots.append(Path(os.environ["LOCALAPPDATA"]) / "Android/Sdk")
        for root in roots:
            if root:
                paths.append(str(Path(root) / "platform-tools"))
        if override := os.environ.get("SIM_USE_ADB"):
            if binary := shutil.which(override, path=os.pathsep.join(paths)):
                return binary
    return shutil.which(name, path=os.pathsep.join(paths))


def adb():
    binary = tool_path("adb")
    if not binary:
        raise ValueError("Install Android SDK platform-tools and configure ANDROID_HOME or PATH")
    return binary


def record(device, name, runtime, platform, kind):
    return dict(udid=canonical_device(device), name=name, runtime=runtime, platform=platform, kind=kind)


async def simulators(run):
    data = json.loads(await run("xcrun", "simctl", "list", "devices", "booted", "-j"))
    return [record(item["udid"], item["name"], runtime, "ios", "simulator")
            for runtime, items in data["devices"].items() if ".iOS-" in runtime
            for item in items if item["state"] == "Booted" and item.get("isAvailable", True)]


def managed_android_profile(avd_name):
    match = re.fullmatch(r"DeviceLoomAI_Android_16_(?:(tablet|fold)_)?[0-9a-f]{8}", avd_name or "")
    return (match[1] or "phone") if match else None


async def android_devices(run):
    binary = tool_path("adb")
    if not binary:
        return []
    output = await run(binary, "devices", "-l", timeout=10)
    devices = []
    for line in output.decode().splitlines():
        fields = line.split()
        if len(fields) < 2 or fields[1] != "device":
            continue
        serial = fields[0]
        details = dict(field.split(":", 1) for field in fields[2:] if ":" in field)
        name = details.get("model", serial).replace("_", " ")
        try:
            devices.append(record("android:" + serial, name, "Android", "android",
                                  "emulator" if serial.startswith("emulator-") else "device"))
        except ValueError:
            continue
    return devices


async def physical_devices(run, *, include_unavailable=False):
    # A file also works on older versions of devicectl without stdout JSON support.
    with TemporaryDirectory() as tmp:
        path = Path(tmp) / "devices.json"
        await run("xcrun", "devicectl", "list", "devices", "--timeout", "5", "--json-output", str(path), timeout=8)
        items = json.loads(path.read_bytes())["result"]["devices"]
    devices = []
    for item in items:
        properties = item.get("properties", {})
        hardware = properties.get("hardware", item.get("hardwareProperties", {}))
        connection = properties.get("connection", item.get("connectionProperties", {}))
        state = properties.get("state", item.get("deviceProperties", {}))
        if hardware.get("platform") != "iOS" or hardware.get("reality", "physical") != "physical":
            continue
        link_state = connection.get("state", connection.get("tunnelState"))
        if connection.get("pairingState") != "paired" or (not include_unavailable and link_state != "connected"):
            continue
        version = properties.get("software", {}).get("osVersionNumber", state.get("osVersionNumber", ""))
        if isinstance(version, dict):
            version = version.get("stringValue", "")
        try:
            phone = record("iphone:" + hardware.get("udid", ""), state.get("name") or "iPhone",
                           f"iOS {version}".strip(), "ios", "physical")
            if include_unavailable:
                legacy = item.get("deviceProperties", {})
                phone.update(connection=link_state, developer_mode=legacy.get("developerModeStatus"),
                             developer_services=legacy.get("ddiServicesAvailable"),
                             transport=connection.get("transportType"))
            devices.append(phone)
        except ValueError:
            continue
    return devices


async def inventory(run, kind=None):
    providers = {"simulator": simulators, "android": android_devices, "iphone": physical_devices}
    if kind is not None:
        return await providers[kind](run)
    results = await asyncio.gather(*(provider(run) for provider in providers.values()), return_exceptions=True)
    devices = []
    for result in results:
        if isinstance(result, (OSError, ValueError, TimeoutError)):
            continue  # Optional SDKs or system services can be absent.
        if isinstance(result, BaseException):
            raise result
        devices.extend(result)
    if all(isinstance(result, BaseException) for result in results):
        raise ValueError("Device discovery failed: " + "; ".join(str(r) for r in results))
    return devices


def local_duo(target):
    plist = Path.home() / "Library/Developer/CoreSimulator/Devices" / target / "device.plist"
    try:
        with plist.open("rb") as file:
            return plistlib.load(file).get("deviceType") == "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"
    except (FileNotFoundError, PermissionError, plistlib.InvalidFileException):
        return False


async def simulator_display_args(device):
    if not local_duo(target_id(device)):
        return []
    from fold_device import active_panel
    panel = await active_panel(device)
    return ["--display=" + str(panel["displayId"])]


async def capture(run, device):
    target, kind = target_id(device), device_kind(device)
    if kind == "android":
        command = (adb(), "-s", target, "exec-out", "screencap", "-p")
        data = await run(*command)
        # Multi-display screencap may choose an inactive panel and mix its warning into the PNG.
        if data.startswith(b"[Warning] Multiple displays"):
            viewports = await run(adb(), "-s", target, "shell", "dumpsys", "input")
            active = re.search(rb"Viewport INTERNAL: displayId=0, uniqueId=local:([0-9]+)", viewports)
            if active:
                data = await run(*command, "-d", active[1].decode())
    else:
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / "screen.png"
            if kind == "simulator":
                display = await simulator_display_args(device)
                await run("xcrun", "simctl", "io", target, "screenshot", "--type=png", *display, str(path))
            else:
                for attempt in range(3):
                    try:
                        await run("xcrun", "devicectl", "device", "capture", "screenshot",
                                  "--device", target, "--destination", str(path), "--timeout", "5")
                        break
                    except ValueError as exc:
                        if attempt == 2 or "CoreDeviceError" not in str(exc) or "25003" not in str(exc):
                            raise
                        await asyncio.sleep((0.12, 0.25)[attempt])
            data = path.read_bytes()
    if not data.startswith(b"\x89PNG\r\n\x1a\n"):
        raise ValueError("Device did not return a PNG screenshot")
    if kind == "iphone":
        # Use the same pixel order as the desktop for shared screens and issue pins.
        # Source-only installs and older preview helpers can still return the original.
        try:
            from dashboard_preview import PREVIEW
        except ImportError:
            return data
        if os.access(PREVIEW, os.X_OK):
            try:
                oriented = await run(str(PREVIEW), "orient-iphone", target, input_data=data, timeout=4)
                if oriented.startswith(b"\x89PNG\r\n\x1a\n"):
                    return oriented
            except (OSError, ValueError, asyncio.TimeoutError):
                pass
    return data


def app_id(value):
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,254}", value):
        raise ValueError("Provide a bundle identifier or Android package name")
    return value


async def app_action(run, device, action, value=None):
    target, kind = target_id(device), device_kind(device)
    if action == "install":
        expected = ".apk" if kind == "android" else ".app"
        artifact = Path(value).expanduser().resolve()
        if artifact.suffix != expected or not (artifact.is_file() if kind == "android" else artifact.is_dir()):
            raise ValueError(f"Provide an existing {expected} for this device")
        value = str(artifact)
    elif action != "list":
        value = app_id(value)
    if kind == "android":
        client = (adb(), "-s", target)
        args = {
            "list": ["shell", "pm", "list", "packages"],
            "install": ["install", "-r", value],
            "terminate": ["shell", "am", "force-stop", value],
        }
        if action == "launch":
            intent = ["-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER"]
            # PackageManager resolves launcher activities without requiring CATEGORY_DEFAULT.
            resolved = (await run(*client, "shell", "cmd", "package", "resolve-activity", "--brief",
                                  *intent, "-p", value)).decode(errors="replace").rstrip().splitlines()
            component = resolved[-1].strip() if resolved else ""
            if not re.fullmatch(re.escape(value) + r"/[A-Za-z0-9_.$]+", component):
                raise ValueError(f"{value} has no launcher activity")
            result = await run(*client, "shell", "am", "start", *intent, "-n", shlex.quote(component), timeout=180)
        else:
            result = await run(*client, *args[action], timeout=180)
        if action == "launch" and b"Error:" in result:
            raise ValueError(result.decode(errors="replace").strip())
    elif kind == "simulator":
        args = ["listapps", target] if action == "list" else [action, target, value]
        result = await run("xcrun", "simctl", *args, timeout=180)
    else:
        args = {"list": ["info", "apps", "--include-all-apps"], "install": ["install", "app"], "launch": ["process", "launch"]}[action]
        result = await run("xcrun", "devicectl", "device", *args, "--device", target,
                           *([value] if value is not None else []), timeout=180)
    return result.decode(errors="replace").strip()
