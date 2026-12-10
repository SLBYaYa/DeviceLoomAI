"""Viewer transport started only by a trusted dashboard host over SSH."""
import base64
import time
from device_backend import capture
from server import mcp, run, booted, claim_device
from holds import take_control

known = set()
refreshed = 0.0


@mcp.tool()
async def watch_frame(device: str) -> dict:
    """Read a connected device's display while another session owns input."""
    global known, refreshed
    if device not in known or time.monotonic() - refreshed > 10:
        known = {d["udid"] for d in await booted()}
        refreshed = time.monotonic()
    if device not in known:
        raise ValueError("Device disconnected")
    return {"png": base64.b64encode(await capture(run, device)).decode("ascii")}


@mcp.tool()
async def accept_control(device: str) -> str:
    """Request a CI handover, or acquire an available device through the normal lock."""
    return await take_control(device, claim_device)


if __name__ == "__main__":
    mcp.run(transport="stdio")
