"""Restore an AVD checkpoint or prepare a fresh clone of an iOS Simulator."""
import json
import re
from pathlib import Path

from device_backend import adb
from devices import canonical_device, device_kind, target_id
from workflows import workflow


def snapshot_name(name):
    if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}", name):
        raise ValueError("Use a snapshot name with 1–64 letters, numbers, dots, hyphens or underscores")
    return name


def emulator_serial(device):
    serial = target_id(device)
    if device_kind(device) != "android" or not re.fullmatch(r"emulator-[0-9]+", serial):
        raise ValueError("Snapshots require a local Android emulator")
    return serial


async def console(run, serial, *command, timeout=30):
    output = await run(adb(), "-s", serial, "emu", "avd", *command, timeout=timeout)
    lines = output.decode(errors="replace").splitlines()
    if not lines or lines[-1].strip() != "OK" or any(line.lstrip().startswith("KO:") for line in lines):
        raise ValueError("Android emulator console: " + " ".join(lines).strip())
    return lines[:-1]


async def avd_name(run, serial):
    lines = await console(run, serial, "name")
    if len(lines) != 1 or not lines[0].strip():
        raise ValueError("Android emulator console did not identify the AVD")
    return lines[0].strip()


async def snapshots(run, serial):
    lines = await console(run, serial, "snapshot", "list")
    table = []
    for line in lines:
        row = re.match(r"\s*(?:--|\d+)\s+(\S+)\s+", line)
        if row:
            table.append(row[1])
    if not table and lines and not any(re.search(r"\b(?:ID\s+TAG|no\s+snapshots?)\b", line, re.I) for line in lines):
        raise ValueError("Could not read the Android emulator snapshot list")
    return table


async def ios_templates(run):
    data = await run("xcrun", "simctl", "list", "devices", "-j")
    return {item["udid"]: {**item, "runtime": runtime}
            for runtime, items in json.loads(data)["devices"].items() if ".iOS-" in runtime
            for item in items if item.get("isAvailable", True)}


async def clone_fixture(run, leases, source, name, boot, setup_workflow):
    if device_kind(source) != "simulator":
        raise ValueError("Cloning requires an iOS simulator")
    name = name.strip()
    if not name or name.startswith("-") or not name.isprintable() or len(name) > 128:
        raise ValueError("Provide a printable clone name of up to 128 characters")
    if setup_workflow is not None:
        path = Path(setup_workflow).expanduser().resolve()
        if not boot or path.suffix.lower() not in {".mob", ".json"} or not path.is_file():
            raise ValueError("Setup requires boot=True and an existing deterministic .mob or .json workflow")
        setup_workflow = str(path)

    existing = await ios_templates(run)
    if source not in existing:
        raise ValueError("The source iOS simulator is unavailable")
    if existing[source]["state"] != "Shutdown":
        raise ValueError("Shut down the source simulator before cloning it")
    acquired = source not in leases.files
    if acquired:
        leases.claim(source)
    try:
        clone = canonical_device((await run("xcrun", "simctl", "clone", source, name, timeout=180)).decode().strip())
    finally:
        if acquired:
            leases.release(source)
    if device_kind(clone) != "simulator" or clone in existing:
        raise ValueError("CoreSimulator did not return a new simulator UDID")

    response = dict(device=clone, source=source, name=name, state="Shutdown")
    if boot:
        try:
            leases.claim(clone)
            try:
                await run("xcrun", "simctl", "bootstatus", clone, "-b", timeout=240)
                response["state"] = "Booted"
                if setup_workflow is not None:
                    response["setup"] = await workflow(run, clone, setup_workflow)
            finally:
                leases.release(clone)
        except (OSError, RuntimeError, ValueError, TimeoutError) as exc:
            raise ValueError(f"Clone {clone} was created, but fixture setup failed: {exc}") from exc
    return response


def register(mcp, leases, queues, run):
    @mcp.tool()
    async def list_ios_fixture_templates() -> list[dict]:
        """List shut-down iOS simulators that can be cloned as test templates."""
        return [{"device": device, "name": item.get("name", device), "runtime": item["runtime"]}
                for device, item in (await ios_templates(run)).items() if item["state"] == "Shutdown"]

    @mcp.tool()
    async def list_android_snapshots(device: str) -> dict:
        """List snapshots on a claimed local Android emulator."""
        async with queues[canonical_device(device)]:
            target = leases.require(device)
            serial = emulator_serial(target)
            return {"device": target, "avd": await avd_name(run, serial), "snapshots": await snapshots(run, serial)}

    @mcp.tool()
    async def save_android_snapshot(device: str, name: str) -> dict:
        """Save a new named AVD snapshot without overwriting any existing snapshot."""
        name = snapshot_name(name)
        if name == "default_boot":
            raise ValueError("Choose a name other than the reserved default_boot snapshot")
        async with queues[canonical_device(device)]:
            target = leases.require(device)
            serial = emulator_serial(target)
            avd = await avd_name(run, serial)
            if name in await snapshots(run, serial):
                raise ValueError(f"Snapshot {name} already exists on {avd}")
            await console(run, serial, "snapshot", "save", name, timeout=180)
            return {"device": target, "avd": avd, "snapshot": name}

    @mcp.tool()
    async def restore_android_snapshot(device: str, name: str, confirm_avd: str,
                                       confirm_replace_guest_state: bool = False) -> dict:
        """Replace a claimed local Android emulator's guest state with a saved snapshot."""
        name = snapshot_name(name)
        if not confirm_replace_guest_state:
            raise ValueError("Set confirm_replace_guest_state only after confirming the emulator's current state may be replaced")
        async with queues[canonical_device(device)]:
            target = leases.require(device)
            serial = emulator_serial(target)
            avd = await avd_name(run, serial)
            if avd != confirm_avd:
                raise ValueError(f"Confirm the exact AVD name reported by the emulator: {avd}")
            if name not in await snapshots(run, serial):
                raise ValueError(f"Snapshot {name} does not exist on {avd}")
            await console(run, serial, "snapshot", "load", name, timeout=180)
            await run(adb(), "-s", serial, "wait-for-device", timeout=60)
            return {"device": target, "avd": avd, "snapshot": name}

    @mcp.tool()
    async def clone_ios_fixture(device: str, name: str, boot: bool = True,
                                setup_workflow: str | None = None) -> dict:
        """Clone a shut-down iOS simulator, then optionally boot and run its setup workflow."""
        device = canonical_device(device)
        async with queues[device]:
            return await clone_fixture(run, leases, device, name, boot, setup_workflow)
