"""User-initiated real-device farm sessions. Credentials stay on the machine."""
import asyncio
import base64
import json
import os
import secrets
from dataclasses import dataclass
from functools import partial
from typing import Callable, Literal
from urllib import error, request
from urllib.parse import quote, urlsplit, urlunsplit
from mcp.server.fastmcp import Image


PROVIDERS = {
    "browserstack": ("https://hub-cloud.browserstack.com/wd/hub", "BROWSERSTACK_USERNAME", "BROWSERSTACK_ACCESS_KEY"),
    "sauce": ("https://ondemand.us-west-1.saucelabs.com/wd/hub", "SAUCE_USERNAME", "SAUCE_ACCESS_KEY"),
}


def api_location(provider):
    url, user, key = PROVIDERS[provider]
    catalog = "https://api-cloud.browserstack.com/app-automate/devices.json"
    if provider == "sauce":
        region = os.getenv("SAUCE_REGION", "us-west-1")
        if region not in ("us-west-1", "eu-central-1", "us-east-4", "asia-south-2"):
            raise ValueError("Unknown Sauce Labs region")
        url = url.replace("us-west-1", region)
        catalog = f"https://api.{region}.saucelabs.com/v1/rdc/devices"
    return url, catalog, user, key


def authorized_json(provider, url, method, payload=None):
    _, _, user, key = api_location(provider)
    if not os.getenv(user) or not os.getenv(key):
        raise ValueError(f"Configure {user} and {key} on the host")
    credentials = base64.b64encode(f"{os.environ[user]}:{os.environ[key]}".encode()).decode()
    data = json.dumps(payload).encode() if payload is not None else None
    req = request.Request(url, data, method=method, headers={
        "Authorization": "Basic " + credentials, "Content-Type": "application/json"})
    try:
        with request.urlopen(req, timeout=150) as response:
            return json.load(response)
    except error.HTTPError as exc:
        try:
            code = json.load(exc)["value"]["error"]
        except (KeyError, TypeError, ValueError):
            code = exc.reason
        raise ValueError(f"{provider} HTTP {exc.code}: {code}") from None


def webdriver(provider, method, path, payload=None):
    endpoint, _, _, _ = api_location(provider)
    return authorized_json(provider, endpoint + path, method, payload).get("value")


def aws_webdriver(endpoint, method, path, payload=None):
    url = urlsplit(endpoint)
    if url.scheme != "https" or not url.hostname or not url.hostname.endswith((".api.aws", ".amazonaws.com")):
        raise ValueError("Device Farm returned an unexpected Appium endpoint")
    location = urlunsplit((url.scheme, url.netloc, url.path.rstrip("/") + path, url.query, ""))
    data = json.dumps(payload).encode() if payload is not None else None
    req = request.Request(location, data, method=method, headers={"Content-Type": "application/json"})
    try:
        with request.urlopen(req, timeout=150) as response:
            return json.load(response).get("value")
    except error.HTTPError as exc:
        raise ValueError(f"Device Farm Appium HTTP {exc.code}") from None
    except error.URLError:
        raise ValueError("Could not reach the Device Farm Appium service") from None


@dataclass
class Session:
    webdriver: Callable
    prefix: str
    aws_arn: str | None = None


