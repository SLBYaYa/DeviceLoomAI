"""Build a canonical workflow hierarchy from a claimed Android target's UIAutomator dump."""
import re
from android_ui import source
from device_backend import adb


async def hierarchy(run, serial):
    tree = await source(run, serial)
    size = (await run(adb(), "-s", serial, "shell", "wm", "size")).decode()
    sizes = re.findall(r"(?:Physical|Override) size:\s*(\d+)x(\d+)", size)
    if not sizes:
        raise ValueError("Android display size is unavailable")
    width, height = map(int, sizes[-1])
    if tree.get("rotation") in {"1", "3"}:
        width, height = height, width
    entries = []
    def visit(node, depth):
        if node.tag == "node":
            bounds = re.fullmatch(r"\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]", node.get("bounds", ""))
            role = node.get("class", "")
            text = "" if node.get("password") == "true" else node.get("text", "")
            item = {"label":node.get("content-desc") or text, "value":text, "text":text, "contentDesc":node.get("content-desc", ""),
                    "uniqueId":node.get("resource-id",""), "role":role, "depth":depth,
                    "states":[k for k in ("focused","selected","checked","scrollable","clickable","password")
                              if node.get(k) == "true"]}
            if role.endswith("EditText"):
                item["states"].append("editable")
            if node.get("enabled") == "false":
                item["states"].append("disabled")
            if bounds:
                left,top,right,bottom = map(int,bounds.groups())
                item["frame"] = {"x":left,"y":top,"width":right-left,"height":bottom-top}
            entries.append(item)
        for child in node:
            visit(child, depth+1)
    visit(tree,-1)
    first = tree.find(".//node")
    return {"platform":"android", "appPackage":first.get("package","") if first is not None else "",
            "screen":{"width":width,"height":height}, "entries":entries}
