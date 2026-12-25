"""Scripted 0800-080-123 probe: wait for the IVR question, say one phrase, report the reply, hang up.

Hard cap 55 s per call (test rule: under 60 s, hang up before a human agent).
"""
import json
import sys
import time

sys.path.insert(0, __file__.rsplit("/", 1)[0])
from mcp_call import post  # noqa: E402

PHRASE = sys.argv[1] if len(sys.argv) > 1 else "查詢帳單。"
CAP = 55


def main():
    sid, _ = post({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {
        "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "ivr_probe", "version": "0"}}})
    post({"jsonrpc": "2.0", "method": "notifications/initialized"}, sid)
    ids = iter(range(1, 1000))
    t0 = time.monotonic()

    def call(tool, **args):
        _, res = post({"jsonrpc": "2.0", "id": next(ids), "method": "tools/call",
                       "params": {"name": tool, "arguments": args}}, sid)
        out = res["result"].get("structuredContent") or res["result"]
        print(f"[{time.monotonic() - t0:5.1f}s] {tool} {json.dumps(args, ensure_ascii=False)} -> "
              f"{json.dumps(out, ensure_ascii=False)}", flush=True)
        return out

    def left():
        return CAP - (time.monotonic() - t0)

    try:
        call("call_dial", number="0800080123")
        heard = ""
        while left() > 20 and "業務" not in heard:
            heard += "".join(call("call_listen", timeout_s=min(10, left() - 20)).get("heard", []))
        if "業務" in heard:
            call("call_say", text=PHRASE)
            reply = ""
            while left() > 3 and not reply:
                reply = "".join(call("call_listen", timeout_s=min(15, left() - 3)).get("heard", []))
    finally:
        call("call_hangup")


if __name__ == "__main__":
    main()