def register(mcp, leases, queues, run):
    active = {}

    async def start(driver, capabilities, aws_arn=None):
        result = await asyncio.to_thread(driver, "POST", "/session", {"capabilities": {"alwaysMatch": capabilities}})
        identifier = result["sessionId"]
        handle = secrets.token_urlsafe(18)
        active[handle] = Session(driver, "/session/" + quote(identifier, safe=""), aws_arn)
        return {"handle": handle, "session_id": identifier, "capabilities": result.get("capabilities", {})}

    async def aws(command, *args):
        return json.loads(await run("aws", "devicefarm", command, *args,
                                    "--region", "us-west-2", "--output", "json", timeout=60))

    @mcp.tool()
    async def cloud_device_catalog(provider: Literal["browserstack", "sauce", "aws"]) -> list[dict]:
        """List devices advertised by the configured provider without starting a session."""
        if provider == "aws":
            return json.loads(await run("aws", "devicefarm", "list-devices", "--region", "us-west-2",
                                        "--output", "json"))["devices"]
        _, location, _, _ = api_location(provider)
        data = await asyncio.to_thread(authorized_json, provider, location, "GET")
        if not isinstance(data, list):
            raise ValueError("The provider returned an unexpected catalog response")
        return data

    @mcp.tool()
    async def cloud_device_start(provider: Literal["browserstack", "sauce"], capabilities: dict) -> dict:
        """Start a billed Appium device using an uploaded app reference and W3C capabilities."""
        return await start(partial(webdriver, provider), capabilities)

    @mcp.tool()
    async def aws_device_start(project_arn: str, device_arn: str, capabilities: dict,
                               app_arn: str = "", name: str = "SimGrid", appium_version: Literal[2, 3] = 3) -> dict:
        """Rent a device in AWS Device Farm and open its Appium session. Starts a billed remote access session."""
        configuration = {"parameters": {"appium:version": str(appium_version)}}
        args = ["--project-arn", project_arn, "--device-arn", device_arn, "--name", name,
                "--configuration", json.dumps(configuration)]
        if app_arn:
            args += ["--app-arn", app_arn]
        remote = (await aws("create-remote-access-session", *args))["remoteAccessSession"]
        arn = remote["arn"]
        try:
            loop = asyncio.get_running_loop()
            deadline = loop.time() + 240
            while loop.time() < deadline and remote["status"] not in {"STOPPING", "COMPLETED"}:
                endpoints = remote.get("endpoints", {})
                if remote["status"] == "RUNNING" and endpoints.get("remoteDriverEndpoint"):
                    result = await start(partial(aws_webdriver, endpoints["remoteDriverEndpoint"]), capabilities, arn)
                    result.update(arn=arn, interactive_url=endpoints.get("interactiveEndpoint"))
                    return result
                await asyncio.sleep(2)
                remote = (await aws("get-remote-access-session", "--arn", arn))["remoteAccessSession"]
            raise ValueError(f"Device Farm ended the remote session before Appium became available: {arn}")
        except BaseException:
            try:
                await aws("stop-remote-access-session", "--arn", arn)
            except Exception:
                raise ValueError(f"Could not stop Device Farm session after a start failure: {arn}") from None
            raise

    async def operation(handle, verb, path, data=None):
        if handle not in active:
            raise ValueError("Open a cloud device in this MCP session first")
        session = active[handle]
        return await asyncio.to_thread(session.webdriver, verb, session.prefix + path, data)

    @mcp.tool()
    async def cloud_device_ui(handle: str) -> str:
        """Read the current cloud device UI source."""
        return await operation(handle, "GET", "/source")

    @mcp.tool()
    async def cloud_device_screenshot(handle: str) -> Image:
        """Capture the current cloud device screen."""
        return Image(data=base64.b64decode(await operation(handle, "GET", "/screenshot")), format="png")

    @mcp.tool()
    async def cloud_device_actions(handle: str, actions: list[dict]) -> str:
        """Send a W3C actions sequence for touch or keyboard input on the session."""
        await operation(handle, "POST", "/actions", {"actions": actions})
        return "sent"

    @mcp.tool()
    async def cloud_device_tap(handle: str, x: float, y: float) -> str:
        """Tap normalized coordinates from the current cloud-device screenshot."""
        if not (0 <= x <= 1 and 0 <= y <= 1):
            raise ValueError("Coordinates must be between 0 and 1")
        rect = await operation(handle, "GET", "/window/rect")
        width, height = rect["width"], rect["height"]
        if width <= 0 or height <= 0:
            raise ValueError("The cloud device returned an invalid viewport")
        actions = [{"type": "pointer", "id": "finger", "parameters": {"pointerType": "touch"}, "actions": [
            {"type": "pointerMove", "duration": 0, "x": min(int(x * width), width - 1),
             "y": min(int(y * height), height - 1)},
            {"type": "pointerDown", "button": 0}, {"type": "pause", "duration": 70},
            {"type": "pointerUp", "button": 0}]}]
        return await cloud_device_actions(handle, actions)

    @mcp.tool()
    async def cloud_device_stop(handle: str) -> str:
        """End a billed Appium session."""
        session = active.get(handle)
        if not session:
            raise ValueError("Open a cloud device in this MCP session first")
        if session.aws_arn:
            try:
                await operation(handle, "DELETE", "")
            finally:
                await aws("stop-remote-access-session", "--arn", session.aws_arn)
                active.pop(handle, None)
        else:
            await operation(handle, "DELETE", "")
            active.pop(handle, None)
        return "closed"

    @mcp.tool()
    async def aws_devicefarm_schedule(project_arn: str, pool_arn: str, app_arn: str, test: dict, name: str) -> dict:
        """Start a billed AWS Device Farm run using already uploaded app/test artifacts and an existing pool."""
        return json.loads(await run("aws", "devicefarm", "schedule-run", "--project-arn", project_arn,
                                    "--device-pool-arn", pool_arn, "--app-arn", app_arn, "--test", json.dumps(test),
                                    "--name", name, "--region", "us-west-2", "--output", "json"))

    @mcp.tool()
    async def aws_devicefarm_result(run_arn: str) -> dict:
        """Read AWS Device Farm status, results and downloadable artifact links."""
        status, files = await asyncio.gather(
            run("aws", "devicefarm", "get-run", "--arn", run_arn, "--region", "us-west-2", "--output", "json"),
            run("aws", "devicefarm", "list-artifacts", "--arn", run_arn, "--type", "FILE",
                "--region", "us-west-2", "--output", "json"))
        return {"run": json.loads(status)["run"], "artifacts": json.loads(files)["artifacts"]}

    async def cleanup():
        for handle in list(active):
            try:
                await cloud_device_stop(handle)
            except Exception:
                # Provider session idle timeout remains the last resort on network loss.
                pass
    return cleanup
