"""Federate trusted personal SimGrid hosts through OpenSSH and isolate project branches."""
import asyncio
import re
import subprocess
from pathlib import Path
from uuid import uuid4

from control import Connection, STATE, hosts


def git(path, *args):
    result = subprocess.run(["git", "-C", str(path), *args], capture_output=True, text=True)
    if result.returncode:
        raise ValueError((result.stderr or result.stdout).strip())
    return result.stdout.strip()


def worktree(project, name):
    if not re.fullmatch(r"[\w.-]{1,64}", name) or name.startswith(("-", ".")):
        raise ValueError("Name must be a short branch label")
    root = Path(git(Path(project).expanduser(), "rev-parse", "--show-toplevel")).resolve()
    branch = f"simgrid/{name}-{uuid4().hex[:8]}"
    directory = STATE / "worktrees" / branch.split("/")[-1]
    directory.parent.mkdir(parents=True, exist_ok=True)
    git(root, "worktree", "add", "-b", branch, str(directory), "HEAD")
    return {"directory": str(directory), "branch": branch, "source": str(root)}


def register(mcp, leases, queues, run):
    peers = {}

    @mcp.tool()
    def farm_hosts() -> list[str]:
        """List configured SSH hosts, including Tailscale SSH aliases."""
        return sorted(hosts())

    @mcp.tool()
    async def farm_connect(host: str) -> dict:
        """Start an authenticated SSH MCP session and discover its devices and tools."""
        if host not in hosts() or host == "local":
            raise ValueError("Choose a configured remote host")
        peer = peers.get(host)
        if peer is None:
            peer = peers[host] = Connection(host)
        try:
            client = await asyncio.shield(peer.ready)
            return {"devices": await peer.call("list_devices", {}),
                    "tools": [t.name for t in (await client.list_tools()).tools if not t.name.startswith("farm_")]}
        except Exception:
            if peers.get(host) is peer:
                peers.pop(host)
            await peer.close()
            raise

    @mcp.tool()
    async def farm_call(host: str, tool: str, arguments: dict) -> dict:
        """Call a tool on a connected host. Claim its devices there before use. Project paths are remote."""
        if host not in peers or tool.startswith("farm_"):
            raise ValueError("Connect the host first and select a device or project tool")
        return {"host": host, "result": await peers[host].call(tool, arguments)}

    @mcp.tool()
    async def farm_disconnect(host: str) -> str:
        """Close this remote session and release its claims."""
        peer = peers.pop(host, None)
        if peer:
            await peer.close()
        return host

    @mcp.tool()
    async def create_project_worktree(project: str, name: str) -> dict:
        """Create a new Git branch and isolated project copy from the project's HEAD commit."""
        return await asyncio.to_thread(worktree, project, name)

    @mcp.tool()
    async def project_worktrees(project: str) -> str:
        """List a project's worktrees and their branches."""
        return await asyncio.to_thread(git, Path(project).expanduser(), "worktree", "list", "--porcelain")


    async def cleanup():
        await asyncio.gather(*(peer.close() for peer in peers.values()), return_exceptions=True)
        peers.clear()

    return cleanup
