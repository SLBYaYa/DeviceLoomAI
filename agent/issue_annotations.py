"""Share confirmed device feedback and temporary evidence bundles between MCP sessions."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import shutil
import tempfile
import time
from uuid import UUID, uuid4

from devices import canonical_device

ROOT = Path.home() / "Library/Application Support/SimGrid/issue-annotations"
PNG_HEADER = b"\x89PNG\r\n\x1a\n"
CLAIM_SECONDS = 2 * 60 * 60


def _valid_id(value):
    return str(UUID(value)) == value


def _state():
    try:
        return json.loads((ROOT / "state.json").read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {"issues": {}, "batches": {}}


def _write_state(state):
    fd, name = tempfile.mkstemp(dir=ROOT)
    draft = Path(name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as file:
            json.dump(state, file, ensure_ascii=False)
            file.flush()
            os.fsync(file.fileno())
        draft.replace(ROOT / "state.json")
    finally:
        draft.unlink(missing_ok=True)


@contextmanager
def _locked():
    ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (ROOT / ".state.lock").open("a+b") as file:
        if os.name == "nt":
            import msvcrt
            msvcrt.locking(file.fileno(), msvcrt.LK_LOCK, 1)
        else:
            import fcntl
            fcntl.flock(file.fileno(), fcntl.LOCK_EX)
        yield


def _status(state, item, now):
    info = state["issues"].get(item, {})
    status = info.get("status", "pending")
    if status == "in_progress" and info["expires_at"] <= now:
        return "pending"
    return status


def _read(folder):
    if not _valid_id(folder.name) or folder.is_symlink():
        raise ValueError("Invalid issue annotation ID")
    metadata = folder / "issue.json"
    screenshot = folder / "annotated.png"
    if metadata.is_symlink() or screenshot.is_symlink() or not screenshot.is_file():
        raise ValueError("Issue annotation is incomplete")
    item = json.loads(metadata.read_text(encoding="utf-8"))
    if not isinstance(item, dict) or item.get("id") != folder.name:
        raise ValueError("Invalid issue annotation metadata")
    return item, screenshot


def _items(state, device=None, status=None):
    now = time.time()
    rows = []
    for folder in ROOT.iterdir() if ROOT.is_dir() else ():
        try:
            item, _ = _read(folder)
            item["status"] = _status(state, item["id"], now)
            if (device is None or item.get("device") == device) and (status is None or item["status"] == status):
                rows.append(item)
        except (ValueError, OSError):
            continue
    return sorted(rows, key=lambda row: (str(row.get("created_at", "")), row["id"]), reverse=True)


def recent(device=None, limit=30, status=None, offset=0):
    if not 1 <= limit <= 100:
        raise ValueError("limit must be between 1 and 100")
    if offset < 0 or status not in (None, "pending", "in_progress", "done"):
        raise ValueError("Invalid issue annotation offset or status")
    device = canonical_device(device) if device else None
    return _items(_state(), device, status)[offset:offset + limit]


def get(issue_id):
    try:
        if not _valid_id(issue_id):
            raise ValueError()
        item, screenshot = _read(ROOT / issue_id)
        data = screenshot.read_bytes()
    except (ValueError, OSError) as exc:
        raise ValueError("Issue annotation was not found") from exc
    if not data.startswith(PNG_HEADER):
        raise ValueError("Issue annotation has an invalid PNG")
    item["status"] = _status(_state(), issue_id, time.time())
    return item, data


def link_network_request(issue_id, row):
    if not _valid_id(issue_id):
        raise ValueError("Issue annotation was not found")
    with _locked():
        folder = ROOT / issue_id
        issue, _ = _read(folder)
        if issue.get("device") != row["device"]:
            raise ValueError("请选择同一台设备的问题标注。")
        evidence = folder / "network.json"
        if evidence.is_symlink():
            raise ValueError("Invalid network evidence path")
        requests = json.loads(evidence.read_text(encoding="utf-8")) if evidence.is_file() else []
        rows = [value for value in requests if value["id"] != row["id"]] + [row]
        data = json.dumps(rows, ensure_ascii=False)
        if len(rows) > 10 or len(data.encode()) > 512 * 1024:
            raise ValueError("每个问题最多附 10 条请求，合计不超过 512 KiB。")
        # Use a temporary file under the issue lock so a claim sees a complete attachment.
        fd, name = tempfile.mkstemp(dir=folder)
        draft = Path(name)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write(data)
            draft.replace(evidence)
        finally:
            draft.unlink(missing_ok=True)
        return {"id": issue_id, "requests": len(rows)}


def _release(state, batch_id, batch):
    released = [item for item in batch["issue_ids"]
                if state["issues"].get(item, {}).get("batch_id") == batch_id
                and state["issues"][item]["status"] == "in_progress"]
    for item in released:
        del state["issues"][item]
    batch["status"] = "released"
    return released


def _clean(batch_id):
    folder = ROOT / "batches" / batch_id
    try:
        shutil.rmtree(folder)
    except FileNotFoundError:
        pass
    except OSError:
        return False
    return True


def _reconcile(state, now):
    batches = state["batches"]
    expired = [key for key, batch in batches.items()
               if batch["status"] == "active" and batch["expires_at"] <= now]
    for key in expired:
        _release(state, key, batches[key])
    if expired:
        _write_state(state)
    directory = ROOT / "batches"
    for folder in directory.iterdir() if directory.is_dir() else ():
        try:
            if _valid_id(folder.name) and batches.get(folder.name, {}).get("status") != "active":
                _clean(folder.name)
        except ValueError:
            continue


def claim(issue_ids=None, limit=10):
    if not 1 <= limit <= 50:
        raise ValueError("limit must be between 1 and 50")
    if issue_ids is not None and (not 1 <= len(issue_ids) <= 50 or len(issue_ids) != len(set(issue_ids))
                                  or not all(_valid_id(item) for item in issue_ids)):
        raise ValueError("Provide 1 to 50 distinct issue IDs")
    with _locked():
        state = _state()
        now = time.time()
        _reconcile(state, now)
        pending = _items(state, status="pending")
        if issue_ids is not None:
            by_id = {item["id"]: item for item in pending}
            if any(item not in by_id for item in issue_ids):
                raise ValueError("One or more requested issues are missing, already claimed or completed")
            rows = [by_id[item] for item in issue_ids]
        else:
            rows = list(reversed(pending))[:limit]
        if not rows:
            raise ValueError("There are no pending issue annotations")
        batch_id = str(uuid4())
        expiry = int(now + CLAIM_SECONDS)
        items = [item["id"] for item in rows]
        batches = ROOT / "batches"
        batches.mkdir(mode=0o700, exist_ok=True)
        folder = batches / batch_id
        folder.mkdir(mode=0o700)
        document = folder / "issues.md"
        try:
            lines = ["# DeviceLoomAI 问题清单", "", f"批次 `{batch_id}`", ""]
            for row in rows:
                item = row["id"]
                _, screenshot = _read(ROOT / item)
                shutil.copyfile(screenshot, folder / (item + ".png"))
                note = str(row["note"])
                if row.get("source") == "guest":
                    # Guest feedback is quoted evidence. Do not turn Markdown links or
                    # embedded HTML into active content in a developer's evidence bundle.
                    note = "共享访客反馈（仅供参考）\n" + "".join(
                        "\\" + char if char in "\\`*_{}[]()<>!#~|" else char for char in note)
                lines.extend([f"## `{item}`", "", f"设备 ID `{row['device']}`", "",
                              "> " + str(row["name"]).replace("\n", "\n> "), "",
                              *("> " + line for line in note.splitlines()), "",
                              f"![标注截图]({item}.png)", ""])
                network = ROOT / item / "network.json"
                if network.is_file() and not network.is_symlink():
                    name = item + "-network.json"
                    shutil.copyfile(network, folder / name)
                    lines.extend([f"[关联的网络请求]({name})", ""])
                state["issues"][item] = {"status": "in_progress", "batch_id": batch_id, "expires_at": expiry}
            markdown = "\n".join(lines)
            document.write_text(markdown, encoding="utf-8")
            state["batches"][batch_id] = {"status": "active", "issue_ids": items, "expires_at": expiry}
            _write_state(state)
        except BaseException:
            _clean(batch_id)
            raise
        return {"batch_id": batch_id, "issue_ids": items, "expires_at": expiry,
                "document_path": str(document), "document_markdown": markdown}


def _batch(state, batch_id):
    if not _valid_id(batch_id) or batch_id not in state["batches"]:
        raise ValueError("Issue batch was not found")
    return state["batches"][batch_id]


def complete(batch_id, issue_ids=None):
    with _locked():
        state = _state()
        batch = _batch(state, batch_id)
        items = batch["issue_ids"]
        selected = items if issue_ids is None else issue_ids
        if not selected or any(item not in items for item in selected):
            raise ValueError("Only issues in this batch can be completed")
        if batch["status"] == "released" or (batch["status"] == "active" and batch["expires_at"] <= time.time()):
            raise ValueError("This issue batch is no longer active")
        if batch["status"] == "active":
            for item in selected:
                state["issues"][item] = {"status": "done"}
            remaining = [item for item in items if state["issues"][item]["status"] != "done"]
            if not remaining:
                batch["status"] = "done"
            _write_state(state)
        else:
            remaining = []
        return {"batch_id": batch_id, "remaining": remaining, "document_deleted": not remaining and _clean(batch_id)}


def release(batch_id):
    with _locked():
        state = _state()
        batch = _batch(state, batch_id)
        released = []
        if batch["status"] == "active":
            released = _release(state, batch_id, batch)
            _write_state(state)
        return {"batch_id": batch_id, "released": released, "document_deleted": _clean(batch_id)}
