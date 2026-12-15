"""Local capture archives, request export, and the desktop request editor."""
import argparse
from collections import defaultdict
from datetime import datetime
import json
import math
from pathlib import Path
import re
import shlex
import signal
import sqlite3
import sys
import time
from types import SimpleNamespace
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener
from uuid import UUID, uuid4

import network_capture as capture
import capture_rules
import issue_annotations

ARCHIVE_LIMIT = 32 * 1024 * 1024
TOKEN = re.compile(r"[!#$%&'*+\-.^_\x60|~0-9A-Za-z]+")
TRANSPORT_HEADERS = {"host", "content-length", "connection", "transfer-encoding", "accept-encoding",
                     "content-encoding", "keep-alive", "upgrade", "proxy-connection", "te", "trailer"}


def request_url(value):
    url = urlsplit(value)
    if url.scheme not in ("http", "https") or not url.hostname or url.username is not None or url.fragment \
            or any(char.isspace() or ord(char) < 32 for char in value) or len(value) > 24000:
        raise ValueError("请输入完整的 HTTP 或 HTTPS URL。")
    _ = url.port
    return url


def validated_method(method):
    if not TOKEN.fullmatch(method) or len(method) > 32 or method.upper() in ("CONNECT", "TRACE"):
        raise ValueError("此 HTTP 方法不可用于请求编辑器。")
    return method


def header_parts(line):
    name, sep, value = line.partition(":")
    if not sep or not TOKEN.fullmatch(name.strip()) or any(ord(char) < 32 and char != "\t" or ord(char) == 127 for char in value):
        raise ValueError("请求头须为单行「名称: 值」。")
    return name.strip(), value.strip()


def export_request(row):
    if row.get("kind") not in ("http", "error"):
        raise ValueError("选择一条已读取详情的 HTTP 请求。")
    request_url(row["url"])
    warnings = []
    headers = []
    sanitized = capture.REDACTED in row["url"] or "%5bredacted%5d" in row["url"].lower()
    for pair in row["requestHeaders"]:
        name, value = pair["name"], pair["value"]
        if capture.secret(name) or capture.REDACTED in value:
            sanitized = True
            continue
        if name.lower() not in TRANSPORT_HEADERS:
            headers.append({"name": name, "value": value})
    data = row["requestBody"]
    body = data.get("text") or ""
    if data.get("format") == "omitted" or "\0" in body:
        warnings.append("请求正文未完整采集，请补上原始正文。")
        body = ""
    if sanitized or capture.REDACTED in body:
        warnings.append("敏感字段已脱敏。调试需要鉴权时请自行补齐。")
    media = row.get("requestMediaType")
    if body and media and not any(h["name"].lower() == "content-type" for h in headers):
        headers.append({"name": "Content-Type", "value": media})
    return {"url": row["url"], "method": validated_method(row["method"]), "headers": headers, "body": body, "warnings": warnings}


def swift_literal(value):
    escapes = {"\\": "\\\\", '"': '\\"', "\n": "\\n", "\r": "\\r", "\t": "\\t"}
    return '"' + "".join(escapes.get(char, f"\\u{{{ord(char):x}}}" if ord(char) < 32 or char in "\u2028\u2029" else char)
                         for char in value) + '"'


