"""Use an explicitly configured OpenAI-compatible API, including local Ollama."""
import asyncio
import json
import os
from urllib import request
from urllib.parse import urlsplit


def _complete(prompt):
    base = os.environ.get("SIMGRID_MODEL_ENDPOINT", "").rstrip("/")
    model = os.environ.get("SIMGRID_MODEL", "")
    parts = urlsplit(base)
    if not model or (parts.scheme != "https" and not (parts.scheme == "http" and parts.hostname in ("localhost","127.0.0.1","::1"))):
        raise ValueError("设置 SIMGRID_MODEL 和 SIMGRID_MODEL_ENDPOINT。远端服务需 HTTPS，本机可使用 HTTP。")
    headers = {"Content-Type": "application/json"}
    token = os.environ.get("SIMGRID_MODEL_KEY")
    if token:
        headers["Authorization"] = "Bearer " + token
    body = {"model": model, "messages": [{"role": "user", "content": prompt}], "stream": False}
    req = request.Request(base + "/chat/completions", data=json.dumps(body).encode(), headers=headers)
    with request.urlopen(req,timeout=120) as response:
        answer = json.load(response)["choices"][0]["message"]["content"]
    if not isinstance(answer, str) or not answer.strip():
        raise ValueError("模型返回空文本")
    return answer


async def complete(prompt):
    return await asyncio.to_thread(_complete, prompt)
