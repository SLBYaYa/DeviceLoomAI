"""Git worktree review/integration and local app previews."""
import asyncio
import os
from pathlib import Path
import signal
import socket
import subprocess
from typing import Literal

from control import STATE
from farm import git


def managed_tree(path):
    directory = Path(path).expanduser().resolve()
    if directory.parent != (STATE / "worktrees").resolve():
        raise ValueError("Select a SimGrid-created worktree")
    branch = git(directory, "symbolic-ref", "--short", "HEAD")
    if not branch.startswith("simgrid/"):
        raise ValueError("Expected the original SimGrid branch")
    return directory, branch


def register(mcp, leases, queues, run):
    previews = {}

    @mcp.tool()
    async def worktree_changes(directory: str) -> dict:
        """Review the isolated checkout, including its uncommitted file names and tracked diff."""
        path, branch = managed_tree(directory)
        return {"branch": branch, "status": await asyncio.to_thread(git, path, "status", "--short"),
                "patch": await asyncio.to_thread(git, path, "diff", "HEAD")}

    @mcp.tool()
    async def merge_project_worktree(project: str, directory: str) -> str:
        """Fast-forward a clean project checkout to committed work on its SimGrid branch."""
        tree, branch = managed_tree(directory)
        dest = Path(project).resolve()
        if tree == dest or git(tree,"rev-parse","--path-format=absolute","--git-common-dir") != git(dest,"rev-parse","--path-format=absolute","--git-common-dir"):
            raise ValueError("Select a different checkout in the same repository")
        if git(tree,"status","--porcelain") or git(dest,"status","--porcelain"):
            raise ValueError("Commit or save outstanding work before merging")
        return await asyncio.to_thread(git, dest, "merge", "--ff-only", branch)

    @mcp.tool()
    async def remove_project_worktree(directory: str) -> dict:
        """Remove a clean SimGrid checkout while preserving its Git branch and commits."""
        path, branch = managed_tree(directory)
        await asyncio.to_thread(git, path, "worktree", "remove", str(path))
        return {"removed":str(path),"retained_branch":branch}

    @mcp.tool()
    async def start_web_preview(project: str, framework: Literal["flutter", "expo"]) -> dict:
        """Start this local project's Flutter Web or Expo web preview on loopback (no device claim required)."""
        path = Path(project).expanduser().resolve()
        if not (path / ("pubspec.yaml" if framework == "flutter" else "package.json")).is_file():
            raise ValueError("Select a project with the framework's manifest")
        key = str(path)
        if key in previews and previews[key][0].returncode is None:
            return previews[key][1]
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0)); port = probe.getsockname()[1]
        if framework == "flutter":
            command = ["flutter","run","-d","web-server","--web-hostname","127.0.0.1","--web-port",str(port)]
        else:
            executable = path / "node_modules/.bin" / ("expo.cmd" if os.name=="nt" else "expo")
            if not executable.is_file():
                raise ValueError("Install the project's Expo dependencies first")
            command = [str(executable),"start","--web","--localhost","--port",str(port)]
        logs = STATE / "previews"
        logs.mkdir(parents=True, exist_ok=True)
        from tempfile import NamedTemporaryFile
        with NamedTemporaryFile(prefix=framework+"-",suffix=".log",dir=logs,delete=False) as output:
            proc = await asyncio.create_subprocess_exec(*command,cwd=path,stdout=output,stderr=subprocess.STDOUT,
                                                       stdin=subprocess.PIPE,start_new_session=os.name!="nt")
        result = {"url": f"http://127.0.0.1:{port}","log":output.name,"project":key}
        previews[key] = (proc, result)
        for _ in range(240):
            if proc.returncode is not None:
                raise ValueError(f"Preview exited {proc.returncode}. See {output.name}")
            try:
                reader, writer = await asyncio.open_connection("127.0.0.1",port)
                writer.close();await writer.wait_closed()
                return result
            except OSError:
                await asyncio.sleep(.25)
        return dict(result, status="starting")

    @mcp.tool()
    async def stop_web_preview(project: str) -> str:
        """Stop the preview launched by this session."""
        entry = previews.pop(str(Path(project).expanduser().resolve()),None)
        if entry and entry[0].returncode is None:
            proc = entry[0]
            if os.name=="nt": proc.terminate()
            else: os.killpg(proc.pid,signal.SIGTERM)
            try: await asyncio.wait_for(proc.wait(),5)
            except asyncio.TimeoutError:
                if os.name=="nt": proc.kill()
                else: os.killpg(proc.pid,signal.SIGKILL)
                await proc.wait()
        return "stopped"

    async def cleanup():
        await asyncio.gather(*(stop_web_preview(project) for project in list(previews)),return_exceptions=True)
    return cleanup
