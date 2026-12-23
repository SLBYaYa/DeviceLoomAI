"""SimGrid MCP client over local stdio or an explicitly configured SSH host."""
import argparse
import asyncio
import json
import os
import re
import shlex
import sys
from contextlib import asynccontextmanager
from pathlib import Path

from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client

HERE = Path(__file__).resolve().parent
STATE = Path(os.environ.get("SIMGRID_HOME", Path.home() / "Library/Application Support/SimGrid"))


def hosts():
    path = STATE / "hosts.json"
    return json.loads(path.read_text()) if path.is_file() else {}


def parameters(host=None, viewer=False, *, ai=False):
    entry = "live_host.py" if viewer else "server.py"
    if not host or host == "local":
        env = dict(os.environ, SIMGRID_INPUT_SOURCE="ai" if ai else "tool")
        return StdioServerParameters(command=sys.executable, args=[str(HERE / entry)], env=env)
    record = hosts().get(host)
    if not isinstance(record, dict):
        raise ValueError(f"Unknown host {host!r}. Configure {STATE / 'hosts.json'}.")
    alias, root = record["ssh"], record["directory"]
    if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9@._-]*", alias) or not root.startswith("/"):
        raise ValueError("Use an SSH config alias and an absolute remote project directory")
    command = shlex.join([root.rstrip("/") + "/build/agent-venv/bin/python", root.rstrip("/") + "/agent/" + entry])
    return StdioServerParameters(command="ssh", args=["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-T", alias, command])


@asynccontextmanager
async def connect(host=None, *, viewer=False, ai=False):
    async with stdio_client(parameters(host, viewer, ai=ai)) as streams, ClientSession(*streams) as client:
        await client.initialize()
        yield client


def as_json(result):
    if result.isError:
        raise ValueError("\n".join(item.text for item in result.content if item.type == "text"))
    if result.structuredContent is not None:
        data = result.structuredContent
        return data["result"] if isinstance(data, dict) and set(data) == {"result"} else data
    if len(result.content) == 1 and result.content[0].type == "text":
        value = result.content[0].text
        if value.lstrip().startswith(("{", "[")):
            try:
                return json.loads(value)
            except ValueError:
                pass
        return value
    return [item.model_dump(mode="json", exclude_none=True) for item in result.content]


class Connection:
    """Keep MCP's stdio context in the same task from enter to exit."""
    def __init__(self, host=None, *, viewer=False, inventory=None):
        self.inventory = inventory
        self.host = host
        self.viewer = viewer
        self.ready = asyncio.get_running_loop().create_future()
        self.stopped = asyncio.Event()
        # Viewing a shared device only needs discovery and the shared video source.
        # Reserve a private MCP process and input lease for actual control.
        self.task = None if inventory else asyncio.create_task(self._serve())

    def warm(self):
        if self.task is None and not self.stopped.is_set():
            self.task = asyncio.create_task(self._serve())

    async def _serve(self):
        try:
            async with connect(self.host, viewer=self.viewer) as client:
                self.ready.set_result(client)
                await self.stopped.wait()
        except Exception as error:
            if not self.ready.done():
                self.ready.set_exception(RuntimeError(str(error)))

    async def call(self, tool, arguments):
        if self.stopped.is_set():
            raise RuntimeError("Device connection closed")
        if self.inventory and tool == "list_devices" and not arguments:
            return await self.inventory()
        self.warm()
        client = await asyncio.wait_for(asyncio.shield(self.ready), timeout=30)
        return as_json(await client.call_tool(tool, arguments))

    async def close(self):
        self.stopped.set()
        if self.task is not None:
            await self.task
            if self.ready.done() and not self.ready.cancelled():
                self.ready.exception()  # A speculative warmup may have failed without a caller.


async def cli(args):
    async with connect(args.host) as client:
        if args.tool == "tools":
            return [t.model_dump(mode="json", exclude_none=True) for t in (await client.list_tools()).tools]
        for device in args.claim:
            as_json(await client.call_tool("claim_device", {"device": device}))
        if args.tool == "batch":
            calls = json.load(sys.stdin)
            return [as_json(await client.call_tool(step["tool"], step.get("arguments", {}))) for step in calls]
        arguments = json.load(sys.stdin) if args.arguments == "-" else json.loads(args.arguments)
        return as_json(await client.call_tool(args.tool, arguments))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", help="alias from hosts.json, uses the remote host's files and devices")
    parser.add_argument("--claim", action="append", default=[], metavar="DEVICE")
    parser.add_argument("tool", help="tools, batch (JSON array from stdin), or a tool name")
    parser.add_argument("arguments", nargs="?", default="{}", help="JSON object, or - for stdin")
    try:
        print(json.dumps(asyncio.run(cli(parser.parse_args())), ensure_ascii=False, indent=2))
    except (Exception, KeyboardInterrupt) as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
