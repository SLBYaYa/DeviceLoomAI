"""Write-only feedback from a verified frame of a local device preview."""
import asyncio
from collections import deque
import json
import os
import secrets
import subprocess
import tempfile
import time
from pathlib import Path
from uuid import UUID

import dashboard_preview
import issue_annotations


class Frames:
    # Small replay window for transport and decoding lag. On entering markup the
    # browser stops its stream, so the chosen frame remains available while typing.
    def __init__(self):
        self.frames = deque()
        self.size = 0
        self.submitted = {}
        self.last_save = -10.0
        self.saving = False

    def remember(self, key, device, name, image, offset=0):
        self.frames.append((key, device, name, image, offset, time.monotonic()))
        self.size += len(image)
        while len(self.frames) > 18 or (self.size > 5 * 1024 * 1024 and len(self.frames) > 1):
            self.size -= len(self.frames.popleft()[3])

    def prune(self):
        while self.frames and time.monotonic() - self.frames[0][5] > 600:
            self.size -= len(self.frames.popleft()[3])

    async def submit(self, body, guest, active):
        self.prune()
        if not isinstance(body, dict):
            raise ValueError("标注内容无效。")
        key, device = body.get("frame"), body.get("device")
        note = body.get("note")
        x, y = body.get("x"), body.get("y")
        if (not isinstance(note, str) or not 1 <= len(note.strip()) <= 120
                or not all(type(v) in (int, float) and 0 <= v <= 1 for v in (x, y))):
            raise ValueError("标注内容无效。")
        match = next((entry for entry in reversed(self.frames) if entry[:2] == (key, device)), None)
        if not match or not active():
            raise ValueError("画面已过期，请重新标注。")
        if key in self.submitted:
            return self.submitted[key]
        if self.saving or time.monotonic() - self.last_save < 2:
            raise ValueError("请稍后再提交标注。")
        _, _, name, image, offset, _ = match
        mark = dict(x=x, y=y, device=device, name=name, note=note.strip(),
                    source="guest" if guest else "dashboard")
        self.saving = True
        self.last_save = time.monotonic()
        try:
            root = issue_annotations.ROOT
            root.mkdir(mode=0o700, parents=True, exist_ok=True)
            with tempfile.TemporaryDirectory(prefix=".shared-", dir=root) as folder:
                issue = await asyncio.to_thread(_render, folder, mark, image[offset:])
                if not active():
                    raise ValueError("画面已过期，请重新标注。")
                (Path(folder) / issue).rename(root / issue)
                self.submitted = {key: issue}
                return issue
        finally:
            self.saving = False


def _render(folder, mark, image):
    if not os.access(dashboard_preview.PREVIEW, os.X_OK):
        raise ValueError("请在主机上更新预览组件。")
    try:
        data = json.dumps(mark, allow_nan=False).encode() + b"\n" + image
        result = subprocess.run([dashboard_preview.PREVIEW, "annotate", folder], input=data,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=10, check=True)
        return str(UUID(result.stdout.decode().strip()))
    except (OSError, subprocess.SubprocessError, ValueError) as exc:
        raise ValueError("保存标注失败，请在主机上检查预览组件。") from exc


def stream_id():
    return secrets.token_hex(12)
