"""EdgeLink call agent: MCP server that lets an LLM agent hold a phone call.

EdgeLinkMac relays the SIM call audio from the phone; this process hears the
far end (VAD + Qwen3-ASR) and speaks in Jason's cloned voice (Breeze TTS 2).
The MCP tools are turn based: listen -> decide -> say / press keys.

Privacy: no audio or transcript is written to disk. Logs carry sizes and
timings only. The transcript lives in memory for the current call.
"""

from __future__ import annotations

import argparse
import asyncio
import logging
import os
import secrets
import threading
import time
from typing import Any

import numpy as np

from .bridge import BridgeClient
from .speech import Speech, VoiceReference, agent_dir
from .vad import Segmenter

log = logging.getLogger("edgelink.call_agent")

DEFAULT_PORT = 47823
UPLINK_LEAD_IN = bytes(16_000 * 2 * 500 // 1000)  # 500 ms of silence


class CallAgent:
    def __init__(self, speech: Speech, max_call_seconds: float = 55.0) -> None:
        self.speech = speech
        self.max_call_seconds = max_call_seconds
        self._cap_task: asyncio.Task | None = None
        self.bridge = BridgeClient(self._on_event, self._on_downlink)
        self.segmenter = Segmenter()
        self._raw_utterances: asyncio.Queue[tuple[float, np.ndarray]] = asyncio.Queue()
        self._heard: asyncio.Queue[str] = asyncio.Queue()
        self.transcript: list[dict[str, Any]] = []
        self.call_state = "idle"
        self.end_reason: str | None = None
        self._ending_by: str | None = None
        self.audio_state = "none"
        self.call_started_at: float | None = None
        self._state_changed = asyncio.Event()
        self._speak_lock = asyncio.Lock()
        self._cancel_speech = threading.Event()
        self.hotwords: list[str] = []

    # ---- bridge callbacks -------------------------------------------------

    def _on_downlink(self, pcm: bytes) -> None:
        for utterance in self.segmenter.feed(pcm):
            self._raw_utterances.put_nowait((time.monotonic(), utterance))

    async def _on_event(self, event: dict[str, Any]) -> None:
        kind = event.get("event")
        if kind == "call_status":
            state = str(event.get("state", ""))
            if state in ("dialing", "connecting", "ringing", "active", "held"):
                self.call_state = state
            elif state in ("disconnected", "disconnecting", "ended"):
                self._end_call(f"call_{state}")
            log.info("call_status state=%s", state)
        elif kind == "audio":
            state = str(event.get("state", ""))
            self.audio_state = state
            if state == "stopped":
                tail = self.segmenter.flush()
                if tail is not None:
                    self._raw_utterances.put_nowait((time.monotonic(), tail))
            log.info("audio state=%s", state)
        elif kind == "action_result":
            log.info("action_result action=%s ok=%s", event.get("action"), event.get("ok"))
            if event.get("action") == "hangup" and event.get("ok"):
                self._end_call("hangup")
        elif kind == "bridge_closed":
            self._end_call("bridge_closed")
        self._state_changed.set()

    def _end_call(self, reason: str) -> None:
        if self.call_state != "ended":
            # Who ended it: our time cap, the agent's hangup, or the line
            # dropping (the far end, or Jason on the phone). The phone does
            # not tell those last two apart.
            self.end_reason = self._ending_by or (
                "bridge_closed" if reason == "bridge_closed" else "line_dropped"
            )
            log.info("call ended reason=%s end_reason=%s", reason, self.end_reason)
        self.call_state = "ended"
        self._cancel_speech.set()

    def _new_call(self) -> None:
        self.transcript.clear()
        self.segmenter.reset()
        while not self._heard.empty():
            self._heard.get_nowait()
        while not self._raw_utterances.empty():
            self._raw_utterances.get_nowait()
        self.call_state = "dialing"
        self.end_reason = None
        self._ending_by = None
        self.audio_state = "none"
        self.call_started_at = time.monotonic()
        self._cancel_speech.clear()
        if self._cap_task:
            self._cap_task.cancel()
        self._cap_task = asyncio.get_running_loop().create_task(self._enforce_cap(self.call_started_at))

    async def _enforce_cap(self, started_at: float) -> None:
        """Hard cap on call length, whatever the LLM driving it does."""
        await asyncio.sleep(self.max_call_seconds)
        if self.call_started_at == started_at and self.call_state != "ended":
            log.warning("call cap reached seconds=%d, hanging up", self.max_call_seconds)
            try:
                await self.hangup(by="time_cap")
            except Exception:  # noqa: BLE001
                log.exception("cap hangup failed")

    def _elapsed(self) -> float:
        if self.call_started_at is None:
            return 0.0
        return round(time.monotonic() - self.call_started_at, 1)

    async def transcribe_loop(self) -> None:
        while True:
            _, utterance = await self._raw_utterances.get()
            started = time.monotonic()
            try:
                text = await self.speech.transcribe(utterance, self.hotwords or None)
            except Exception:  # noqa: BLE001 - keep the loop alive
                log.exception("transcribe failed")
                continue
            log.info(
                "heard ms=%d chars=%d asr_ms=%d",
                len(utterance) / 16,
                len(text),
                (time.monotonic() - started) * 1000,
            )
            if not text:
                continue
            self.transcript.append({"t": self._elapsed(), "who": "them", "text": text})
            self._heard.put_nowait(text)

    # ---- tool implementations ---------------------------------------------

    def snapshot(self) -> dict[str, Any]:
        return {
            "call_state": self.call_state,
            "end_reason": self.end_reason,
            "audio_state": self.audio_state,
            "elapsed_s": self._elapsed(),
            "far_end_speaking": self.segmenter.in_speech,
            "pending_heard": self._heard.qsize(),
        }

    async def status(self) -> dict[str, Any]:
        result: dict[str, Any] = {"bridge_connected": self.bridge.connected.is_set(), **self.snapshot()}
        if self.bridge.connected.is_set():
            reply = await self.bridge.request("status")
            for key in ("connected", "callActive", "peerBackend", "agentAudio", "queuedUplinkMs"):
                result[f"mac_{key}"] = reply.get(key)
        return result

    async def dial(self, number: str) -> dict[str, Any]:
        self._new_call()
        reply = await self.bridge.request("dial", number=number)
        if not reply.get("ok"):
            self.call_state = "idle"
            return {"ok": False, "error": reply.get("error", "dial_failed")}
        return {"ok": True, **self.snapshot()}

    async def answer(self) -> dict[str, Any]:
        self._new_call()
        reply = await self.bridge.request("answer")
        return {"ok": bool(reply.get("ok")), "error": reply.get("error"), **self.snapshot()}

    async def listen(self, timeout_s: float) -> dict[str, Any]:
        deadline = time.monotonic() + max(1.0, min(timeout_s, 60.0))
        heard: list[str] = []
        while not heard:
            if self.call_state == "ended" and self._heard.empty() and self._raw_utterances.empty():
                break
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            try:
                heard.append(await asyncio.wait_for(self._heard.get(), timeout=min(remaining, 0.5)))
            except asyncio.TimeoutError:
                continue
        # Keep collecting while the far end is still talking (an IVR prompt
        # often spans several utterances); return once they have gone quiet.
        quiet_since = None
        while heard and time.monotonic() < deadline:
            try:
                heard.append(await asyncio.wait_for(self._heard.get(), timeout=0.1))
                quiet_since = None
                continue
            except asyncio.TimeoutError:
                pass
            busy = self.segmenter.in_speech or not self._raw_utterances.empty()
            if busy:
                quiet_since = None
            elif quiet_since is None:
                quiet_since = time.monotonic()
            elif time.monotonic() - quiet_since >= 0.3:
                break
        return {"heard": heard, "timed_out": not heard, **self.snapshot()}

    async def say(self, text: str, wait: bool) -> dict[str, Any]:
        text = text.strip()
        if not text:
            return {"ok": False, "error": "empty_text"}
        if self.call_state == "ended":
            return {"ok": False, "error": "call_ended"}
        if self.audio_state not in ("pcm_uplink_ready", "pcm_downlink_started"):
            return {"ok": False, "error": f"audio_not_ready:{self.audio_state}"}
        loop = asyncio.get_running_loop()
        async with self._speak_lock:
            self._cancel_speech.clear()
            started = time.monotonic()

            lead_in = [UPLINK_LEAD_IN]

            def push(pcm: bytes) -> None:
                # The phone rebuilds its uplink track when speech resumes and
                # its first ~300 ms are lost (2026-12-15 recordings: 「我要查
                # 帳單」 arrived as 「要查賬單」, 「查帳單」 as 「上單」). Lead
                # each utterance with silence for the track to eat.
                if lead_in:
                    pcm = lead_in.pop() + pcm
                asyncio.run_coroutine_threadsafe(self.bridge.send_uplink(pcm), loop)

            spoken = await self.speech.speak(text, push, self._cancel_speech)
            seconds = spoken.seconds
            self.transcript.append({"t": self._elapsed(), "who": "me", "text": text})
            log.info(
                "said chars=%d audio_s=%.1f synth_s=%.1f takes=%d worst_cer=%.2f",
                len(text), seconds, time.monotonic() - started, spoken.attempts, spoken.worst_cer,
            )
            if wait:
                deadline = time.monotonic() + seconds + 5
                while time.monotonic() < deadline and self.call_state != "ended":
                    reply = await self.bridge.request("status")
                    if int(reply.get("queuedUplinkMs") or 0) == 0:
                        break
                    await asyncio.sleep(0.1)
        return {"ok": True, "audio_s": round(seconds, 1), **self.snapshot()}

    async def dtmf(self, digits: str) -> dict[str, Any]:
        reply = await self.bridge.request("dtmf", digits=digits)
        if reply.get("ok"):
            self.transcript.append({"t": self._elapsed(), "who": "me", "text": f"[按鍵 {digits}]"})
        return {"ok": bool(reply.get("ok")), **self.snapshot()}

    async def hangup(self, by: str = "agent_hangup") -> dict[str, Any]:
        if self.call_state != "ended":
            self._ending_by = by
        self._cancel_speech.set()
        await self.bridge.request("clear_uplink")
        reply = await self.bridge.request("hangup")
        return {"ok": bool(reply.get("ok")), **self.snapshot()}


INSTRUCTIONS = """\
Hold a phone call through Jason's phone. You hear the other side as text and
speak in Jason's voice.

Loop: call_listen -> decide -> call_say (or call_dtmf for menus) -> call_listen.
- Keep each call_say short: one or two spoken sentences in Taiwan Mandarin.
- Write numbers the way you want them read aloud (e.g. 「一百號」, phone numbers digit by digit).
- call_listen returns what the other side said since the last call. If
  timed_out is true and far_end_speaking is false, they are waiting for you.
- For an IVR menu, prefer call_dtmf over speaking.
- Speech recognition can mishear a word or two (e.g. a Taiwan name heard as a
  similar mainland one). Read for meaning; do not treat odd words as a sign
  that the call or number is wrong.
- Answer quickly: an IVR waits only about 7 seconds after its question.
- When call_state is "ended", end_reason says why: time_cap (the safety
  cap), agent_hangup (you), line_dropped (the other side or Jason's phone;
  the phone cannot tell which). Report that, do not guess.
- Only numbers on Jason's allowlist can be dialled.
- When the task is done or the call goes nowhere, call_hangup.
"""


def build_server(agent: CallAgent):
    from mcp.server.mcpserver import MCPServer

    server = MCPServer(name="edgelink-call", instructions=INSTRUCTIONS)

    @server.tool(description="Bridge, phone and call state.")
    async def call_status() -> dict[str, Any]:
        return await agent.status()

    @server.tool(description="Dial a number on Jason's phone (allowlisted numbers only). Starts a new call transcript.")
    async def call_dial(number: str) -> dict[str, Any]:
        return await agent.dial(number)

    @server.tool(description="Answer the ringing incoming call.")
    async def call_answer() -> dict[str, Any]:
        return await agent.answer()

    @server.tool(
        description=(
            "Wait for the other side to finish speaking and return what they said (Traditional Chinese "
            "text). Returns early when they finish a sentence; timeout_s caps the wait."
        )
    )
    async def call_listen(timeout_s: float = 12.0) -> dict[str, Any]:
        return await agent.listen(timeout_s)

    @server.tool(
        description=(
            "Speak text to the other side in Jason's voice. With wait=true (default) returns after "
            "the audio has been played into the call."
        )
    )
    async def call_say(text: str, wait: bool = True) -> dict[str, Any]:
        return await agent.say(text, wait)

    @server.tool(description="Press phone keys (0-9, *, #; ',' pauses) for IVR menus.")
    async def call_dtmf(digits: str) -> dict[str, Any]:
        return await agent.dtmf(digits)

    @server.tool(description="Hang up the call.")
    async def call_hangup() -> dict[str, Any]:
        return await agent.hangup()

    @server.tool(description="Full transcript of the current call (memory only, never saved).")
    async def call_transcript() -> dict[str, Any]:
        return {"transcript": list(agent.transcript), **agent.snapshot()}

    return server


def load_or_create_token() -> str:
    base = agent_dir()
    os.makedirs(base, mode=0o700, exist_ok=True)
    path = os.path.join(base, "mcp-token")
    if os.path.exists(path):
        with open(path, encoding="utf-8") as handle:
            return handle.read().strip()
    token = secrets.token_urlsafe(32)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write(token)
    return token


class BearerAuth:
    """Rejects HTTP requests without the local bearer token."""

    def __init__(self, app, token: str) -> None:
        self.app = app
        self.expected = f"Bearer {token}".encode()

    async def __call__(self, scope, receive, send):
        if scope["type"] == "http":
            headers = dict(scope.get("headers") or [])
            if not secrets.compare_digest(headers.get(b"authorization", b""), self.expected):
                await send({"type": "http.response.start", "status": 401, "headers": [(b"content-type", b"text/plain")]})
                await send({"type": "http.response.body", "body": b"unauthorized"})
                return
        await self.app(scope, receive, send)


async def serve(port: int, max_call_seconds: float) -> None:
    import uvicorn

    speech = Speech(VoiceReference.load_default())
    log.info("loading models")
    started = time.monotonic()
    await asyncio.get_running_loop().run_in_executor(None, speech.load)
    log.info("models ready in %.1fs", time.monotonic() - started)
    agent = CallAgent(speech, max_call_seconds)
    server = build_server(agent)
    app = server.streamable_http_app(host="127.0.0.1")
    token = load_or_create_token()

    config = uvicorn.Config(BearerAuth(app, token), host="127.0.0.1", port=port, log_level="warning")
    await asyncio.gather(
        agent.bridge.run_forever(),
        agent.transcribe_loop(),
        uvicorn.Server(config).serve(),
    )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    parser.add_argument("--max-call-seconds", type=float, default=55.0,
                        help="hang up automatically after this long (test rule: under 60 s)")
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    asyncio.run(serve(args.port, args.max_call_seconds))


if __name__ == "__main__":
    main()
