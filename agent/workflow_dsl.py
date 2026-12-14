"""Parse and validate supported native workflow instructions before touching the device."""
import asyncio
import json
import re
import shlex
import time
from urllib.parse import urlsplit

from devices import device_kind, target_id
from device_backend import app_action, tool_path
from workflow_blocks import check_policy, check_block
from workflow_source import text_source, json_source
from workflow_web import check_css, validate_web
from workflow_input import android_swipe, clear_text, press_key, compound_tap, open_ios_app_switcher
from workflow_swipe import parse_point, parse_swipe, swipe, validate_swipe

PREDICATES = {"text": "--label", "text_contains": "--label-contains", "id": "--id"}
TOUCH = {"tap", "long_press", "double_tap", "two_finger_tap", "pinch"}
SELECT = TOUCH | { "wait_for", "assert_exists", "assert_not_exists"}
FIELDS = {
    **{action: {"predicate"} for action in SELECT}, "type": {"text", "predicate"}, "paste": {"text"},
    "button": {"button"}, "scroll": {"direction"}, "delay": {"duration_ms"}, "checkpoint": {"name"},
    "kill_app": {"bundle_id"}, "press_key": {"key"}, "navigate": {"target"},
    "assert_count": {"predicate", "expected"}, "assert_property": {"predicate", "property", "expected_value"},
    "clear": set(), "open_app": {"bundle_id"}, "open_link": {"url"}, "observe": set(),
}
ALIASES = {"app": "open_app", "link": "open_link", "open_url": "open_link", "deeplink": "open_link",
           "click": "tap", "touch": "tap", "tap_on": "tap", "terminate_app": "kill_app", "stop_app": "kill_app",
           "close_app": "kill_app", "force_stop": "kill_app", "assert": "assert_exists", "assert_visible": "assert_exists",
           "assert_present": "assert_exists", "assert_absent": "assert_not_exists", "assert_hidden": "assert_not_exists",
           "assert_not_visible": "assert_not_exists"}
ALIASES.update({"clear_text":"clear", "clear_field":"clear", "erase":"clear", "sleep":"delay", "pause":"delay",
                "wait_until_visible":"wait_for", "wait_for_element":"wait_for", "double_tap_on":"double_tap",
                "long_tap":"long_press", "long_press_on":"long_press", "key_press":"press_key"})
KEYS = {"selector":"predicate", "ms":"timeout_ms", "milliseconds":"timeout_ms", "coordinate":"coords",
        "coordinates":"coords", "position":"coords", "point":"coords"}
PROPERTIES = {"enabled", "visible", "selected", "focused", "editable", "scrollable", "value", "text"}


def snake(key):
    return re.sub(r"(?<=[a-z0-9])(?=[A-Z])", "_", key).replace("-", "_").replace(" ", "_").lower()


def normalize(step):
    if not isinstance(step, dict):
        raise ValueError("Every step needs an action")
    out = {KEYS.get(snake(k), snake(k)): v for k,v in step.items()}
    if isinstance(out.get("action"), str):
        name = snake(out["action"])
        out["action"] = ALIASES.get(name, name)
    for k in {"predicate", "coords", "from_coords", "to_coords", "while", "until"}:
        if isinstance(out.get(k), dict):
            out[k] = {snake(name): value for name,value in out[k].items()}
    for k in {"then", "else", "body"}:
        if isinstance(out.get(k), list):
            out[k] = [normalize(item) for item in out[k]]
    return out


def coords(value):
    if isinstance(value, list) and len(value) == 2:
        value = dict(zip(("x", "y"), value))
    if not isinstance(value, dict) or len(value) != 2:
        raise ValueError("Coordinates require x and y")
    for axis in ("x", "y"):
        key = axis if axis in value else axis + "_percent"
        n = value.get(key)
        if type(n) not in {int, float} or not 0 <= n <= (100 if key.endswith("_percent") else 20000):
            raise ValueError(f"Invalid {axis} coordinate")
    return value


