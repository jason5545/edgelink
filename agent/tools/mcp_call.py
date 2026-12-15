"""Tiny MCP client for scripted call tests: python mcp_call.py '<json list of [tool, args]>'.

Prints each tool result. Used to drive the call agent without an LLM.
"""
import json
import os
import sys
import time
import urllib.request

URL = "http://127.0.0.1:47823/mcp"
TOKEN = open(os.path.expanduser("~/Library/Application Support/EdgeLink/agent/mcp-token")).read().strip()


def post(body, session=None):
    req = urllib.request.Request(URL, data=json.dumps(body).encode(), method="POST")
    req.add_header("Authorization", f"Bearer {TOKEN}")
    req.add_header("Content-Type", "application/json")
    req.add_header("Accept", "application/json, text/event-stream")
    if session:
        req.add_header("mcp-session-id", session)
    with urllib.request.urlopen(req, timeout=120) as resp:
        sid = resp.headers.get("mcp-session-id") or session
        raw = resp.read().decode()
    for line in raw.splitlines():
        if line.startswith("data:"):
            return sid, json.loads(line[5:])
    return sid, json.loads(raw) if raw.strip() else None


def main():
    steps = json.loads(sys.argv[1])
    sid, _ = post({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {
        "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "mcp_call", "version": "0"}}})
    post({"jsonrpc": "2.0", "method": "notifications/initialized"}, sid)
    t0 = time.monotonic()
    for i, (tool, args) in enumerate(steps, 1):
        _, res = post({"jsonrpc": "2.0", "id": i, "method": "tools/call", "params": {"name": tool, "arguments": args}}, sid)
        result = res.get("result", res)
        content = result.get("structuredContent") or [c.get("text") for c in result.get("content", [])]
        print(f"[{time.monotonic() - t0:5.1f}s] {tool} {json.dumps(args, ensure_ascii=False)} -> {json.dumps(content, ensure_ascii=False)}", flush=True)


if __name__ == "__main__":
    main()
