"""Execute one interaction and return a bounded change in the accessible screen."""
import asyncio
from collections import Counter
import time

from device_backend import capture
from devices import canonical_device, device_kind
from run_records import Run
from workflow_dsl import execute, matches, normalize, ui, validate


ACTIONS = {"tap", "long_press", "double_tap", "two_finger_tap", "swipe",
           "scroll", "pinch", "type", "paste", "clear", "press_key"}


def elements(screen):
    return Counter(
        (str(row.get("uniqueId") or row.get("identifier") or "")[:160],
         str(row.get("role") or "")[:80], str(row.get("label") or "")[:160])
        for row in screen.get("entries", [])
        if row.get("label") or row.get("uniqueId") or row.get("identifier")
    )


def summarize(rows):
    return [dict(id=identity, role=role, label=label, count=count)
            for (identity, role, label), count in list(rows.items())[:32]]


async def interact(run, device, step, *, until=None, timeout_ms=2000, screenshot=False):
    step = normalize(step)
    if step.get("action") not in ACTIONS or step.get("context", "native") != "native":
        raise ValueError("Provide a native interactive action")
    if device_kind(device) == "iphone":
        raise ValueError("Interaction observation supports iOS simulators and Android targets")
    if type(timeout_ms) is not int or not 100 <= timeout_ms <= 10000:
        raise ValueError("timeout_ms must be between 100 and 10000")
    validate(step)
    if until is not None:
        until = normalize({"action": "wait_for", "predicate": until})["predicate"]
        validate({"action": "wait_for", "predicate": until})
    before = await ui(run, device)
    old = elements(before)
    await execute(run, device, step)
    deadline = time.monotonic() + timeout_ms / 1000
    latest = None
    status = "observation_timeout"
    while (remaining := deadline - time.monotonic()) > 0:
        try:
            latest = await asyncio.wait_for(ui(run, device), remaining)
        except (TimeoutError, asyncio.TimeoutError, ValueError, OSError):
            break
        new = elements(latest)
        changed = new != old or latest.get("appPackage") != before.get("appPackage")
        if until is not None:
            status = "expected" if matches(latest["entries"], until) else "expected_not_found"
        else:
            status = "changed" if changed else "unchanged"
        if status in ("expected", "changed"):
            break
        await asyncio.sleep(min(0.12, max(0, deadline - time.monotonic())))
    new = elements(latest) if latest is not None else old
    result = {"device": device, "action_executed": True, "status": status,
              "app": (latest or before).get("appPackage"),
              "added": summarize(new - old), "removed": summarize(old - new)}
    if screenshot:
        record = Run("interaction", "Device interaction", device)
        try:
            (record.path / "screen.png").write_bytes(await capture(run, device))
            record.data["artifacts"]["screen"] = "screen.png"
            record.finish("passed")
            result["screenshot"] = str(record.path / "screen.png")
        except asyncio.CancelledError:
            record.finish("cancelled", "Cancelled")
            raise
        except (OSError, ValueError, TimeoutError) as error:
            record.finish("failed", str(error))
            result["screenshot_error"] = str(error)
    return result


def register(mcp, leases, queues, run):
    @mcp.tool()
    async def interact_and_observe(device: str, step: dict, until: dict | None = None,
                                   timeout_ms: int = 2000, screenshot: bool = False) -> dict:
        """Perform one input on a claimed simulator or Android device and return the accessible UI changes."""
        device = canonical_device(device)
        async with queues[device]:
            return await interact(run, leases.require(device), step, until=until,
                                  timeout_ms=timeout_ms, screenshot=screenshot)
