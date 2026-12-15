"""Validated, capture-session-scoped rules for local simulator debugging."""
import json
from pathlib import Path
import re
from tempfile import NamedTemporaryFile
from uuid import UUID, uuid4

from devices import canonical_device

RULE_LIMIT = 24
FIXTURE_LIMIT = 64 * 1024
RULE_FILE = "debug-rules.json"
ACTION_DIRECTORY = "debug-breakpoints"


def write_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False) as handle:
        temp = Path(handle.name)
        json.dump(value, handle, ensure_ascii=False)
    try:
        temp.replace(path)
    finally:
        temp.unlink(missing_ok=True)


def response_spec(value):
    status = int(value.get("status", 200))
    body = value.get("body", "")
    media = value.get("media", "application/json")
    if not 200 <= status <= 599 or not isinstance(body, str) or len(body.encode()) > FIXTURE_LIMIT:
        raise ValueError("请使用 200–599 状态码及不超过 64 KiB 的本地正文。")
    if not isinstance(media, str) or len(media) > 120 or not re.fullmatch(r"[ -~]+", media):
        raise ValueError("响应类型格式无效。")
    if status in (204, 205, 304) and body:
        raise ValueError("该状态码不应包含响应正文。")
    return {"status": status, "body": body, "media": media}


def validate_rule(value):
    device = canonical_device(value["device"])
    method = value["method"].upper()
    host = value["host"].strip().lower().rstrip(".")
    path = value["path"]
    kind = value["kind"]
    if not re.fullmatch(r"[A-Z]{1,20}", method) or method in ("CONNECT", "TRACE") or not re.fullmatch(r"[a-z0-9][a-z0-9.-]{0,251}", host):
        raise ValueError("请选择有效的设备、具体域名和 HTTP 方法。")
    if not path.startswith("/") or len(path) > 4096 or any(char.isspace() or char in "?#" for char in path):
        raise ValueError("请填写精确接口路径，查询参数可在抓包详情查看。")
    if kind not in ("mock", "delay", "requestPause", "responsePause"):
        raise ValueError("未知调试规则。")
    rule = {"id": str(UUID(value["id"])) if value.get("id") else str(uuid4()), "device": device,
            "host": host, "method": method, "path": path, "kind": kind}
    if kind == "mock":
        rule["response"] = response_spec(value)
    if kind == "delay":
        delay = int(value.get("delayMs", 0))
        if not 20 <= delay <= 10000:
            raise ValueError("模拟延迟须为 20–10000 ms。")
        rule["delayMs"] = delay
    return rule


def update_rules(root, pid, payload):
    path = root / RULE_FILE
    current = json.loads(path.read_text()) if path.is_file() else {}
    rules = current.get("rules", []) if current.get("pid") == pid else []
    if payload.get("remove"):
        rule_id = str(UUID(payload["remove"]))
        rules = [item for item in rules if item["id"] != rule_id]
    elif payload.get("clear"):
        rules = []
    else:
        rule = validate_rule(payload["rule"])
        rules = [item for item in rules if item["id"] != rule["id"]]
        if len(rules) >= RULE_LIMIT:
            raise ValueError("每个抓包会话最多 24 条规则。")
        if any(all(item[key] == rule[key] for key in ("device", "host", "method", "path", "kind")) for item in rules):
            raise ValueError("该设备和接口已经有一条同类型规则。")
        rules.append(rule)
    write_json(path, {"pid": pid, "rules": rules})
    return {"rules": [public_rule(item) for item in rules]}


def public_rule(rule):
    return {key: value for key, value in rule.items() if key != "response"} | (
        {"status": rule["response"]["status"]} if "response" in rule else {})


def breakpoint_action(root, pid, payload):
    decision = payload["decision"]
    if decision not in ("continue", "mock", "reject", "editRequest"):
        raise ValueError("未知断点操作。")
    token = str(UUID(payload["id"]))
    result = {"pid": pid, "id": token, "decision": decision}
    if decision == "mock":
        result["response"] = response_spec(payload)
    elif decision == "editRequest":
        value = response_spec({"body": payload.get("body", ""), "media": payload.get("media", "application/json")})
        result.update(body=value["body"], media=value["media"])
    write_json(root / ACTION_DIRECTORY / (token + ".json"), result)
    return {"accepted": True}