def predicate(value):
    if not isinstance(value, str) or not value:
        raise ValueError("Empty selector")
    if value.startswith("type:"):
        return {"type":value[5:]}
    if value.startswith("~"):
        return {"text_contains": value[1:]}
    if value.startswith("id:"):
        return {"id": value[3:]}
    return {"text": value}


def with_qualifiers(values):
    if not values:
        raise ValueError("Missing accessibility predicate")
    pred = predicate(values[0])
    for option in values[1:]:
        key, sep, arg = option.partition(":")
        if not sep or key not in {"type", "index"} or key in pred:
            raise ValueError("Use type:ROLE or index:N after a selector")
        pred[key] = int(arg) if key == "index" else arg
    return pred


def parse_line(line):
    words = shlex.split(line, comments=False)
    if not words:
        raise ValueError("Empty step")
    action = ALIASES.get(words[0], words[0])
    args = words[1:]
    step = {"action": action}
    policy = {}
    while args and args[-1].partition(":")[0] in {"on_fail", "retries", "retry_delay"}:
        key, _, value = args.pop().partition(":")
        if key == "on_fail":
            policy["strategy"] = value
        else:
            policy["max_retries" if key == "retries" else "retry_delay_ms"] = int(value)
    if policy:
        step["on_fail"] = policy
    if action == "wait_stable":
        action = "wait_for"
        step.update(action=action, stable=True)
    if action == "pinch":
        step["scale"] = float(args.pop()[6:]) if args and args[-1].startswith("scale:") else 0.5
    if action == "long_press" and args and args[-1].startswith("duration:"):
        step["duration_ms"] = int(args.pop()[9:])
    if action in SELECT and args and args[-1].startswith("timeout:"):
        step["timeout_ms"] = int(args.pop()[8:])
    if action == "wait_for" and not args:
        step["stable"] = True
    elif action in TOUCH and len(args) == 1 and re.fullmatch(r"[0-9.]+%?,[0-9.]+%?",args[0]):
        step["coords"] = parse_point(args[0])
    elif action == "swipe":
        step.update(parse_swipe(args))
    elif action == "scroll" and len(args) >= 3 and args[1] == "to":
        step["direction"] = args.pop(0)
        args.pop(0)
        if args[-1].startswith("max_scrolls:"):
            step["max_scrolls"] = int(args.pop().split(":",1)[1])
        step["to_element"] = {"predicate":with_qualifiers(args)}
    elif action == "assert_count" and len(args) >= 2 and args[-1].startswith("expected:"):
        step["expected"] = int(args.pop().split(":", 1)[1])
        step["predicate"] = with_qualifiers(args)
    elif action == "type" and len(args) == 4 and args[-1] == "clear" and args[1] in {"→","->"}:
        step.update(predicate=predicate(args[0]), text=args[2], clear_first=True)
    elif action == "clear" and len(args) <= 1:
        if args:
            step["predicate"] = predicate(args[0])
    elif action in SELECT and args:
        step["predicate"] = with_qualifiers(args)
    elif action == "type" and len(args) == 3 and args[1] in {"→", "->"}:
        step.update(predicate=predicate(args[0]), text=args[2])
    elif action == "delay" and len(args) == 1:
        step["duration_ms"] = int(args[0])
    elif action in FIELDS and len(FIELDS[action] - {"predicate"}) == 1 and len(args) == 1:
        step[next(iter(FIELDS[action] - {"predicate"}))] = args[0]
    elif action != "observe" or args:
        raise ValueError("Unsupported syntax or arguments")
    if action == "kill_app":
        step.setdefault("on_fail", {"strategy":"skip"})
    return step