def snippets(row):
    draft = export_request(row)
    args = ["curl", "--globoff", "--request", draft["method"], "--url", draft["url"]]
    if draft["method"].upper() == "HEAD":
        args.append("--head")
    for pair in draft["headers"]:
        name, value = header_parts(pair["name"] + ": " + pair["value"])
        args.extend(["--header", f"{name}: {value}" if value else name + ";"])
    prefix = ""
    if draft["body"]:
        # stdin keeps a captured leading @ literal and preserves trailing newlines.
        prefix = shlex.join(["printf", "%s", draft["body"]]) + " | "
        args.extend(["--data-binary", "@-"])
    options = {"method": draft["method"], "headers": [[h["name"], h["value"]] for h in draft["headers"]]}
    fetch = None
    if not draft["body"] or draft["method"].upper() not in ("GET", "HEAD"):
        if draft["body"]:
            options["body"] = draft["body"]
        fetch = f"const response = await fetch({json.dumps(draft['url'], ensure_ascii=False)}, {json.dumps(options, ensure_ascii=False, indent=2)});"
    python = f"import httpx\n\nresponse = httpx.request({draft['method']!r}, {draft['url']!r}, headers={options['headers']!r}"
    if draft["body"]:
        python += f", content={draft['body']!r}.encode('utf-8')"
    python += ")\nprint(response.status_code, response.text)"
    swift = ["import Foundation", "", f"var request = URLRequest(url: URL(string: {swift_literal(draft['url'])})!)",
             f"request.httpMethod = {swift_literal(draft['method'])}"]
    swift.extend(f"request.addValue({swift_literal(value)}, forHTTPHeaderField: {swift_literal(key)})"
                 for key, value in options["headers"])
    if draft["body"]:
        swift.append(f"request.httpBody = Data({swift_literal(draft['body'])}.utf8)")
    swift.append("let (data, response) = try await URLSession.shared.data(for: request)")
    return {**draft, "curl": prefix + shlex.join(args), "fetch": fetch, "python": python, "swift": "\n".join(swift),
            "originalStatus": row["status"], "originalDurationMs": row["durationMs"]}


def import_curl(command):
    if len(command.encode()) > capture.BODY_LIMIT * 2:
        raise ValueError("cURL 命令过大。")
    tokens = shlex.split(command)
    piped = None
    if tokens[:2] == ["printf", "%s"] and tokens[3:5] == ["|", "curl"]:
        piped, tokens = tokens[2], tokens[4:]
    if not tokens or tokens.pop(0) != "curl":
        raise ValueError("请粘贴一条 cURL 命令。")
    url, method, headers, bodies = "", "", [], []
    value_options = {"--url", "-X", "--request", "-H", "--header", "-d", "--data",
                     "--data-raw", "--data-binary", "--json", "-A", "--user-agent"}
    while tokens:
        arg = tokens.pop(0)
        if arg == "\n":
            continue
        name, equals, inline = arg.partition("=")
        if name in value_options and (equals or tokens):
            value = inline if equals else tokens.pop(0)
            if name == "--url":
                if url:
                    raise ValueError("编辑器每次导入一个 URL。")
                url = value
            elif name in ("-X", "--request"):
                method = value
            elif name in ("-H", "--header", "-A", "--user-agent"):
                line = "User-Agent: " + value if name in ("-A", "--user-agent") else value
                key, header = (line[:-1], "") if line.endswith(";") and TOKEN.fullmatch(line[:-1]) else header_parts(line)
                headers.append({"name": key, "value": header})
            else:
                if value == "@-" and piped is not None and name == "--data-binary":
                    value = piped
                elif value.startswith("@") and name != "--data-raw":
                    raise ValueError("请把正文直接填入编辑器。")
                if name == "--json":
                    headers.append({"name": "Content-Type", "value": "application/json"})
                bodies.append(value)
        elif arg in ("-I", "--head"):
            method = "HEAD"
        elif arg in ("--globoff", "-g", "--compressed", "-s", "--silent", "-S", "--show-error"):
            continue
        elif arg.startswith(("http://", "https://")) and not url:
            url = arg
        else:
            raise ValueError("该 cURL 选项需要在请求编辑器中手动填写。")
    request_url(url)
    if not any(h["name"].lower() == "content-type" for h in headers) and bodies:
        headers.append({"name": "Content-Type", "value": "application/x-www-form-urlencoded"})
    return {"url": url, "method": validated_method(method or ("POST" if bodies else "GET")),
            "headers": headers, "body": "&".join(bodies)}


