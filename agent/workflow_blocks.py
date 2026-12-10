"""Bounded control flow and failure strategies shared by text and JSON workflows."""
import asyncio
import shlex


def bounded(value, maximum, field, minimum=0):
    if type(value) is not int or not minimum <= value <= maximum:
        raise ValueError(f"{field} must be an integer from {minimum} to {maximum}")
    return value


def check_policy(policy):
    if not isinstance(policy, dict):
        raise ValueError("Invalid failure strategy")
    strategy = policy.get("strategy", "abort")
    extra = set(policy) - {"strategy"}
    if strategy == "retry":
        extra -= {"max_retries", "retry_delay_ms", "fallback_strategy"}
        bounded(policy.get("max_retries", 3), 10, "max_retries")
        bounded(policy.get("retry_delay_ms", 1000), 30000, "retry_delay_ms")
        if policy.get("fallback_strategy", {}) not in ({}, {"strategy":"abort"}, {"strategy":"skip"}):
            raise ValueError("Retry fallback must abort or skip")
    elif strategy not in {"abort", "skip"}:
        raise ValueError("Unsupported failure strategy")
    if extra:
        raise ValueError("Unexpected failure strategy options")


def read_blocks(lines, parse_line, predicate):
    """Parse nested, newline-delimited braces and retain top-level source line numbers."""
    def block(index, depth):
        if depth > 10:
            raise ValueError("Blocks may nest up to 10 levels")
        result = []
        while index < len(lines):
            number, text = lines[index]
            if text in {"}", "} else {"}:
                break
            try:
                if not text.endswith(" {"):
                    result.append((number, parse_line(text)))
                    index += 1
                    continue
                words = shlex.split(text[:-1])
                is_repeat = words[0] == "repeat"
                if len(words) >= 2 and words[0] == "if_exists":
                    step = {"action":"if_exists", "predicate":predicate(words[1:])}
                elif is_repeat and len(words) == 3 and words[2] == "times":
                    step = {"action":"repeat", "times":int(words[1])}
                elif is_repeat and len(words) >= 3 and words[1] in {"until", "while"}:
                    limit = int(words.pop()[4:]) if words[-1].startswith("max:") else 100
                    step = {"action":"repeat", words[1]:predicate(words[2:]), "max_iterations":limit}
                else:
                    raise ValueError("Unknown block header")
                nested, index = block(index + 1, depth + 1)
                step["body" if is_repeat else "then"] = [s for _, s in nested]
                if not is_repeat and index < len(lines) and lines[index][1] == "} else {":
                    nested, index = block(index + 1, depth + 1)
                    step["else"] = [s for _, s in nested]
                if index >= len(lines) or lines[index][1] != "}":
                    raise ValueError("Missing closing brace")
                result.append((number, step))
                index += 1
            except (IndexError, ValueError) as error:
                raise ValueError(f"Step {number}: {error}") from error
        return result, index
    top, end = block(0, 0)
    if end != len(lines):
        raise ValueError(f"Step {lines[end][0]}: Unexpected closing brace")
    return top


def check_block(step, validate, check_predicate, depth):
    if depth > 10:
        raise ValueError("Blocks may nest up to 10 levels")
    action = step["action"]
    keys = {"action", "on_fail", "timeout_ms", "id", "context"}
    bounded(step.get("timeout_ms", 120000), 120000, "timeout_ms", 1)
    if action == "if_exists":
        keys.update(("predicate", "then", "else"))
        check_predicate(step.get("predicate"))
        groups = [step.get("then"), step.get("else", [])]
    else:
        keys.update(("times", "until", "while", "max_iterations", "body"))
        options = set(step).intersection({"times","until","while"})
        if len(options) != 1:
            raise ValueError("repeat requires exactly one of times, while or until")
        mode = options.pop()
        if mode == "times":
            times = step["times"]
            step["times"] = bounded(int(times) if isinstance(times, str) and times.isdecimal() else times,
                                    100, "times")
        else:
            check_predicate(step[mode])
        bounded(step.get("max_iterations", 100), 100, "max_iterations", 1)
        groups = [step.get("body")]
    if set(step) - keys:
        raise ValueError("Unsupported block options")
    for group in groups:
        if not isinstance(group, list):
            raise ValueError("A block body must be a list")
        for item in group:
            validate(item, depth + 1)
    return step


async def run_step(run, device, step, execute, ui, matches, budget=None, web_present=None):
    remaining = budget if budget is not None else [1000]
    def charge():
        if remaining[0] < 1:
            raise ValueError("Block exceeded its action limit")
        remaining[0] -= 1
    async def present(pred):
        if step.get("context") == "web":
            if web_present is None:
                raise ValueError("No selected mobile web page")
            return await web_present(pred)
        return matches((await ui(run, device))["entries"], pred)
    async def group(items):
        for item in items:
            await run_step(run, device, item, execute, ui, matches, remaining, web_present)
    async def once():
        charge()
        if step["action"] == "if_exists":
            await group(step["then"] if await present(step["predicate"]) else step.get("else", []))
        elif step["action"] == "repeat":
            if "times" in step:
                for _ in range(step["times"]):
                    await group(step["body"])
                return
            mode = "while" if "while" in step else "until"
            for i in range(step.get("max_iterations", 100) + 1):
                if await present(step[mode]) != (mode == "while"):
                    return
                if i == step.get("max_iterations", 100):
                    raise ValueError("Repeat reached max_iterations")
                await group(step["body"])
        else:
            return await execute(run, device, step)
    policy = step.get("on_fail", {})
    retry = policy.get("strategy") == "retry"
    count = policy.get("max_retries", 3) + 1 if retry else 1
    for attempt in range(1, count + 1):
        try:
            if step["action"] in {"if_exists", "repeat"}:
                result = await asyncio.wait_for(once(), step.get("timeout_ms", 120000) / 1000)
            elif step.get("timeout_ms", 0) and step["action"] not in {"wait_for","assert_exists","assert_not_exists"}:
                result = await asyncio.wait_for(once(), step["timeout_ms"]/1000)
            else:
                result = await once()
            return {"status":"passed", "attempts":attempt, **({"result": result} if result is not None else {})}
        except (ValueError, OSError, TimeoutError) as error:
            if attempt < count:
                await asyncio.sleep(policy.get("retry_delay_ms", 1000) / 1000)
                continue
            fallback = policy.get("fallback_strategy", {}) if retry else policy
            if fallback.get("strategy") == "skip":
                return {"status":"skipped", "attempts":attempt, "error":str(error) or type(error).__name__}
            raise
