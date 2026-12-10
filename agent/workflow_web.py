"""Page-scoped workflow steps against the mobile browser's W3C WebDriver session."""
import asyncio
import os
import time

from mobile_web import use_context

WEB = {"tap", "type", "clear", "assert_exists", "assert_not_exists", "wait_for", "press_key", "observe"}
WEB_KEYS = {"enter": "\ue007", "tab": "\ue004", "delete": "\ue003", "escape": "\ue00c"}


def web_only(step):
    if step["action"] == "select_web_context":
        return True
    if step.get("context") != "web":
        return False
    return all(web_only(child) for field in ("then", "else", "body") for child in step.get(field, []))


def check_css(pred):
    if not isinstance(pred, dict) or set(pred) != {"css_selector"} or not isinstance(pred["css_selector"], str) or not pred["css_selector"]:
        raise ValueError("Web targets require a css_selector")


def validate_web(step):
    action = step["action"]
    keys = {"action", "context", "id", "on_fail", "timeout_ms"}
    if action == "select_web_context":
        keys.update({"url_contains", "title_contains", "page_id"})
        if "page_id" in step and (type(step["page_id"]) is not int or step["page_id"] < 0):
            raise ValueError("Invalid page_id")
        if any(not isinstance(step[key], str) for key in {"url_contains", "title_contains"} & step.keys()):
            raise ValueError("Web page filters must be strings")
    elif action in WEB:
        if action in {"tap", "type", "clear", "assert_exists", "assert_not_exists", "wait_for"}:
            keys.add("predicate")
            check_css(step.get("predicate"))
        if action == "type":
            keys.update({"text", "clear_first"})
            if not isinstance(step.get("text"), str) or type(step.get("clear_first", False)) is not bool:
                raise ValueError("Invalid web text or clear_first")
        if action == "press_key":
            keys.add("key")
            if step.get("key") not in WEB_KEYS:
                raise ValueError("Unsupported web key")
        if action == "observe":
            keys.add("include")
            includes = step.get("include", ["page_info"])
            if not isinstance(includes, list) or not includes or set(includes) - {"ui_tree", "page_info"}:
                raise ValueError("Unsupported web observe inputs")
    else:
        raise ValueError(f"Unsupported web action {action}")
    if set(step) - keys:
        raise ValueError(f"Unsupported web options for {action}")
    return step


class WebSession:
    def __init__(self, device, driver=None):
        self.device = device
        self.driver = driver
        self.selection = None
        self.connected = False

    async def command(self, method, path, payload=None):
        return await self.driver.command(self.device, method, path, payload)

    async def select(self, step):
        if self.driver is None:
            from iphone import AppiumSessions
            self.driver = AppiumSessions()
        if not self.connected:
            await self.driver.connect(self.device, int(os.environ.get("SIMGRID_APPIUM_PORT", "4723")), 0)
            self.connected = True
        pages = []
        for ctx in await self.command("GET", "/contexts"):
            if ctx == "NATIVE_APP":
                continue
            async with use_context(self.driver, self.device, ctx):
                for window in await self.command("GET", "/window/handles"):
                    await self.command("POST", "/window", {"handle": window})
                    pages.append({"id": len(pages), "context": ctx, "window": window,
                                  "url": await self.command("GET", "/url"), "title": await self.command("GET", "/title")})
        for page in pages:
            if "page_id" in step and step["page_id"] != page["id"]:
                continue
            if any(step.get(key + "_contains", "").casefold() not in page[key].casefold() for key in ("title", "url")):
                continue
            self.selection = page
            return {"page": page, "pages": pages}
        raise ValueError("No mobile web page matched the supplied filters")

    async def present(self, pred):
        if not self.selection:
            raise ValueError("Select a web page with select_web_context before using it")
        async with use_context(self.driver, self.device, self.selection["context"], self.selection["window"]):
            rows = await self.command("POST", "/elements", {"using":"css selector", "value":pred["css_selector"]})
            return bool(rows)

    async def execute(self, step):
        if step["action"] == "select_web_context":
            return await self.select(step)
        if not self.selection:
            raise ValueError("Select a web page with select_web_context before using it")
        page = self.selection
        async with use_context(self.driver, self.device, page["context"], page["window"]):
            action = step["action"]
            if action == "observe":
                data = {}
                includes = step.get("include", ["page_info"])
                if "page_info" in includes:
                    data["page_info"] = {"title": await self.command("GET", "/title"), "url": await self.command("GET", "/url")}
                if "ui_tree" in includes:
                    data["ui_tree"] = (await self.command("GET", "/source"))[:128000]
                return data
            if action == "press_key":
                el = await self.command("GET", "/element/active")
                await self.command("POST", "/element/" + self.driver.element_id(el) + "/value", {"text": WEB_KEYS[step["key"]]})
                return
            css = step["predicate"]["css_selector"]
            deadline = time.monotonic() + step.get("timeout_ms", 10000 if action == "wait_for" else 0) / 1000
            while True:
                rows = await self.command("POST", "/elements", {"using": "css selector", "value": css})
                if action not in {"assert_exists", "assert_not_exists", "wait_for"}:
                    break
                if bool(rows) == (action != "assert_not_exists"):
                    return {"match_count": len(rows)}
                if time.monotonic() >= deadline:
                    raise ValueError(f"{action} failed for CSS selector {css}")
                await asyncio.sleep(min(0.2, max(0, deadline-time.monotonic())))
            if len(rows) != 1:
                raise ValueError(f"Expected one CSS match for {css}, found {len(rows)}")
            ref = "/element/" + self.driver.element_id(rows[0])
            if action == "tap":
                await self.command("POST", ref + "/click", {})
            if action == "clear" or step.get("clear_first"):
                await self.command("POST", ref + "/clear", {})
            if action == "type":
                await self.command("POST", ref + "/value", {"text": step["text"]})

    async def close(self):
        if self.connected:
            await self.driver.close(self.device)
