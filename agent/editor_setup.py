"""Install project-local SimGrid MCP configuration without changing editor-wide settings."""
import json
import os
from pathlib import Path
import shutil
import sys
from tempfile import NamedTemporaryFile

HERE = Path(__file__).resolve().parent
EDITORS = {
    "codex": (".codex/config.toml", ""),
    "cursor": (".cursor/mcp.json", "mcpServers"),
    "claude": (".mcp.json", "mcpServers"),
    "vscode": (".vscode/mcp.json", "servers"),
}


def detected():
    apps = {"codex": "Codex", "cursor": "Cursor", "claude": "Claude", "vscode": "Visual Studio Code"}
    commands = {"codex": "codex", "cursor": "cursor", "claude": "claude", "vscode": "code"}
    paths = [Path("/Applications"), Path.home() / "Applications"]
    return [{"id": name, "detected": bool(shutil.which(commands[name]) or any(
        (directory / (app + ".app")).is_dir() for directory in paths))} for name, app in apps.items()]


def write_config(project, editor):
    root = Path(project).expanduser().resolve(strict=True)
    if not root.is_dir() or editor not in EDITORS:
        raise ValueError("Select a project directory and a supported editor")
    relative, section = EDITORS[editor]
    output = root / relative
    if output.is_symlink() or not output.resolve().is_relative_to(root):
        raise ValueError("The editor config must be a regular file inside your project")
    original = output.read_text() if output.exists() else ""
    args = [str(HERE / "server.py")]
    entry = {"command": sys.executable, "args": args}
    if editor == "codex":
        if sys.version_info < (3, 11):
            import tomli as tomllib
        else:
            import tomllib
        existing = tomllib.loads(original).get("mcp_servers", {}).get("simgrid")
        if existing:
            return {"path":str(output),"status":"existing"}
        text = original.rstrip() + ("\n\n" if original.strip() else "") + (
            "[mcp_servers.simgrid]\n"
            "command = " + json.dumps(entry["command"], ensure_ascii=False) + "\n"
            "args = " + json.dumps(args, ensure_ascii=False) + "\n"
            "tool_timeout_sec = 2100\n")
        tomllib.loads(text)
    else:
        try:
            prefs = json.loads(original) if original.strip() else {}
        except ValueError as exc:
            raise ValueError("Existing editor config uses comments or invalid JSON. Merge the SimGrid entry manually.") from exc
        if not isinstance(prefs, dict) or section in prefs and not isinstance(prefs[section], dict):
            raise ValueError("Existing editor config has an invalid MCP section")
        values = prefs.setdefault(section, {})
        if "simgrid" in values:
            return {"path":str(output),"status":"existing"}
        if editor == "vscode":
            entry["type"] = "stdio"
        values["simgrid"] = entry
        text = json.dumps(prefs, ensure_ascii=False, indent=2) + "\n"
    output.parent.mkdir(parents=True, exist_ok=True)
    with NamedTemporaryFile(mode="w", encoding="utf-8", dir=output.parent, delete=False) as tmp:
        tmp.write(text)
        path = Path(tmp.name)
    try:
        if output.is_symlink() or (output.read_text() if output.exists() else "") != original:
            raise ValueError("Editor configuration changed during setup. Retry with the updated file.")
        if output.exists():
            path.chmod(output.stat().st_mode & 0o777)
        os.replace(path, output)
    finally:
        path.unlink(missing_ok=True)
    return {"path":str(output),"status":"installed"}
