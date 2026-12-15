"""Share bounded, redacted network captures between the desktop and MCP."""
from contextlib import contextmanager
from datetime import datetime, timezone
import json
from pathlib import Path
import re
import sqlite3
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit
import zlib

from devices import canonical_device

ROOT = Path.home() / "Library/Application Support/SimGrid/network-capture"
MAX_ROWS = 1000
BODY_LIMIT = 128 * 1024
REDACTED = "[redacted]"
SECRET_HEADERS = {"authorization", "proxy-authorization", "cookie", "set-cookie", "x-api-key", "x-auth-token"}


def secret(name):
    key = re.sub(r"[^a-z0-9]", "", name.lower())
    return key in {"auth", "authorization", "credential", "credentials", "key", "pin", "session",
                   "signature", "sign", "otp", "codeverifier", "clientassertion",
                   "masterkey", "masterkeys", "keymaterial", "email", "phonenumber", "mobilephone"} or key.endswith(
        ("token", "secret", "password", "passwd", "cookie", "apikey", "sessionid", "privatekey", "privatekeys"))


def mask_json(value):
    if isinstance(value, dict):
        return {key: REDACTED if secret(key) else mask_json(child) for key, child in value.items()}
    if isinstance(value, list):
        return [mask_json(item) for item in value]
    return value


def clean_headers(headers):
    result = []
    for key, value in headers.items(multi=True):
        name = key.lower()
        if len(name) > 256:
            continue
        if name in SECRET_HEADERS or secret(name):
            value = REDACTED
        elif name in ("location", "referer"):
            value = clean_url(value)[0]
        result.append({"name": name, "value": value[:2048]})
        if len(result) == 100:
            break
    return result


def clean_url(url):
    parts = urlsplit(url)
    query = [{"name": key, "value": REDACTED if secret(key) else value[:4096]}
             for key, value in parse_qsl(parts.query[:16384], keep_blank_values=True)]
    joined = urlencode([(item["name"], item["value"]) for item in query])
    return urlunsplit((parts.scheme, parts.netloc.rsplit("@", 1)[-1], parts.path[:4096], joined, "")), query


def body(message):
    data = message.raw_content
    media = message.headers.get("content-type", "").split(";", 1)[0].strip().lower()
    size = len(data) if data is not None else message.headers.get("content-length", "")
    result = {"bytes": size if isinstance(size, int) else int(size) if size.isdecimal() and len(size) < 18 else None,
              "format": "empty", "text": ""}
    if data is None or len(data) > BODY_LIMIT:
        result.update(format="omitted", reason="正文超过预览上限，已流式传输。")
        return result
    encoding = message.headers.get("content-encoding", "identity").lower().strip()
    if data and encoding != "identity":
        if encoding in ("gzip", "x-gzip", "deflate"):
            try:
                decoder = zlib.decompressobj(31 if encoding != "deflate" else 15)
                data = decoder.decompress(data, BODY_LIMIT + 1)
                if len(data) > BODY_LIMIT or not decoder.eof:
                    data = None
            except zlib.error:
                data = None
        else:
            data = None
        if data is None:
            result.update(format="omitted", reason="压缩正文超出预览上限或编码暂不支持。")
            return result
    if data and (media == "application/json" or media.endswith("+json")):
        try:
            parsed = mask_json(json.loads(data))
            text = json.dumps(parsed, ensure_ascii=False, separators=(",", ":"))
            if len(text.encode()) <= BODY_LIMIT:
                result.update(format="json", text=text, json=parsed)
            else:
                result.update(format="omitted", reason="解码后的 JSON 超出预览上限。")
        except (ValueError, TypeError, RecursionError):
            result.update(format="omitted", reason="正文无法解析为 JSON。")
    elif data and media == "application/x-www-form-urlencoded":
        fields = [(key, REDACTED if secret(key) else value) for key, value in
                  parse_qsl(data.decode("utf-8", errors="replace"), keep_blank_values=True)]
        result.update(format="text", text=urlencode(fields))
    elif data and media == "text/plain":
        text = data.decode("utf-8", errors="replace")
        text = re.sub(r"(?im)^(\s*([a-z][a-z0-9_-]*)[ \t]*[:=][ \t]*)([^\r\n]+)",
                      lambda match: match[1] + (REDACTED if secret(match[2]) else match[3]), text)
        text = re.sub(r"(?i)\b(bearer|basic)\s+[^\s,;]+", r"\1 [redacted]", text)
        result.update(format="text", text=text)
    elif data:
        result.update(format="omitted", reason=f"正文类型 {media or '未知'} 暂无文本预览。")
    return result


@contextmanager
def reader(root=None):
    path = (root or ROOT) / "requests.sqlite"
    if not path.is_file():
        raise ValueError("先在工作台开启网络抓包。")
    db = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=2)
    try:
        yield db
    finally:
        db.close()


def writer(root):
    db = sqlite3.connect(root / "requests.sqlite", isolation_level=None)
    db.executescript("""
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS capture_state (id INTEGER PRIMARY KEY, data TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS requests (
            seq INTEGER PRIMARY KEY, id TEXT UNIQUE NOT NULL, device TEXT NOT NULL,
            host TEXT NOT NULL, meta TEXT NOT NULL, detail TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS requests_device ON requests(device, seq);
    """)
    return db