def check_predicate(pred):
    if not isinstance(pred, dict) or not pred or set(pred) - {
        "id", "accessibility_id", "text", "text_contains", "label", "label_contains", "type", "index"
    } or set(pred) == {"index"}:
        raise ValueError("Unsupported or empty accessibility predicate")
    for key, value in pred.items():
        if key == "index":
            if type(value) is not int or value < 0:
                raise ValueError("Use a nonnegative selector index")
        elif not isinstance(value, str) or not value:
            raise ValueError("Selector values must be nonempty strings")


def validate(step, depth=0):
    if not isinstance(step, dict) or not isinstance(step.get("action"), str):
        raise ValueError("Every step needs an action")
    action = step["action"]
    if "on_fail" in step:
        check_policy(step["on_fail"])
    if "timeout_ms" in step and (type(step["timeout_ms"]) is not int or not 0 <= step["timeout_ms"] <= 120000):
        raise ValueError("Invalid timeout_ms")
    if "id" in step and (not isinstance(step["id"], str) or not step["id"]):
        raise ValueError("Invalid step id")
    if step.get("context") == "web" and action in {"if_exists","repeat"}:
        return check_block(step, validate, check_css, depth)
    if step.get("context") == "web" or action == "select_web_context":
        return validate_web(step)
    if step.get("context","native") != "native":
        raise ValueError("Unknown step context")
    if action in {"if_exists", "repeat"}:
        return check_block(step, validate, check_predicate, depth)
    if action == "swipe":
        return validate_swipe(step, coords)
    if action not in FIELDS:
        raise ValueError(f"Unsupported action {action}")
    allowed = FIELDS[action] | {"action", "on_fail", "id", "context", "timeout_ms"}
    required = set(FIELDS[action])
    if action == "wait_for":
        allowed.update({"stable", "poll_interval_ms"})
        if type(step.get("stable", False)) is not bool or type(step.get("poll_interval_ms",300)) is not int or not 1 <= step.get("poll_interval_ms",300) <= 120000:
            raise ValueError("Invalid wait options")
        if step.get("stable") and step.get("predicate"):
            raise ValueError("Use a predicate or a stable wait")
        required.discard("predicate")
    if action == "scroll" and "to_element" in step:
        allowed.update({"to_element", "max_scrolls"})
        target = step["to_element"]
        if not isinstance(target, dict) or set(target) != {"predicate"}:
            raise ValueError("scroll to_element requires a predicate")
        check_predicate(target["predicate"])
        if type(step.get("max_scrolls",10)) is not int or not 1 <= step.get("max_scrolls",10) <= 100:
            raise ValueError("Invalid max_scrolls")
    if action == "long_press":
        allowed.add("duration_ms")
    if action == "pinch":
        allowed.add("scale")
        if type(step.get("scale",2)) not in {int, float} or not 0 < step.get("scale",2) <= 10:
            raise ValueError("Invalid pinch scale")
    if action in TOUCH:
        allowed.add("coords")
        if "coords" in step:
            if "predicate" in step:
                raise ValueError("Specify a predicate or coords")
            step["coords"] = coords(step["coords"])
            required.remove("predicate")
    if action == "clear":
        allowed.add("predicate")
    if action == "type":
        required.discard("predicate")
        allowed.add("clear_first")
        if type(step.get("clear_first", False)) is not bool:
            raise ValueError("Invalid clear_first")
    if set(step) - allowed:
        raise ValueError(f"Unsupported {action} options: {', '.join(sorted(set(step) - allowed))}")
    if not required.issubset(step):
        raise ValueError(f"Missing {action} argument")
    if "predicate" in step:
        check_predicate(step["predicate"])
    if "duration_ms" in step and (type(step["duration_ms"]) is not int or not 0 <= step["duration_ms"] <= 120000):
        raise ValueError("Invalid duration_ms")
    if action == "assert_count" and (type(step["expected"]) is not int or step["expected"] < 0):
        raise ValueError("Invalid expected count")
    if action == "assert_property" and step["property"] not in PROPERTIES:
        raise ValueError("Unsupported accessibility property")
    for key in required - {"duration_ms", "predicate", "expected", "expected_value"}:
        if not isinstance(step[key], str) or not step[key]:
            raise ValueError(f"Invalid {key}")
    if action == "navigate" and step["target"] not in {"home","back","recent_apps"} and urlsplit(step["target"]).scheme not in {"http","https"}:
        raise ValueError("Invalid navigation target")
    if action in {"open_app", "kill_app"} and not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", step["bundle_id"]):
        raise ValueError("Invalid app identifier")
    if action == "open_link" and (not urlsplit(step["url"]).scheme or any(ord(c)<32 for c in step["url"])):
        raise ValueError("Invalid URL")
    if action == "scroll" and step["direction"] not in {"up", "down", "left", "right"}:
        raise ValueError("Invalid scroll direction")
    if action == "button" and step["button"] not in {"home", "back", "recents", "lock", "side-button", "siri"}:
        raise ValueError("Invalid hardware button")
    return step


