"""Expand declared parameters and platform sections before executing a workflow."""
import json
import re
import shlex

from workflow_blocks import read_blocks

NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
PARAM = re.compile(r"#\s*Param:\s*([A-Za-z_][A-Za-z0-9_]*)(?:\s*=\s*(.*))?", re.I)
VARIABLE = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}")


def expand(value, params):
    if isinstance(value, list):
        return [expand(item, params) for item in value]
    if isinstance(value, dict):
        return {key: expand(item, params) for key, item in value.items()}
    if isinstance(value, str):
        def replace(match):
            name = match[1]
            if name not in params or params[name] in (None, ""):
                raise ValueError(f"Provide a value for parameter {name}")
            return str(params[name])
        return VARIABLE.sub(replace, value)
    return value


def bind(defaults, overrides):
    if not isinstance(defaults, dict) or any(not NAME.fullmatch(k) for k in defaults):
        raise ValueError("Invalid workflow parameter declarations")
    if not isinstance(overrides, dict) or set(overrides) - set(defaults):
        raise ValueError("Unexpected parameters supplied to workflow")
    values = {**defaults, **overrides}
    if any(value is not None and type(value) not in (str, bool, float, int) for value in values.values()):
        raise ValueError("Workflow parameters must be scalar values")
    return values


def json_source(source, overrides, normalize):
    spec = json.loads(source)
    if not isinstance(spec, dict) or set(spec) - {"steps", "version", "on_fail", "params", "mode", "defaults"}:
        raise ValueError("Unsupported workflow document")
    if spec.get("mode", "deterministic") != "deterministic":
        raise ValueError("This workflow runner supports deterministic mode")
    defaults = spec.get("defaults", {})
    if not isinstance(defaults, dict) or set(defaults) - {"timeout_ms"}:
        raise ValueError("Unsupported workflow defaults")
    policy = spec.get("on_fail", {})
    from workflow_blocks import check_policy
    check_policy(policy)
    params = bind(spec.get("params", {}), overrides)
    steps = spec.get("steps")
    if not isinstance(steps, list):
        raise ValueError("Provide a steps array")
    result = []
    for i, step in enumerate(expand(steps, params), 1):
        if not isinstance(step, dict):
            raise ValueError(f"Step {i}: each step must be an object")
        normalized = normalize(step)
        result.append((i, {**defaults, **({"on_fail": policy} if policy else {}), **normalized}))
    return result


def text_source(path, source, platform, overrides, parse_line, predicate, seen=(), budget=None):
    if path in seen or len(seen) >= 10:
        raise ValueError("Recursive or excessively nested run include")
    budget = [1000] if budget is None else budget
    active = None
    defaults = {}
    lines = []
    for i, raw in enumerate(source.splitlines(), 1):
        line = raw.strip()
        gate = re.fullmatch(r"#\s*(ios|android|end)", line, re.I)
        if gate:
            name = gate[1].lower()
            if name == "end":
                if active is None:
                    raise ValueError(f"Line {i}: unmatched platform end")
                active = None
            else:
                if active is not None or platform not in {"ios", "android"}:
                    raise ValueError(f"Line {i}: platform block needs a target and cannot nest")
                active = name
        elif line and active in (None, platform):
            declaration = PARAM.fullmatch(line)
            if declaration:
                if declaration[1] in defaults:
                    raise ValueError(f"Line {i}: duplicate parameter")
                defaults[declaration[1]] = declaration[2]
            elif re.match(r"#\s*(Param|Alerts):", line, re.I):
                raise ValueError(f"Line {i}: unsupported workflow directive")
            elif not line.startswith("#"):
                budget[0] -= 1
                if budget[0] < 0:
                    raise ValueError("Provide up to 1000 expanded source lines")
                lines.append((i, line))
    if active is not None:
        raise ValueError("Unclosed platform block")
    params = bind(defaults, overrides)
    def parse(line):
        if line.startswith("run "):
            words = shlex.split(line)
            child = (path.parent / words[1]).resolve()
            if child.suffix.lower() != ".mob" or not child.is_file():
                raise ValueError("run requires an existing .mob file")
            bindings = {}
            for assignment in words[2:]:
                key, sep, value = assignment.partition("=")
                if not sep or not NAME.fullmatch(key) or key in bindings:
                    raise ValueError("Use unique name=value parameters after run")
                bindings[key] = expand(value, params)
            steps = text_source(child, child.read_text(encoding="utf-8"), platform, bindings, parse_line,
                                predicate, (*seen, path), budget)
            return {"action": "repeat", "times": 1, "body": [step for _, step in steps]}
        return expand(parse_line(line), params)
    return read_blocks(lines, parse, lambda words: expand(predicate(words), params))
