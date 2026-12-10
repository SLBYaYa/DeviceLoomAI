"""Convert workflow screen-unit gestures to sim-use's visual coordinate space."""
DIRECTION = {"up": (0, -1), "down": (0, 1), "left": (-1, 0), "right": (1, 0)}
DISTANCE = {"short": 0.25, "small": 0.25, "medium": 0.5, "page": 0.75, "large": 0.75, "full": 0.75}


def parse_point(value):
    parts = value.split(",")
    if len(parts) != 2:
        raise ValueError("Coordinates require x,y")
    return {axis + ("_percent" if v.endswith("%") else ""): float(v.rstrip("%"))
            for axis, v in zip(("x", "y"), parts)}


def parse_swipe(args):
    step = {}
    for token in args:
        key, sep, val = token.partition(":")
        if not sep and token in DIRECTION:
            field, value = "direction", token
        elif sep and key == "distance":
            field, value = key, val
        elif sep and key == "duration":
            field, value = "duration_ms", int(val)
        elif sep and key in {"from", "to"}:
            field, value = key + "_coords", parse_point(val)
        else:
            raise ValueError("Unsupported swipe option")
        if field in step:
            raise ValueError("Duplicate swipe option")
        step[field] = value
    return step


def validate_swipe(step, coords):
    allowed = {"action", "id", "context", "on_fail", "timeout_ms", "duration_ms"}
    if "direction" in step:
        allowed.update({"direction", "distance"})
        if step["direction"] not in DIRECTION or step.get("distance", "medium") not in DISTANCE:
            raise ValueError("Unknown swipe direction or distance")
    else:
        allowed.update({"from_coords", "to_coords"})
        for key in ("from_coords", "to_coords"):
            step[key] = coords(step.get(key))
    if set(step) - allowed or type(step.get("duration_ms",300)) is not int or not 1 <= step.get("duration_ms",300) <= 20000:
        raise ValueError("Invalid swipe arguments")
    return step


async def swipe(sim, screen, step):
    def point(value):
        return tuple(value[axis] if axis in value else size*value[axis+"_percent"]/100
                     for axis,size in (("x",screen["width"]), ("y",screen["height"])))
    if "direction" in step:
        factor = DISTANCE[step.get("distance", "medium")]
        dx, dy = DIRECTION[step["direction"]]
        start = point({"x_percent":50-50*dx*factor, "y_percent":50-50*dy*factor})
        end = point({"x_percent":50+50*dx*factor, "y_percent":50+50*dy*factor})
    else:
        start, end = point(step["from_coords"]), point(step["to_coords"])
    await sim("swipe", "--from", f"{start[0]},{start[1]}", "--to", f"{end[0]},{end[1]}",
              "--duration", str(step.get("duration_ms",300)/1000), "--coordinate-space", "ui")
