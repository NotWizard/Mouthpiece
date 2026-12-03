#!/usr/bin/env python3
"""Check the real Qwen HTTP wrapper without starting lifespan or loading a model."""
import asyncio
import importlib.util
from pathlib import Path

launcher = Path(__file__).resolve().parents[1] / "Native/RuntimeHelpers/qwen-launcher.py"
spec = importlib.util.spec_from_file_location("mouthpiece_qwen_launcher", launcher)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
module.reject_browser_origins()
from mlx_qwen3_asr import server

app = server.create_app(server.ServerConfig(model="unloaded-fixture", api_keys=["synthetic-key"]))


async def request(method, path, headers):
    messages, complete, received = [], asyncio.Event(), False

    async def receive():
        nonlocal received
        if not received:
            received = True
            return {"type": "http.request", "body": b"", "more_body": False}
        await complete.wait()
        return {"type": "http.disconnect"}

    async def send(message):
        messages.append(message)
        if message["type"] == "http.response.body" and not message.get("more_body", False):
            complete.set()

    scope = {"type": "http", "asgi": {"version": "3.0"}, "http_version": "1.1", "scheme": "http",
             "method": method, "path": path, "raw_path": path.encode(), "root_path": "", "query_string": b"",
             "headers": headers, "client": ("127.0.0.1", 1), "server": ("127.0.0.1", 2)}
    await asyncio.wait_for(app(scope, receive, send), timeout=2)
    return next(message["status"] for message in messages if message["type"] == "http.response.start")


async def main():
    authorized = [(b"authorization", b"Bearer synthetic-key")]
    assert await request("GET", "/v1/models", authorized) == 200
    assert await request("GET", "/v1/models", []) == 401
    assert await request("GET", "/v1/models", [(b"authorization", b"Bearer wrong-key")]) == 403
    for origin in (b"", b"null", b"https://example.invalid"):
        for method, path in (("GET", "/v1/models"), ("POST", "/v1/audio/transcriptions"), ("OPTIONS", "/v1/audio/transcriptions")):
            headers = authorized + [(b"origin", origin)]
            if method == "OPTIONS":
                headers.append((b"access-control-request-method", b"POST"))
            assert await request(method, path, headers) == 401, (method, origin)
    assert app.state.server.session is None, "The check must not load or infer with a model"
    print("PASS: real Qwen ASGI Origin/auth contracts; lifespan and model loading not started")


asyncio.run(main())