class ManualRedirects(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def send_request(draft):
    request_url(draft["url"])
    method = validated_method(draft["method"])
    raw = draft.get("body", "").encode()
    if len(raw) > capture.BODY_LIMIT:
        raise ValueError("请求正文须小于 128 KiB。")
    headers = dict(header_parts(line) for line in draft.get("headers", "").splitlines() if line.strip())
    headers = {key: value for key, value in headers.items() if key.lower() not in TRANSPORT_HEADERS}
    request = Request(draft["url"], data=raw or None, headers=headers, method=method)
    started = time.monotonic()
    try:
        response = build_opener(ProxyHandler({}), ManualRedirects()).open(request, timeout=8)
    except HTTPError as exc:
        response = exc
    except URLError as exc:
        raise ValueError(f"Mac 无法完成请求。{exc.reason}") from exc
    with response:
        content = response.read(capture.BODY_LIMIT + 1)
        duration = round((time.monotonic() - started) * 1000, 1)
        return {"status": response.code, "durationMs": duration,
                "headers": capture.clean_headers(HeaderView(response.headers.items())),
                "body": capture.body(SimpleNamespace(raw_content=content, headers=response.headers))}


class HeaderView:
    def __init__(self, values):
        self.values = list(values)

    def items(self, *, multi=False):
        return self.values


def archive_directory(root):
    return root / "sessions"


def archive_path(root, session):
    try:
        return archive_directory(root) / (str(UUID(session)) + ".json")
    except (ValueError, TypeError, AttributeError) as exc:
        raise ValueError("会话 ID 无效。") from exc


def write_archive(root, title, rows, marks):
    title = title.strip()[:120]
    if not title or not rows:
        raise ValueError("请填写会话名称并选择要保存的请求。")
    directory = archive_directory(root)
    directory.mkdir(mode=0o700, exist_ok=True, parents=True)
    devices = {row["device"]: row["deviceName"] for row in rows}
    info = {"id": str(uuid4()), "name": title, "createdAt": time.time(), "count": len(rows),
            "devices": [{"id": key, "name": name} for key, name in devices.items()]}
    content = capture.encoded({"info": info, "rows": rows, "marks": marks}).encode()
    if len(content) > ARCHIVE_LIMIT:
        raise ValueError("会话超过 32 MiB，请缩小请求范围。")
    path = archive_path(root, info["id"])
    temp = path.with_suffix(".tmp")
    # Put the small index first so listing does not parse captured bodies.
    with temp.open("xb") as handle:
        handle.write(capture.encoded(info).encode() + b"\n")
        handle.write(content)
    temp.replace(path)
    return info


def archives(root):
    result = []
    for path in archive_directory(root).glob("*.json"):
        try:
            with path.open("rb") as handle:
                result.append(json.loads(handle.readline(262144)))
        except (OSError, ValueError):
            continue
    return sorted(result, key=lambda info: info["createdAt"], reverse=True)


def load_archive(root, session):
    try:
        with archive_path(root, session).open("rb") as handle:
            handle.readline(262144)
            content = handle.read(ARCHIVE_LIMIT + 1)
        if len(content) > ARCHIVE_LIMIT:
            raise ValueError("会话超过 32 MiB。")
        return json.loads(content)
    except FileNotFoundError as exc:
        raise ValueError("找不到已保存的会话。") from exc


def selected_rows(root, ids):
    if ids is not None and (not isinstance(ids, list) or len(ids) > 1100 or not all(isinstance(item, str) for item in ids)):
        raise ValueError("选中的请求过多。")
    return capture.captured_rows(root, ids)


def request_marks(root):
    try:
        with capture.reader(root) as db:
            return {key: {"pinned": bool(pin), "note": note}
                    for key, pin, note in db.execute("SELECT request_id, pinned, note FROM request_marks")}
    except (ValueError, sqlite3.OperationalError):
        return {}


def mark_requests(root, ids, *, pinned=None, note=None):
    if not isinstance(ids, list) or not 1 <= len(ids) <= 350:
        raise ValueError("请选择要标记的请求。")
    if note is not None and (not isinstance(note, str) or len(note) > 1000 or len(ids) != 1):
        raise ValueError("备注须附在一条请求上，且不超过 1000 字。")
    db = capture.writer(root)
    try:
        with db:
            db.execute("BEGIN IMMEDIATE")
            old = {row[0]: (row[1], row[2]) for row in db.execute("SELECT request_id, pinned, note FROM request_marks")}
            required = sum(1 for uid in set(ids) if not old.get(uid, (0, ""))[0]) if pinned else 0
            if sum(pin for pin, _ in old.values()) + required > 100:
                raise ValueError("最多固定 100 条请求。")
            for uid in set(ids):
                if not db.execute("SELECT 1 FROM requests WHERE id=?", (uid,)).fetchone():
                    continue
                was_pinned, old_note = old.get(uid, (0, ""))
                new_pin, new_note = (was_pinned if pinned is None else int(bool(pinned))), (old_note if note is None else note.strip())
                if new_pin or new_note:
                    db.execute("INSERT OR REPLACE INTO request_marks VALUES (?,?,?)", (uid, new_pin, new_note))
                else:
                    db.execute("DELETE FROM request_marks WHERE request_id=?", (uid,))
    finally:
        db.close()
    return request_marks(root)


def operation(row):
    data = row.get("requestBody", {}).get("json")
    if isinstance(data, dict) and isinstance(data.get("operationName"), str):
        return data["operationName"]
    return next((part["value"] for part in row.get("query", []) if part["name"] == "operationName"), "")


def compare_sessions(root, left_id, right_id, left_device="", right_device="", ignored=()):
    def group(session, device):
        buckets = defaultdict(list)
        for row in load_archive(root, session)["rows"]:
            if row["kind"] in ("http", "error") and (not device or row["device"] == device):
                buckets[(row["host"], row["method"], row["path"], operation(row))].append(row)
        for requests in buckets.values():
            requests.sort(key=lambda row: row["startedAt"])
        return buckets

    def keep(change):
        return not any(key in ignored for key in change["path"].split("/")[1:])

    left, right = group(left_id, left_device), group(right_id, right_device)
    result = []
    summary = {"added": 0, "missing": 0, "changed": 0, "slow": 0, "matched": 0}
    for endpoint in sorted(left.keys() | right.keys()):
        baseline, current = left[endpoint], right[endpoint]
        delta = {"host": endpoint[0], "method": endpoint[1], "path": endpoint[2], "operation": endpoint[3],
                 "leftCount": len(baseline), "rightCount": len(current), "changes": []}
        summary["added"] += max(0, len(current) - len(baseline))
        summary["missing"] += max(0, len(baseline) - len(current))
        for first, second in zip(baseline, current):
            diff = capture.compare_requests(first, second)
            headers = capture.differences({h["name"]: h["value"] for h in first["responseHeaders"]},
                                          {h["name"]: h["value"] for h in second["responseHeaders"]})
            query = capture.differences(_query(first["query"]), _query(second["query"]))
            parts = {"query": query, "responseHeaders": headers}
            for key in ("requestBody", "responseBody"):
                parts[key] = diff[key].get("changes", [])
            changes = [{"section": key, **change} for key, values in parts.items() for change in values if keep(change)]
            availability = [key for key in ("requestBody", "responseBody")
                            if first[key]["format"] != second[key]["format"] and "omitted" in (first[key]["format"], second[key]["format"])]
            slower = second["durationMs"] - first["durationMs"] >= max(100, first["durationMs"] * .3)
            changed = bool(changes or availability or first["status"] != second["status"])
            summary["matched"] += 1
            summary["changed"] += changed
            summary["slow"] += slower
            if changed or slower:
                delta["changes"].append({"left": diff["left"], "right": diff["right"], "slower": slower,
                                         "availabilityChanged": availability, "fields": changes[:12], "fieldCount": len(changes)})
        if delta["changes"] or len(baseline) != len(current):
            result.append(delta)
    # Return a bounded report. The counts always cover all matched requests.
    for endpoint in result:
        endpoint["changeCount"] = len(endpoint["changes"])
        endpoint["changes"] = [_bounded_pair(pair) for pair in endpoint["changes"][:8]]
    return {"summary": summary, "endpoints": result[:100], "endpointCount": len(result)}


def _query(query):
    fields = defaultdict(list)
    for part in query:
        fields[part["name"]].append(part["value"])
    return dict(fields)


def _bounded_pair(pair):
    for change in pair["fields"]:
        for side in ("left", "right"):
            if side in change and len(capture.encoded(change[side])) > 400:
                change[side] = capture.encoded(change[side])[:400] + "…"
    return pair


def from_har(path):
    with Path(path).open("rb") as handle:
        data = handle.read(ARCHIVE_LIMIT + 1)
    if len(data) > ARCHIVE_LIMIT:
        raise ValueError("HAR 超过 32 MiB。")
    entries = json.loads(data)["log"]["entries"]
    if not isinstance(entries, list) or len(entries) > capture.MAX_ROWS:
        raise ValueError("一次最多导入 1000 条 HAR 请求。")
    result = []
    for entry in entries:
        try:
            request, response = entry["request"], entry["response"]
            url, query = capture.clean_url(request["url"])
            parts = request_url(url)
            method = request["method"]
            if not TOKEN.fullmatch(method):
                continue
            timestamp = datetime.fromisoformat(entry["startedDateTime"].replace("Z", "+00:00")).timestamp()
            timings = entry.get("timings", {})
            result.append({"id": str(uuid4()), "host": parts.hostname, "path": parts.path, "url": url, "method": method,
                           "kind": "http", "status": int(response.get("status", 0)), "statusText": str(response.get("statusText", ""))[:200],
                           "startedAt": timestamp, "durationMs": max(0, float(entry.get("time", 0))),
                           "device": str(entry.get("_device", "har"))[:200], "deviceName": str(entry.get("_deviceName", "HAR 导入"))[:120],
                           "query": query, "httpVersion": str(request.get("httpVersion", "")), "responseVersion": str(response.get("httpVersion", "")),
                           "requestHeaders": _har_headers(request), "responseHeaders": _har_headers(response),
                           "requestMediaType": str(request.get("postData", {}).get("mimeType", "")),
                           "responseMediaType": str(response.get("content", {}).get("mimeType", "")),
                           "requestBody": _har_body(request.get("postData", {})), "responseBody": _har_body(response.get("content", {})),
                           "timings": {key: max(0, float(timings.get(name, 0))) for key, name in
                                       [("receiveRequestMs", "send"), ("awaitResponseMs", "wait"), ("receiveResponseMs", "receive")]}})
        except (KeyError, TypeError, ValueError, AttributeError, OverflowError):
            continue
    return sorted(result, key=lambda row: row["startedAt"])


def _har_headers(part):
    return capture.clean_headers(HeaderView((header["name"], header["value"]) for header in part.get("headers", [])))


def _har_body(content):
    text = content.get("text")
    if content.get("encoding") or text is None and content.get("size", 0) > 0:
        return {"bytes": content.get("size"), "format": "omitted", "text": "", "reason": "HAR 中没有可预览的文本正文。"}
    return capture.body(SimpleNamespace(raw_content=(text or "").encode(), headers={"content-type": content.get("mimeType", "")}))


def performance_summary(rows):
    groups = defaultdict(list)
    for row in rows:
        if row["kind"] in ("http", "error"):
            groups[(row["deviceName"], row["host"], row["method"], row["path"], operation(row))].append(row)
    result = []
    for (device, host, method, path, op), sample in groups.items():
        times = sorted(row["durationMs"] for row in sample)
        p95 = times[math.ceil(len(times) * .95) - 1]
        result.append({"device": device, "host": host, "method": method, "path": path, "operation": op,
                       "count": len(times), "failures": sum(row["status"] >= 400 or not row["status"] for row in sample),
                       "p95Ms": p95, "maxMs": times[-1]})
    result.sort(key=lambda item: item["p95Ms"], reverse=True)
    return {"total": len(result), "endpoints": result[:50]}


def filter_presets(root, request=None):
    path = root / "filters.json"
    result = json.loads(path.read_text()) if path.is_file() else {}
    if request is not None:
        name = request["name"].strip()[:80]
        if not name or len(result) >= 24 and name not in result:
            raise ValueError("请填写名称，最多保存 24 组筛选条件。")
        if request.get("remove"):
            result.pop(name, None)
        else:
            result[name] = {key: str(value)[:1000] for key, value in request["filters"].items()
                            if key in ("search", "device", "kind", "method", "status", "errors", "host")}
        capture_rules.write_json(path, result)
    return result


def dispatch(root, request):
    action = request["command"]
    if action == "snippets":
        rows = selected_rows(root, [request["id"]])
        if not rows:
            raise ValueError("请求已不在当前会话。")
        return snippets(rows[0])
    if action == "marks":
        return request_marks(root)
    if action == "mark":
        return mark_requests(root, request["ids"], pinned=request.get("pinned"), note=request.get("note"))
    if action == "sessions":
        return archives(root)
    if action == "clearRequests":
        if not (root / "requests.sqlite").is_file():
            return {"removed": 0}
        db = capture.writer(root)
        try:
            return {"removed": capture.clear_requests(db)}
        finally:
            db.close()
    if action == "saveSession":
        rows = selected_rows(root, request.get("ids"))
        marks = request_marks(root)
        return write_archive(root, request["name"], rows, {row["id"]: marks[row["id"]] for row in rows if row["id"] in marks})
    if action == "importHAR":
        path = Path(request["path"])
        return write_archive(root, path.stem, from_har(path), {})
    if action == "exportHAR":
        return capture.har(rows=selected_rows(root, request.get("ids")))
    if action == "archiveHAR":
        return capture.har(rows=load_archive(root, request["session"])["rows"])
    if action == "sessionRows":
        session = load_archive(root, request["session"])
        return [{"id": row["id"], "url": row["url"], "method": row["method"], "status": row["status"],
                 "deviceName": row["deviceName"], "mark": session["marks"].get(row["id"])} for row in session["rows"]]
    if action == "sessionDetail":
        session = load_archive(root, request["session"])
        return next(row for row in session["rows"] if row["id"] == request["id"])
    if action == "compareSessions":
        return compare_sessions(root, request["left"], request["right"], request.get("leftDevice", ""),
                                request.get("rightDevice", ""), request.get("ignored", []))
    if action == "performance":
        return performance_summary(selected_rows(root, request.get("ids")))
    if action == "presets":
        return filter_presets(root)
    if action == "savePreset":
        return filter_presets(root, request)
    if action == "nearbyIssues":
        return issue_annotations.recent(request["device"], limit=30, status="pending")
    if action == "linkIssue":
        rows = selected_rows(root, [request["id"]])
        if not rows:
            raise ValueError("请求已不在当前会话。")
        return issue_annotations.link_network_request(request["issue"], rows[0])
    if action == "importCurl":
        return import_curl(request["text"])
    if action == "send":
        def expired(*_):
            raise TimeoutError("请求超过 12 秒。")
        before = signal.signal(signal.SIGALRM, expired)
        signal.alarm(12)
        try:
            return send_request(request)
        finally:
            signal.alarm(0)
            signal.signal(signal.SIGALRM, before)
    if action == "updateRules":
        return capture_rules.update_rules(root, request["pid"], request)
    if action == "breakpoint":
        return capture_rules.breakpoint_action(root, request["pid"], request)
    raise ValueError("未知抓包工作台操作。")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=Path, default=capture.ROOT)
    args = parser.parse_args()
    try:
        import os
        os.umask(0o077)
        print(capture.encoded(dispatch(args.root, json.load(sys.stdin))))
    except (OSError, ValueError, KeyError, TypeError, AttributeError, StopIteration, sqlite3.Error) as exc:
        sys.exit(str(exc) or "抓包工作台操作失败。")
