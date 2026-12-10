"""Browse local test artifacts from current and older SimGrid runs."""
import json
import os
from pathlib import Path
from run_records import root


def inside(base, child):
    path = (base / child).resolve()
    if not path.is_relative_to(base) or path == base:
        raise ValueError("File is outside the run directory")
    return path


def run_directory(identifier):
    if Path(identifier).name != identifier:
        raise ValueError("Invalid run ID")
    directory = inside(root(), identifier)
    if not directory.is_dir():
        raise FileNotFoundError(identifier)
    return directory


def manifest(directory):
    file = inside(directory, "run.json")
    data = {}
    if file.is_file():
        try:
            data = json.loads(file.read_text())
        except (ValueError, OSError):
            data = {}
    if not isinstance(data, dict):
        data = {}
    return {**data, "id": directory.name, "name": data.get("name") or directory.name,
            "status": data.get("status") or "unknown", "mtime": directory.stat().st_mtime}


def history():
    base = root()
    if not base.is_dir():
        return []
    result = []
    for directory in base.iterdir():
        if directory.is_dir() and not directory.is_symlink():
            try:
                data = manifest(directory)
                result.append({k: data[k] for k in ("id", "name", "kind", "device", "status", "duration_ms",
                                                     "started_at", "finished_at", "project", "mtime") if k in data})
            except (OSError, ValueError):
                continue
    return sorted(result, key=lambda d: d["mtime"], reverse=True)


def details(identifier):
    directory = run_directory(identifier)
    data = manifest(directory)
    files = []
    for parent, folders, names in os.walk(directory, followlinks=False):
        folders.sort()
        for name in sorted(names):
            path = Path(parent, name)
            if not path.is_symlink() and path.is_file():
                files.append({"name": str(path.relative_to(directory)), "bytes": path.stat().st_size})
    return dict(data, files=files)
