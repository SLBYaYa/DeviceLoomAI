"""HTTP transport for the optional self-hosted team store."""
import asyncio
from contextlib import asynccontextmanager
import os
import re
from urllib.parse import urlsplit

import httpx

from team_host import MAX_BLOB


def connection(config):
    base = config["server"].rstrip("/")
    address = urlsplit(base)
    if address.username or address.password or address.query or address.fragment or not (
            address.scheme == "https" and address.hostname or
            address.scheme == "http" and address.hostname in {"127.0.0.1","localhost","::1"}):
        raise ValueError("Team storage needs HTTPS, or HTTP on loopback for development")
    if not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,63}", config.get("project","")):
        raise ValueError("Invalid team storage project ID")
    key = config.get("token_env", "")
    token = os.getenv(key)
    if not token:
        raise ValueError(f"Set the team credential in {key or 'token_env'}")
    return base + "/v1/projects/" + config["project"], {"Authorization":"Bearer " + token}


def check(response):
    if response.is_error:
        try:
            detail = response.json().get("error")
        except ValueError:
            detail = None
        raise ValueError(detail or f"Team service HTTP {response.status_code}")



@asynccontextmanager
async def client_for(headers, timeout):
    try:
        async with httpx.AsyncClient(headers=headers, timeout=timeout) as client:
            yield client
    except httpx.HTTPError as exc:
        raise ValueError(f"Team host connection failed ({type(exc).__name__})") from None

async def request(config, method="GET", suffix="", body=None):
    url, headers = connection(config)
    async with client_for(headers, 30) as client:
        response = await client.request(method, url + suffix, json=body)
        check(response)
        return response.json() if response.content else None


async def upload(config, key, path):
    url, headers = connection(config)
    headers["Content-Type"] = "application/zip"
    headers["Content-Length"] = str(path.stat().st_size)
    async def chunks():
        # Chunked file reads stay off the event loop on external drives.
        with path.open("rb") as file:
            while block := await asyncio.to_thread(file.read, 1024**2):
                yield block
    async with client_for(headers, 120) as client:
        response = await client.put(url + "/artifacts/" + key, content=chunks())
        check(response)


async def download(config, key, path):
    url, headers = connection(config)
    async with client_for(headers, 120) as client:
        async with client.stream("GET", url + "/artifacts/" + key) as response:
            if response.is_error:
                await response.aread()
                check(response)
            if int(response.headers.get("content-length", "0")) > MAX_BLOB:
                raise ValueError("Team archive exceeds the transfer limit")
            count = 0
            with path.open("wb") as file:
                async for chunk in response.aiter_bytes(1024**2):
                    count += len(chunk)
                    if count > MAX_BLOB:
                        raise ValueError("Team archive exceeds the transfer limit")
                    await asyncio.to_thread(file.write, chunk)