def parse(path, platform=None, params=None):
    source = path.read_text(encoding="utf-8")
    if path.suffix.lower() == ".json" or (path.suffix.lower() == ".mob" and source.lstrip().startswith("{")):
        numbered = json_source(source, params or {}, normalize)
    else:
        numbered = text_source(path, source, platform, params or {}, parse_line, with_qualifiers)
    if not 1 <= len(numbered) <= 1000:
        raise ValueError("Provide 1 to 1000 steps")
    result = []
    for i, value in numbered:
        try:
            result.append((i, validate(value)))
        except (TypeError, ValueError) as error:
            raise ValueError(f"Step {i}: {error}") from error
    return result


async def ui(run, device):
    if device_kind(device) == "android":
        from workflow_android import hierarchy
        return await hierarchy(run, target_id(device))
    blob = json.loads(await run("sim-use", "ui", "--device", target_id(device), "--json", "--no-raw"))
    data = blob["data"]
    if not isinstance(data.get("entries"), list):
        raise ValueError("UI backend returned no accessibility entries")
    return data


def selected(entries, pred):
    def accepts(entry):
        for key, value in pred.items():
            if key == "index":
                continue
            if key in {"id", "accessibility_id"}:
                if value not in {entry.get("uniqueId"), entry.get("identifier"), entry.get("id")}:
                    return False
            elif key == "type":
                if entry.get("role", "").casefold() != value.casefold() and entry.get("role", "").split(".")[-1].casefold() != value.casefold():
                    return False
            else:
                fields = [entry.get("label", "")]
                if key in {"text", "text_contains"}:
                    fields.append(entry.get("value", ""))
                if key.endswith("_contains"):
                    if not any(value in str(field) for field in fields):
                        return False
                elif value not in fields:
                    return False
        return True
    rows = [entry for entry in entries if accepts(entry)]
    if "index" in pred:
        index = pred["index"]
        return rows[index:index + 1]
    return rows


def matches(entries, pred):
    return bool(selected(entries, pred))


