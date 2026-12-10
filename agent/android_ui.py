"""ADB-only input and hierarchy on hosts without the optional sim-use accessibility bridge."""
import re
import shlex
import xml.etree.ElementTree as ET
from uuid import uuid4

from device_backend import adb


async def source(run, serial):
    path = f"/data/local/tmp/simgrid-{uuid4().hex}.xml"
    args = [adb(), "-s", serial]
    try:
        await run(*args, "shell", "uiautomator", "dump", "--compressed", path)
        data = await run(*args, "exec-out", "cat", path)
        try:
            tree = ET.fromstring(data)
        except ET.ParseError as exc:
            raise ValueError("Android UIAutomator did not return a valid hierarchy") from exc
        return tree
    finally:
        await run(*args, "shell", "rm", "-f", path)


async def tap_element(run, serial, selector, value):
    tree = await source(run, serial)
    fields = ("resource-id",) if selector == "id" else ("content-desc", "text")
    nodes = [node for node in tree.iter("node") if any(node.get(key) == value for key in fields)
             and node.get("enabled", "true") == "true"]
    if len(nodes) != 1:
        raise ValueError(f"Expected one enabled UIAutomator element, found {len(nodes)}")
    match = re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", nodes[0].get("bounds", ""))
    if not match:
        raise ValueError("No visible bounds for this Android element")
    x1, y1, x2, y2 = map(int, match.groups())
    if x2 <= x1 or y2 <= y1:
        raise ValueError("Android element has an empty frame")
    await run(adb(), "-s", serial, "shell", "input", "tap", str((x1+x2)//2), str((y1+y2)//2))


async def enter_text(run, serial, text):
    if not text.isascii() or not text.isprintable():
        raise ValueError("Unicode or multiline input requires sim-use and initialize_android_controls")
    # adb shell's argument joining is interpreted by a device shell. Quote even a single word.
    # Split literal %s across calls since Android's input command decodes %s as a space.
    fragments = re.split(r"(?<=%)(?=s)", text)
    for fragment in fragments:
        if fragment:
            await run(adb(), "-s", serial, "shell", "input", "text", shlex.quote(fragment.replace(" ", "%s")))
