"""Opt-in, signed device inventory webhooks for a trusted team's receiver."""
import argparse
import asyncio
import hashlib
import hmac
import json
import os
import time
from urllib.request import Request, urlopen
from urllib.parse import urlsplit
from uuid import uuid4

from control import connect, as_json


def sign_and_send(url, secret, event):
    content = json.dumps(event, ensure_ascii=False, separators=(",", ":")).encode()
    signature = hmac.new(secret.encode(), content, hashlib.sha256).hexdigest()
    req = Request(url, content, headers={"Content-Type":"application/json","X-SimGrid-Signature":"sha256="+signature})
    with urlopen(req,timeout=10) as response:
        response.read(128)


async def watch(url, host, interval, secret):
    parsed = urlsplit(url)
    if parsed.scheme != "https" and not (parsed.scheme == "http" and parsed.hostname in ("localhost","127.0.0.1","::1")):
        raise ValueError("Use an HTTPS receiver, or HTTP on loopback")
    async with connect(host) as client:
        previous = {}
        while True:
            current = {d["udid"]:d for d in as_json(await client.call_tool("list_devices",{}))}
            changes = [("device.connected",current[i]) for i in current.keys()-previous.keys()]
            changes += [("device.disconnected",previous[i]) for i in previous.keys()-current.keys()]
            for kind, device in changes:
                event = {"id":uuid4().hex,"event":kind,"device":device,"timestamp":time.time()}
                for attempt in range(4):
                    try:
                        await asyncio.to_thread(sign_and_send,url,secret,event)
                        break
                    except OSError:
                        if attempt == 3: raise
                        await asyncio.sleep(2**attempt)
            previous = current
            await asyncio.sleep(interval)


if __name__=="__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url",required=True)
    parser.add_argument("--host")
    parser.add_argument("--interval",type=float,default=5)
    args = parser.parse_args()
    if args.interval < 1 or not os.environ.get("SIMGRID_WEBHOOK_SECRET"):
        parser.error("Set SIMGRID_WEBHOOK_SECRET and use interval >= 1 second")
    asyncio.run(watch(args.url,args.host,args.interval,os.environ["SIMGRID_WEBHOOK_SECRET"]))