async def execute(run, device, step):
    action = step["action"]
    serial = target_id(device)

    async def sim(*args, **kwargs):
        if device_kind(device) == "android":
            from device_backend import adb
            if args[0] in {"tap","long-press"} and "-x" in args:
                x,y = (str(round(float(args[args.index(flag)+1]))) for flag in ("-x","-y"))
                if args[0] == "tap":
                    return await run(adb(), "-s",serial,"shell","input","tap",x,y)
                duration = float(args[args.index("--duration")+1])*1000 if "--duration" in args else 800
                return await android_swipe(run,serial,x,y,x,y,duration)
            if args[0] == "swipe":
                start,end = (args[args.index(flag)+1].split(",") for flag in ("--from","--to"))
                return await android_swipe(run, serial, *start, *end, 1000*float(args[args.index("--duration")+1]))
            if args[0] == "button" and args[1] in {"home","back","recents","lock"}:
                code = {"home":"3", "back":"4", "recents":"187", "lock":"26"}[args[1]]
                return await run(adb(),"-s",serial,"shell","input","keyevent",code)
            if args[0] == "gesture" and args[1].startswith("scroll-"):
                direction = {"down":"up","up":"down","left":"right","right":"left"}[args[1][7:]]
                return await swipe(sim, (await ui(run,device))["screen"], {"direction":direction})
        elif device_kind(device) == "simulator" and args[:2] == ("button", "recents"):
            return await open_ios_app_switcher(run, device)
        return await run("sim-use", *args, "--device", serial, **kwargs)

    if action == "wait_for" and "predicate" not in step:
        timeout = step.get("timeout_ms",10000)/1000
        deadline = time.monotonic() + timeout
        before = (await ui(run, device))["entries"]
        while time.monotonic() < deadline:
            await asyncio.sleep(min(step.get("poll_interval_ms",300)/1000, max(0,deadline-time.monotonic())))
            after = (await ui(run,device))["entries"]
            if after == before:
                return {"stable":True}
            before = after
        if "on_fail" in step:
            raise ValueError("Screen did not become stable")
        return {"stable":False}
    if action in {"wait_for", "assert_exists", "assert_not_exists"}:
        timeout = step.get("timeout_ms", 10000 if action == "wait_for" else 0) / 1000
        deadline = time.monotonic() + timeout
        while True:
            found = matches((await ui(run, device))["entries"], step["predicate"])
            if found == (action != "assert_not_exists"):
                return
            if time.monotonic() >= deadline:
                raise ValueError(f"{action} failed for {step['predicate']}")
            await asyncio.sleep(min(step.get("poll_interval_ms",300)/1000, max(0, deadline - time.monotonic())))
    if action in {"assert_count", "assert_property"}:
        rows = selected((await ui(run, device))["entries"], step["predicate"])
        if action == "assert_count":
            if len(rows) != step["expected"]:
                raise ValueError(f"Expected {step['expected']} matches, found {len(rows)}")
            return {"match_count": len(rows)}
        if len(rows) != 1:
            raise ValueError(f"Expected one accessibility match, found {len(rows)}")
        entry = rows[0]
        prop = step["property"]
        states = entry.get("states", [])
        if prop == "text":
            actual = entry.get("label", "")
        elif prop == "value":
            actual = entry.get("value", "")
        elif prop == "enabled":
            actual = "disabled" not in states
        elif prop == "visible":
            actual = "hidden" not in states and "offscreen" not in states
        elif prop == "editable":
            actual = "editable" in states or entry.get("role","").lower() in {"textfield", "securetextfield", "edittext", "textview"}
        else:
            actual = prop in states
        if actual != step["expected_value"]:
            raise ValueError(f"Expected {prop}={step['expected_value']!r}, got {actual!r}")
        return {"property_value": actual}
    duration = ["--duration",str(step["duration_ms"]/1000)] if action == "long_press" and "duration_ms" in step else []
    if "coords" in step or action in {"double_tap","two_finger_tap","pinch"}:
        if "coords" in step:
            point = step["coords"]
            screen = (await ui(run, device))["screen"] if any(k.endswith("_percent") for k in point) else {}
            x = point["x"] if "x" in point else screen["width"] * point["x_percent"] / 100
            y = point["y"] if "y" in point else screen["height"] * point["y_percent"] / 100
        else:
            rows = selected((await ui(run,device))["entries"],step["predicate"])
            if len(rows) != 1 or not rows[0].get("frame"):
                raise ValueError(f"Expected one element with screen bounds, found {len(rows)}")
            frame = rows[0]["frame"]
            x, y = frame["x"] + frame["width"]/2, frame["y"] + frame["height"]/2
        if action == "pinch":
            scale = step.get("scale",2)
            await sim("gesture", "pinch-in" if scale < 1 else "pinch-out", "--scale", str(scale),
                      "--center-x", str(x), "--center-y", str(y))
        elif action in {"double_tap","two_finger_tap"}:
            await compound_tap(run, device, action.replace("_","-"), x, y)
        else:
            await sim("tap" if action == "tap" else "long-press", "-x", str(x), "-y", str(y), *duration)
        return
    if action in {"tap", "long_press", "type", "clear"} and "predicate" in step:
        if device_kind(device) == "android":
            from device_backend import adb
            rows = selected((await ui(run,device))["entries"], step["predicate"])
            if len(rows) != 1 or not rows[0].get("frame"):
                raise ValueError(f"Expected one Android target with bounds, found {len(rows)}")
            f = rows[0]["frame"]
            x,y = str(round(f["x"]+f["width"]/2)),str(round(f["y"]+f["height"]/2))
            args = ["swipe",x,y,x,y,str(step.get("duration_ms",800))] if action == "long_press" else ["tap",x,y]
            await run(adb(),"-s",serial,"shell","input",*args)
            if action in {"tap","long_press"}:
                return
            step = {k:v for k,v in step.items() if k != "predicate"}
            return await execute(run,device,step)
        pred = step["predicate"]
        key, value = next(iter(pred.items()))
        command = "long-press" if action == "long_press" else "tap"
        if len(pred) == 1 and key in PREDICATES:
            await sim(command, PREDICATES[key], value, *duration)
        else:
            rows = selected((await ui(run, device))["entries"], pred)
            if len(rows) != 1 or not rows[0].get("aliases", {}).get("at"):
                raise ValueError(f"Expected one target with a screen alias, found {len(rows)}")
            await sim(command, "@" + str(rows[0]["aliases"]["at"]), *duration)
    if action == "clear" or step.get("clear_first"):
        await clear_text(run, device)
    if action == "type" and device_kind(device) == "android" and step["text"].isascii() and step["text"].isprintable():
        from android_ui import enter_text
        return await enter_text(run,serial,step["text"])
    if action in {"type", "paste"}:
        await sim(action, "--stdin", input_data=step["text"].encode())
    elif action == "button":
        await sim("button", step["button"])
    elif action == "swipe":
        await swipe(sim, (await ui(run,device))["screen"], step)
    elif action == "scroll":
        if "to_element" not in step:
            await sim("gesture", "scroll-" + step["direction"])
            return
        pred = step["to_element"]["predicate"]
        previous = None
        for count in range(step.get("max_scrolls",10)+1):
            rows = (await ui(run,device))["entries"]
            if matches(rows,pred):
                return {"scrolls":count}
            if rows == previous or count == step.get("max_scrolls",10):
                raise ValueError(f"Scroll did not reach {pred}")
            previous = rows
            await sim("gesture", "scroll-" + step["direction"])
    elif action == "delay":
        await asyncio.sleep(step["duration_ms"] / 1000)
    elif action == "observe":
        await ui(run, device)
    elif action in {"open_app", "kill_app"}:
        await app_action(run, device, "launch" if action == "open_app" else "terminate", step["bundle_id"])
    elif action == "press_key":
        await press_key(run, device, step["key"])
    elif action == "navigate":
        dest = step["target"]
        if dest == "back" and device_kind(device) != "android":
            raise ValueError("Back navigation requires Android")
        if dest == "recent_apps" and device_kind(device) == "iphone":
            raise ValueError("Recent apps navigation requires a simulator or an Android device")
        if dest in {"home","back","recent_apps"}:
            await sim("button", "recents" if dest == "recent_apps" else dest)
        else:
            await execute(run, device, {"action":"open_link","url":dest})
    elif action == "open_link":
        if device_kind(device) == "android":
            from os import environ
            adb = environ.get("SIM_USE_ADB") or tool_path("adb") or "adb"
            await run(adb, "-s", serial, "shell", "am", "start", "-a", "android.intent.action.VIEW",
                      "-d", shlex.quote(step["url"]))
        else:
            await run("xcrun", "simctl", "openurl", serial, step["url"])