def encoded(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def put_state(db, state):
    db.execute("INSERT OR REPLACE INTO capture_state (id, data) VALUES (1, ?)", (encoded(state),))


def put_requests(db, rows):
    with db:
        db.execute("BEGIN IMMEDIATE")
        db.executemany("INSERT OR IGNORE INTO requests (id, device, host, meta, detail) VALUES (?,?,?,?,?)", rows)
        db.execute("DELETE FROM requests WHERE seq <= (SELECT max(seq) FROM requests) - ?", (MAX_ROWS,))


def list_requests(device, host=None, after=0, limit=50, root=None, include_connections=False):
    device = canonical_device(device)
    if not 1 <= limit <= 100 or after < 0:
        raise ValueError("limit must be 1–100 and after must be nonnegative")
    direction = "ASC" if after else "DESC"
    with reader(root) as db:
        records = db.execute(f"""SELECT seq, meta FROM requests WHERE device = ? AND seq > ?
                                 AND (? IS NULL OR host = ?)
                                 AND (? OR COALESCE(json_extract(meta, '$.kind'), 'http') IN ('http', 'error'))
                                 ORDER BY seq {direction} LIMIT ?""",
                             (device, after, host, host, include_connections, limit)).fetchall()
    return [dict(json.loads(meta), sequence=seq) for seq, meta in records]


def get_request(device, request_id, root=None):
    with reader(root) as db:
        row = db.execute("SELECT meta, detail FROM requests WHERE id = ? AND device = ?",
                         (request_id, canonical_device(device))).fetchone()
    if not row:
        raise ValueError("Request is absent or outside the selected device.")
    return json.loads(row[0]) | json.loads(row[1])


def differences(left, right, path=""):
    if type(left) is type(right) and left == right:
        return []
    if isinstance(left, dict) and isinstance(right, dict):
        changes = []
        for key in sorted(left.keys() | right.keys()):
            pointer = path + "/" + key.replace("~", "~0").replace("/", "~1")
            if key not in left:
                changes.append({"path": pointer, "op": "add", "right": right[key]})
            elif key not in right:
                changes.append({"path": pointer, "op": "remove", "left": left[key]})
            else:
                changes.extend(differences(left[key], right[key], pointer))
        return changes
    return [{"path": path, "op": "replace", "left": left, "right": right}]


def compare_requests(left, right):
    if any(row.get("kind", "http") not in ("http", "error") for row in (left, right)):
        raise ValueError("Choose recorded HTTP requests instead of HTTPS connections.")
    if any(left[field] != right[field] for field in ("host", "method", "path")):
        raise ValueError("Choose requests with the same host, method and path.")
    result = {key: left[key] for key in ("host", "method", "path")}
    result.update({side: {key: row[key] for key in ("id", "device", "status", "durationMs", "url")}
                   for side, row in (("left", left), ("right", right))})
    result["query"] = differences(left["query"], right["query"])
    for key in ("requestBody", "responseBody"):
        modes = [row[key]["format"] for row in (left, right)]
        result[key] = {"comparable": "omitted" not in modes}
        if result[key]["comparable"]:
            values = [row[key].get("json", row[key]["text"]) for row in (left, right)]
            result[key]["changes"] = differences(*values)
    return result


def har(root=None):
    with reader(root) as db:
        entries = []
        for meta, detail in db.execute("SELECT meta, detail FROM requests ORDER BY seq"):
            row = json.loads(meta) | json.loads(detail)
            request_body, response_body = row["requestBody"], row["responseBody"]
            timings = row["timings"]
            request = {"method": row["method"], "url": row["url"], "httpVersion": row["httpVersion"],
                       "cookies": [], "headers": row["requestHeaders"], "queryString": row["query"],
                       "headersSize": -1, "bodySize": request_body["bytes"] if request_body["bytes"] is not None else -1}
            if request_body["text"]:
                request["postData"] = {"mimeType": row["requestMediaType"], "text": request_body["text"]}
            content = {"size": response_body["bytes"] or 0, "mimeType": row["responseMediaType"]}
            if response_body["text"]:
                content["text"] = response_body["text"]
            response = {"status": row["status"], "statusText": row["statusText"], "httpVersion": row["responseVersion"],
                        "cookies": [], "headers": row["responseHeaders"], "content": content,
                        "redirectURL": next((h["value"] for h in row["responseHeaders"] if h["name"] == "location"), ""),
                        "headersSize": -1, "bodySize": response_body["bytes"] if response_body["bytes"] is not None else -1}
            entries.append({"startedDateTime": datetime.fromtimestamp(row["startedAt"], timezone.utc).isoformat(),
                            "time": row["durationMs"], "request": request, "response": response, "cache": {},
                            "timings": {"send": timings["receiveRequestMs"], "wait": timings["awaitResponseMs"],
                                        "receive": timings["receiveResponseMs"]},
                            "_device": row["device"], "_kind": row["kind"]})
    return {"log": {"version": "1.2", "creator": {"name": "DeviceLoomAI", "version": "1"}, "entries": entries}}


if __name__ == "__main__":
    print(encoded(har()))
