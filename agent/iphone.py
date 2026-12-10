"""Control an explicitly paired iOS device through a local Appium XCUITest server."""
import json
import socket
from urllib.parse import quote

import httpx

from devices import device_kind, target_id


class AppiumSessions:
    def __init__(self):
        self.sessions = {}

    @staticmethod
    async def request(method, url, payload=None, timeout=30):
        try:
            async with httpx.AsyncClient(timeout=timeout, trust_env=False) as client:
                response = await client.request(method, url, json=payload)
        except httpx.RequestError as exc:
            raise ValueError(f"Local Appium server did not respond: {exc}") from exc
        try:
            value = response.json()["value"]
        except (ValueError, KeyError) as exc:
            raise ValueError(f"Unexpected Appium response (HTTP {response.status_code})") from exc
        if not response.is_success or isinstance(value, dict) and value.get("error"):
            message = value.get("message", value) if isinstance(value, dict) else value
            raise ValueError(f"Appium {response.status_code}: {str(message)[:1000]}")
        return value

    async def connect(self, device, port, wda_port):
        if not 1 <= port <= 65535 or not 0 <= wda_port <= 65535:
            raise ValueError("Invalid TCP port")
        if device in self.sessions:
            try:
                await self.command(device, "GET", "/timeouts")
                return device
            except ValueError as exc:
                if "invalid session" not in str(exc).lower() and "404" not in str(exc):
                    raise
                self.sessions.pop(device, None)
        if not wda_port:
            with socket.socket() as probe:
                probe.bind(("127.0.0.1", 0))
                wda_port = probe.getsockname()[1]
        base = f"http://127.0.0.1:{port}/session"
        caps = {"appium:udid": target_id(device), "appium:noReset": True, "appium:newCommandTimeout": 90}
        if device_kind(device) == "android":
            caps.update({"platformName": "Android", "browserName": "Chrome", "appium:automationName": "UiAutomator2",
                         "appium:systemPort": wda_port})
        else:
            caps.update({"platformName": "iOS", "appium:automationName": "XCUITest",
                         "appium:wdaLocalPort": wda_port, "appium:includeSafariInWebviews": True})
        result = await self.request("POST", base, {"capabilities": {"alwaysMatch": caps}}, timeout=240)
        self.sessions[device] = base + "/" + quote(result["sessionId"], safe="")
        return device

    async def close(self, device):
        url = self.sessions.pop(device, None)
        if url:
            try:
                await self.request("DELETE", url, timeout=8)
            except ValueError:
                # An unreachable driver expires abandoned sessions after newCommandTimeout.
                pass

    async def command(self, device, method, path, payload=None):
        url = self.sessions.get(device)
        if not url:
            raise ValueError("Connect a local Appium session for this target with connect_ios_controls or connect_browser")
        return await self.request(method, url + path, payload)

    async def mobile(self, device, command, arguments):
        return await self.command(device, "POST", "/execute/sync",
                                  {"script": "mobile: " + command, "args": [arguments]})

    async def tap_element(self, device, selector, value):
        strategy = "accessibility id"
        if selector == "label":
            strategy = "-ios predicate string"
            value = "label == " + json.dumps(value, ensure_ascii=False)
        elements = await self.command(device, "POST", "/elements", {"using": strategy, "value": value})
        if len(elements) != 1:
            raise ValueError(f"Expected one matching accessibility element, found {len(elements)}")
        element = self.element_id(elements[0])
        return await self.command(device, "POST", f"/element/{element}/click", {})

    @staticmethod
    def element_id(element):
        return quote(element["element-6066-11e4-a52e-4f735466cecf"], safe="")

    async def type_text(self, device, text):
        element = await self.command(device, "GET", "/element/active")
        return await self.command(device, "POST", "/element/" + self.element_id(element) + "/value", {"text": text})
