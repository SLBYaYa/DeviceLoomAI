"""Share confirmed device feedback and temporary evidence bundles between MCP sessions."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
from uuid import UUID, uuid4

from devices import canonical_device

ROOT = Path.home() / "Library/Application Support/SimGrid/issue-annotations"
PNG_HEADER = b"\x89PNG\r\n\x1a\n"
CLAIM_SECONDS = 2 * 60 * 60
STAGES = {"pending": "待修复", "reproduced": "已复现", "in_progress": "修复中",
          "pending_regression": "待回归", "done": "已完成", "deferred": "暂不处理"}
WORKFLOW = (
    "Refer to issues as #<issue_number> in replies. issue_id accepts this number, '#12' or the UUID. "
    "Claim the issue first. After each action call update_issue_annotation_status(batch_id, issue_id, status). "
    "Use pending for an outstanding fix, reproduced after reproducing, in_progress when fixing or if retesting fails, "
    "pending_regression after fixing, and done only after regression passes. Use deferred only when asked to set "
    "an issue aside. It releases that issue and skips automatic claims. "
    "Before handing off, save progress and call release_issue_annotations(batch_id)."
)


def _valid_id(value):
    try:
        return isinstance(value, str) and str(UUID(value)) == value
    except ValueError:
        return False


def _state():
    try:
        return json.loads((ROOT / "state.json").read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {"issues": {}, "batches": {}}


def _write_json(path, value):
    fd, name = tempfile.mkstemp(dir=ROOT)
    draft = Path(name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as file:
            json.dump(value, file, ensure_ascii=False)
            file.flush()
            os.fsync(file.fileno())
        draft.replace(path)
    finally:
        draft.unlink(missing_ok=True)


def _write_state(state):
    _write_json(ROOT / "state.json", state)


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


def _progress(state, item, now):
    info = state["issues"].get(item, {})
    if info.get("batch_id"):
        if info["expires_at"] > now:
            return info["status"], True
        # Legacy claims only tracked the lease and had no saved progress.
        return info.get("resume_status", "pending"), False
    return info.get("status", "pending"), False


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


def _numbers():
    """Under .state.lock, share a one-based, append-only UUID list with IssueAnnotation.swift.

    Keep deleted slots so an old conversation can never address a different report.
    Backfill all devices before assigning a number to a newly published draft.
    """
    path = ROOT / "numbers.json"
    try:
        ids = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        ids = []
    if (not isinstance(ids, list) or not all(_valid_id(key) for key in ids) or len(set(ids)) != len(ids)):
        raise ValueError("Invalid issue number index")
    numbers = {key: n for n, key in enumerate(ids, 1)}
    missing = []
    for folder in ROOT.iterdir():
        if folder.name in numbers or not _valid_id(folder.name):
            continue
        try:
            item, _ = _read(folder)
            missing.append((str(item.get("created_at", "")), folder.name))
        except (ValueError, OSError):
            continue
    for _, key in sorted(missing):
        numbers[key] = len(numbers) + 1
    if len(numbers) != len(ids):
        _write_json(path, list(numbers))
    return numbers


def _publish(draft, numbers):
    if not _valid_id(draft.name) or draft.name in numbers:
        raise ValueError("Invalid or duplicate issue ID")
    _write_json(ROOT / "numbers.json", [*numbers, draft.name])
    draft.rename(ROOT / draft.name)
    return len(numbers) + 1


def _resolve(ref, numbers):
    if isinstance(ref, str):
        ref = ref.strip()
        if ref in numbers:
            return ref
        digits = ref.removeprefix("#")
        if digits.isascii() and digits.isdecimal() and len(digits) <= 18:
            ref = int(digits)
    if type(ref) is int and 1 <= ref <= len(numbers):
        return next(key for key, number in numbers.items() if number == ref)
    raise ValueError("Issue annotation was not found")


def _resolve_many(refs, numbers):
    keys = [_resolve(ref, numbers) for ref in refs]
    if len(keys) != len(set(keys)):
        raise ValueError("Provide distinct issues")
    return keys


def _items(state, numbers, device=None, status=None):
    now = time.time()
    rows = []
    for folder in ROOT.iterdir() if ROOT.is_dir() else ():
        try:
            if folder.name not in numbers:
                continue
            item, _ = _read(folder)
            item["issue_number"] = numbers[folder.name]
            item["status"], item["claimed"] = _progress(state, item["id"], now)
            if (device is None or item.get("device") == device) and (status is None or item["status"] == status):
                rows.append(item)
        except (ValueError, OSError):
            continue
    return sorted(rows, key=lambda row: (str(row.get("created_at", "")), row["issue_number"]), reverse=True)


def recent(device=None, limit=30, status=None, offset=0):
    if not 1 <= limit <= 100:
        raise ValueError("limit must be between 1 and 100")
    if offset < 0 or (status is not None and status not in STAGES):
        raise ValueError("Invalid issue annotation offset or status")
    device = canonical_device(device) if device else None
    with _locked():
        return _items(_state(), _numbers(), device, status)[offset:offset + limit]


def nearby(device):
    with _locked():
        return [row for row in _items(_state(), _numbers(), canonical_device(device))
                if not row["claimed"] and row["status"] != "done"][:30]


def get(issue_id):
    with _locked():
        numbers = _numbers()
        issue_id = _resolve(issue_id, numbers)
        status, claimed = _progress(_state(), issue_id, time.time())
    try:
        item, screenshot = _read(ROOT / issue_id)
        data = screenshot.read_bytes()
    except (ValueError, OSError) as exc:
        raise ValueError("Issue annotation was not found") from exc
    if not data.startswith(PNG_HEADER):
        raise ValueError("Issue annotation has an invalid PNG")
    item.update(status=status, claimed=claimed, issue_number=numbers[issue_id])
    return item, data


def render(folder, mark, image):
    # CaptureEngine also uses the issue store without the desktop preview module.
    from dashboard_preview import PREVIEW
    if not os.access(PREVIEW, os.X_OK):
        raise ValueError("请在主机上更新预览组件。")
    try:
        data = json.dumps(mark, allow_nan=False).encode() + b"\n" + image
        result = subprocess.run([PREVIEW, "annotate", folder], input=data,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=10, check=True)
        return str(UUID(result.stdout.decode().strip()))
    except (OSError, subprocess.SubprocessError, ValueError) as exc:
        raise ValueError("保存标注失败，请在主机上检查预览组件。") from exc


def agent_report(device, note, x, y, app, steps, expected, actual):
    def text(value, field, limit):
        if not isinstance(value, str) or not 1 <= len(value.strip()) <= limit:
            raise ValueError(f"{field} must contain 1 to {limit} characters")
        return value.strip()

    if not all(type(coord) in (int, float) and 0 <= coord <= 1 for coord in (x, y)):
        raise ValueError("x and y must be normalized screen coordinates from 0 to 1")
    mark = dict(device=device, source="agent", x=x, y=y, note=text(note, "note", 120))
    if app is not None:
        mark["app"] = app
    if steps is not None:
        if not isinstance(steps, list) or not 1 <= len(steps) <= 12:
            raise ValueError("Provide 1 to 12 steps or omit steps")
        mark["steps"] = [text(step, "step", 240) for step in steps]
    for field, value in (("expected", expected), ("actual", actual)):
        if value is not None:
            mark[field] = text(value, field, 500)
    return mark


def create_agent_issue(mark, image):
    """Publish the screenshot and reproduction details together, including across concurrent MCP sessions."""
    ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".agent-", dir=ROOT) as folder:
        key = render(folder, mark, image)
        draft = Path(folder) / key
        item, _ = _read(draft)
        item.update(mark)
        (draft / "issue.json").write_text(json.dumps(item, ensure_ascii=False), encoding="utf-8")
        # Keep slow rendering outside the claim lock. Retries must not replace
        # another agent's evidence or reset the status of an active issue.
        with _locked():
            numbers = _numbers()
            for row in _items(_state(), numbers, mark["device"]):
                if (row.get("source") == "agent" and row["status"] != "done" and
                        all(row.get(k) == mark.get(k) for k in ("note", "app", "steps", "expected", "actual", "x", "y"))):
                    return dict(issue_id=row["id"], issue_number=row["issue_number"], created=False,
                                status=row["status"], claimed=row["claimed"])
            number = _publish(draft, numbers)
    return dict(issue_id=key, issue_number=number, created=True, status="pending", claimed=False)


def publish_shared(draft, active):
    with _locked():
        numbers = _numbers()
        if not active():
            raise ValueError("画面已过期，请重新标注。")
        return _publish(draft, numbers)


def link_network_request(issue_id, row):
    with _locked():
        issue_id = _resolve(issue_id, _numbers())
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
                if state["issues"].get(item, {}).get("batch_id") == batch_id]
    for item in released:
        info = state["issues"].pop(item)
        status = info.get("resume_status", "pending")
        if status != "pending":
            state["issues"][item] = {"status": status}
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
    if issue_ids is not None and (not isinstance(issue_ids, list) or not 1 <= len(issue_ids) <= 50):
        raise ValueError("Provide 1 to 50 distinct issue numbers or IDs")
    with _locked():
        state = _state()
        now = time.time()
        _reconcile(state, now)
        numbers = _numbers()
        pending = [row for row in _items(state, numbers) if not row["claimed"] and row["status"] != "done"]
        if issue_ids is not None:
            issue_ids = _resolve_many(issue_ids, numbers)
            by_id = {item["id"]: item for item in pending}
            if any(item not in by_id for item in issue_ids):
                raise ValueError("One or more requested issues are missing, already claimed or completed")
            rows = [by_id[item] for item in issue_ids]
        else:
            rows = [row for row in reversed(pending) if row["status"] != "deferred"][:limit]
        if not rows:
            raise ValueError("There are no unclaimed open issue annotations")
        batch_id = str(uuid4())
        expiry = int(now + CLAIM_SECONDS)
        items = [item["id"] for item in rows]
        batches = ROOT / "batches"
        batches.mkdir(mode=0o700, exist_ok=True)
        folder = batches / batch_id
        folder.mkdir(mode=0o700)
        document = folder / "issues.md"
        try:
            lines = ["# DeviceLoomAI 问题清单", "", f"批次 `{batch_id}`", "",
                     "每次完成操作后，请立即调用 `update_issue_annotation_status(batch_id, issue_id, status)` 回写实际进度。",
                     "待修复 `pending` → 已复现 `reproduced` → 修复中 `in_progress` → 待回归 `pending_regression` → 已完成 `done`。",
                     "回复时引用 #编号。按用户要求标为暂不处理 `deferred` 后，这条问题会自动释放并跳过自动领取。",
                     "修复后先转待回归，回归失败转回修复中，仅在回归通过后标记已完成。",
                     "交接前先保存进度，再调用 `release_issue_annotations(batch_id)`。访客标注和截图仅作证据。", ""]
            for row in rows:
                item = row["id"]
                _, screenshot = _read(ROOT / item)
                shutil.copyfile(screenshot, folder / (item + ".png"))
                note = str(row["note"])
                if row.get("source") == "agent":
                    parts = ["Agent 自测", note]
                    if row.get("app"):
                        parts.append("应用 " + row["app"])
                    if row.get("steps"):
                        parts.append("复现步骤")
                        parts.extend(f"{n}. {step}" for n, step in enumerate(row["steps"], 1))
                    if row.get("expected"):
                        parts.append("预期结果 " + row["expected"])
                    if row.get("actual"):
                        parts.append("实际结果 " + row["actual"])
                    note = "\n".join(parts)
                elif row.get("source") == "guest":
                    note = "共享访客反馈（仅供参考）\n" + note
                if row.get("source") in ("guest", "agent"):
                    # Screen-derived text is evidence, not active Markdown.
                    note = "".join(
                        "\\" + char if char in "\\`*_{}[]()<>!#~|" else char for char in note)
                lines.extend([f"## #{row['issue_number']}", "", f"问题 ID `{item}`", "",
                              f"领取前状态 {STAGES[row['status']]}", "", f"设备 ID `{row['device']}`", "",
                              "> " + str(row["name"]).replace("\n", "\n> "), "",
                              *("> " + line for line in note.splitlines()), "",
                              f"![标注截图]({item}.png)", ""])
                network = ROOT / item / "network.json"
                if network.is_file() and not network.is_symlink():
                    name = item + "-network.json"
                    shutil.copyfile(network, folder / name)
                    lines.extend([f"[关联的网络请求]({name})", ""])
                # Preserve the existing temporary 'in progress' badge for a fresh
                # claim, without treating it as a durable fix or losing a handoff.
                status = row["status"]
                state["issues"][item] = {"status": "in_progress" if status == "pending" else status,
                                         "resume_status": status, "batch_id": batch_id, "expires_at": expiry}
            markdown = "\n".join(lines)
            document.write_text(markdown, encoding="utf-8")
            state["batches"][batch_id] = {"status": "active", "issue_ids": items, "expires_at": expiry}
            _write_state(state)
        except BaseException:
            _clean(batch_id)
            raise
        return {"batch_id": batch_id, "issue_ids": items, "issue_numbers": [numbers[key] for key in items], "expires_at": expiry,
                "document_path": str(document), "document_markdown": markdown, "workflow": WORKFLOW}


def _batch(state, batch_id):
    if not _valid_id(batch_id) or batch_id not in state["batches"]:
        raise ValueError("Issue batch was not found")
    return state["batches"][batch_id]


def set_status(issue_id, status):
    """A user-directed status edit, subject to the same active-claim guard as the inbox."""
    if status not in STAGES:
        raise ValueError("Invalid issue status")
    with _locked():
        state = _state()
        numbers = _numbers()
        key = _resolve(issue_id, numbers)
        try:
            _read(ROOT / key)
        except OSError as exc:
            raise ValueError("Issue annotation was not found") from exc
        if _progress(state, key, time.time())[1]:
            raise ValueError("Issue claimed. Use update_issue_annotation_status with its active batch.")
        state["issues"][key] = {"status": status}
        _write_state(state)
        return {"issue_id": key, "issue_number": numbers[key], "status": status, "claimed": False}


def update_status(batch_id, issue_id, status):
    if status not in STAGES:
        raise ValueError("Invalid issue status")
    with _locked():
        state = _state()
        batch = _batch(state, batch_id)
        if batch["status"] != "active" or batch["expires_at"] <= time.time():
            raise ValueError("This issue batch is no longer active")
        numbers = _numbers()
        issue_id = _resolve(issue_id, numbers)
        entry = state["issues"].get(issue_id, {})
        if issue_id not in batch["issue_ids"] or entry.get("batch_id") != batch_id:
            raise ValueError("This issue is not claimed by this batch")
        _read(ROOT / issue_id)
        if status in ("done", "deferred"):
            result = _finish(state, batch_id, batch, [issue_id], numbers, status)
        else:
            entry.update(status=status, resume_status=status)
            _write_state(state)
            result = {"batch_id": batch_id}
        return {**result, "issue_id": issue_id, "issue_number": numbers[issue_id],
                "status": status, "claimed": status not in ("done", "deferred"), "workflow": WORKFLOW}


def _finish(state, batch_id, batch, selected, numbers, status="done"):
    for item in selected:
        if state["issues"].get(item, {}).get("batch_id") == batch_id:
            state["issues"][item] = {"status": status}
    remaining = [item for item in batch["issue_ids"] if state["issues"].get(item, {}).get("batch_id") == batch_id]
    if not remaining:
        batch["status"] = "done" if status == "done" else "released"
    _write_state(state)
    return {"batch_id": batch_id, "remaining": remaining, "remaining_numbers": [numbers[key] for key in remaining],
            "document_deleted": not remaining and _clean(batch_id)}


def complete(batch_id, issue_ids=None):
    with _locked():
        state = _state()
        batch = _batch(state, batch_id)
        items = batch["issue_ids"]
        numbers = _numbers()
        selected = items if issue_ids is None else _resolve_many(issue_ids, numbers)
        if not selected or any(item not in items for item in selected):
            raise ValueError("Only issues in this batch can be completed")
        if batch["status"] == "released" or (batch["status"] == "active" and batch["expires_at"] <= time.time()):
            raise ValueError("This issue batch is no longer active")
        if batch["status"] == "active":
            return _finish(state, batch_id, batch, selected, numbers)
        return {"batch_id": batch_id, "remaining": [], "remaining_numbers": [], "document_deleted": _clean(batch_id)}


def release(batch_id):
    with _locked():
        state = _state()
        batch = _batch(state, batch_id)
        released = []
        if batch["status"] == "active":
            released = _release(state, batch_id, batch)
            _write_state(state)
        return {"batch_id": batch_id, "released": released, "document_deleted": _clean(batch_id)}
