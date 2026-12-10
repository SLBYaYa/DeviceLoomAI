"""Safari and Chrome DOM operations on a claimed local device via Appium."""
from contextlib import asynccontextmanager
from urllib.parse import urlsplit

from device_backend import app_action
from devices import canonical_device, device_kind


@asynccontextmanager
async def use_context(driver, device, context, window=None):
    contexts = await driver.command(device, "GET", "/contexts")
    if context == "NATIVE_APP" or context not in contexts:
        raise ValueError("Select a web context returned by browser_contexts")
    previous = await driver.command(device, "GET", "/context")
    if previous != context:
        await driver.command(device, "POST", "/context", {"name": context})
    try:
        if window:
            await driver.command(device, "POST", "/window", {"handle": window})
        yield
    finally:
        if previous != context:
            await driver.command(device, "POST", "/context", {"name": previous})


def register(mcp, leases, queues, run, driver):
    @mcp.tool()
    async def connect_browser(device: str, appium_port: int = 4723) -> list[str]:
        """Start local Mobile Safari or Chrome on this target and enumerate its Appium contexts."""
        async with queues[canonical_device(device)]:
            canonical = leases.require(device)
            await driver.connect(canonical, appium_port, 0)
            if device_kind(canonical) != "android":
                await app_action(run, canonical, "launch", "com.apple.mobilesafari")
            return await driver.command(canonical, "GET", "/contexts")

    @mcp.tool()
    async def browser_contexts(device: str) -> list[str]:
        """List current contexts. Select a WEBVIEW or CHROMIUM context for DOM operations."""
        async with queues[canonical_device(device)]:
            return await driver.command(leases.require(device), "GET", "/contexts")

    @mcp.tool()
    async def browser_windows(device: str, context: str) -> list[str]:
        """List browser window handles for a context to target a particular tab."""
        async with queues[canonical_device(device)]:
            canonical = leases.require(device)
            async with use_context(driver, canonical, context):
                return await driver.command(canonical, "GET", "/window/handles")

    @mcp.tool()
    async def browser_navigate(device: str, context: str, url: str, window: str | None = None) -> str:
        """Navigate the chosen Safari/Chrome tab to an HTTP(S) URL."""
        parts = urlsplit(url)
        if parts.scheme not in {"http", "https"} or not parts.hostname:
            raise ValueError("Provide an absolute HTTP or HTTPS URL")
        async with queues[canonical_device(device)]:
            canonical = leases.require(device)
            async with use_context(driver, canonical, context, window):
                await driver.command(canonical, "POST", "/url", {"url": url})
                return await driver.command(canonical, "GET", "/url")

    @mcp.tool()
    async def browser_source(device: str, context: str, window: str | None = None, limit: int = 32000) -> dict:
        """Read URL, title and a bounded excerpt of HTML from the selected browser page."""
        if not 1 <= limit <= 128000:
            raise ValueError("Choose a source limit of 1 to 128000 characters")
        async with queues[canonical_device(device)]:
            canonical = leases.require(device)
            async with use_context(driver, canonical, context, window):
                script = """const html = document.documentElement.outerHTML;
                return {url: location.href, title: document.title, html: html.slice(0, arguments[0]),
                        truncated: html.length > arguments[0]};"""
                return await driver.command(canonical, "POST", "/execute/sync", {"script": script, "args": [limit]})

    @mcp.tool()
    async def browser_find(device: str, context: str, css: str, window: str | None = None) -> dict:
        """Find CSS matches in the selected page. Return count and at most 25 summaries."""
        async with queues[canonical_device(device)]:
            canonical = leases.require(device)
            async with use_context(driver, canonical, context, window):
                script = """const nodes = document.querySelectorAll(arguments[0]);
                return {count: nodes.length, matches: Array.from(nodes).slice(0,25).map(el => ({
                    tag: el.localName, id: el.id, text: el.textContent.trim().slice(0,256),
                    label: el.getAttribute('aria-label')}))};"""
                return await driver.command(canonical, "POST", "/execute/sync", {"script": script, "args": [css]})

    @mcp.tool()
    async def browser_tap(device: str, context: str, css: str, window: str | None = None) -> str:
        """Click the unique element matching a CSS selector in the selected tab."""
        async with queues[canonical_device(device)]:
            canonical = leases.require(device)
            async with use_context(driver, canonical, context, window):
                elements = await driver.command(canonical, "POST", "/elements", {"using": "css selector", "value": css})
                if len(elements) != 1:
                    raise ValueError(f"Expected one CSS match, found {len(elements)}")
                key = driver.element_id(elements[0])
                await driver.command(canonical, "POST", "/element/" + key + "/click", {})
                return canonical
