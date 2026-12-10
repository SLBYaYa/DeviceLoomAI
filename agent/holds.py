"""Coordinate an explicit transfer from a failed CI job to a dashboard session."""
import asyncio
import json
import os
import time
from pathlib import Path
from tempfile import TemporaryDirectory

from control import STATE


def offers():
    output = []
    for file in (STATE / "holds").glob("*/offer.json"):
        try:
            entry = json.loads(file.read_text())
            if entry["expires"] > time.time():
                if os.name != "nt":
                    os.kill(entry["pid"], 0)
                output.append(dict(entry, id=file.parent.name))
        except (OSError, ValueError, KeyError):
            continue
    return output


def request_transfer(device):
    for offer in offers():
        if offer["device"] == device:
            marker = STATE / "holds" / offer["id"] / "takeover"
            try:
                marker.touch(exist_ok=False)
            except (FileNotFoundError, FileExistsError):
                return False
            return True
    return False


async def wait_for_takeover(device, seconds):
    parent = STATE / "holds"
    parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with TemporaryDirectory(dir=parent) as name:
        path = Path(name)
        offer = {"device": device, "pid": os.getpid(), "expires": time.time() + seconds}
        tmp = path / ".offer"
        tmp.write_text(json.dumps(offer))
        tmp.rename(path / "offer.json")
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline and not (path / "takeover").exists():
            await asyncio.sleep(min(.25, max(0, deadline - time.monotonic())))
        retained = os.environ.get("SIMGRID_CI_RETAIN_UNTIL")
        if retained and (path / "takeover").exists():
            # The runner owns this temporary simulator. Keep it alive after the
            # control process releases the lock so the inspector can use it.
            Path(retained).write_text(str(offer["expires"]))


async def take_control(device, claim):
    if request_transfer(device):
        # CI wakes and drops its existing kernel lock. Never bypass a competing owner.
        for _ in range(20):
            try:
                return await claim(device)
            except ValueError as error:
                if "another session" not in str(error):
                    raise
                await asyncio.sleep(.15)
    return await claim(device)
