"""EdgeLink call agent: MCP server that lets an LLM agent hold a phone call.

EdgeLinkMac relays the SIM call audio from the phone; this process hears the
far end (local ASR or opt-in audio) and speaks in Jason's cloned voice (Breeze TTS 2).
The MCP tools are turn based: listen -> decide -> say / press keys.

Privacy: no audio or transcript is written to disk. Logs carry sizes and
timings only. The transcript lives in memory for the current call.
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import io
import json
import wave
import logging
import os
import secrets
import threading
import time
from typing import Any

import numpy as np
from mcp import types as mcp_types

from .bridge import BridgeClient
from .speech import Speech, SpeechVerificationError, TARGET_SPEECH_DBFS, agent_dir
from .vad import Segmenter

log = logging.getLogger("edgelink.call_agent")

DEFAULT_PORT = 47823
MAX_LISTEN_BYTES = 20 * 16_000 * 2  # 只保留最近 20 秒的未讀語音，不寫入磁碟。
UPLINK_LEAD_IN = bytes(16_000 * 2 * 500 // 1000)  # 500 ms of silence


def audio_response(meta: dict[str, Any], pcm: bytes) -> mcp_types.CallToolResult:
    """只在 MCP 的音訊欄位放入語音，狀態和逐字稿不含編碼資料。"""
    data = {**meta, "audio_s": round(len(pcm) / 32_000, 3)}
    blocks = [mcp_types.TextContent(type="text", text=json.dumps(data, ensure_ascii=False))]
    if pcm:
        buffer = io.BytesIO()
        with wave.open(buffer, "wb") as wav:
            wav.setnchannels(1)
            wav.setsampwidth(2)
            wav.setframerate(16_000)
            wav.writeframes(pcm)
        blocks.append(mcp_types.AudioContent(
            type="audio", mimeType="audio/wav", data=base64.b64encode(buffer.getvalue()).decode("ascii")
        ))
    return mcp_types.CallToolResult(content=blocks, structuredContent=data)


class CallAgent:
    def __init__(self, speech: Speech, max_call_seconds: float = 55.0, *,
                 model_idle_seconds: float = 60.0) -> None:
        self.speech = speech
        # 只有 MLX 語音後端持有需主動卸載的模型。
        self._models = speech if isinstance(speech, Speech) else None
        self._model_idle_seconds = model_idle_seconds
        self._model_timer: asyncio.TimerHandle | None = None
        self._starting = False
        self._pending_waits = 0
        self.max_call_seconds = max_call_seconds
        self._cap_task: asyncio.Task | None = None
        self.bridge = BridgeClient(self._on_event, self._on_downlink)
        self.segmenter = Segmenter()
        self._raw_utterances: asyncio.Queue[tuple[str, np.ndarray]] = asyncio.Queue()
        self._heard: asyncio.Queue[str | None] = asyncio.Queue()
        self._direct_audio = False
        self._incoming = bytearray()
        self._truncated = False
        self.transcript: list[dict[str, Any]] = []
        self.call_state = "idle"
        self.end_reason: str | None = None
        self._ending_by: str | None = None
        self.audio_state = "none"
        self.call_started_at: float | None = None
        self.turn: str | None = None
        self.call_mode = "person"
        self._session: str | None = None
        self._turn_revision = 0
        self._heard_revision = 0
        self._listened_revision = 0
        self._transcribing: str | None = None
        self._input_changed = asyncio.Event()
        self._flush_task: asyncio.Task | None = None
        self._audio_sent = False
        self._drained_at: float | None = None
        self._uplink_warm = False
        self._ended_at: float | None = None
        self._agent_ready = asyncio.Event()
        self._waiters = 0
        self._speak_lock = asyncio.Lock()
        self._cancel_speech = threading.Event()
        self.hotwords: list[str] = []

    def _update_model_timer(self) -> None:
        if self._models is None:
            return
        if self.turn or self._starting or self._pending_waits:
            if self._model_timer is not None:
                self._model_timer.cancel()
                self._model_timer = None
        elif self._model_timer is None and self._models.model_state != "cold":
            # 重複的結束或斷線事件不能延長保留時間。
            self._model_timer = asyncio.get_running_loop().call_later(
                self._model_idle_seconds, self._models.release
            )

    # ---- bridge callbacks -------------------------------------------------

    def _on_downlink(self, pcm: bytes) -> None:
        if not self.turn or not self._agent_ready.is_set():
            return
        before = self.segmenter.revision
        was_ready = self.segmenter.reply_ready
        utterances = self.segmenter.feed(pcm)
        if self.segmenter.revision != before:
            self._heard_revision += 1
            self._cancel_speech.set()
            self._cancel_speech = threading.Event()
            if self._audio_sent:
                self._audio_sent = False
                # Mac 已送完後，還可能有少量語音在網路和手機緩衝區內。
                if self._drained_at is None or time.monotonic() - self._drained_at < 1.0:
                    self._uplink_warm = False
                    self._flush_task = asyncio.create_task(self._interrupt_playback(self.turn))
        for utterance in utterances:
            if self._direct_audio:
                self._incoming.extend(utterance.astype("<i2", copy=False).tobytes())
                if len(self._incoming) > MAX_LISTEN_BYTES:
                    del self._incoming[:-MAX_LISTEN_BYTES]
                    self._truncated = True
            else:
                self._raw_utterances.put_nowait((self.turn, utterance))
        if utterances or before != self.segmenter.revision or was_ready != self.segmenter.reply_ready:
            self._input_changed.set()

    async def _interrupt_playback(self, turn: str) -> bool:
        try:
            reply = await self.bridge.request("clear_uplink", turn=turn)
            return bool(reply.get("ok"))
        except (ConnectionError, TimeoutError):
            log.warning("uplink clear failed")
            return False

    @property
    def _input_busy(self) -> bool:
        return (self.segmenter.in_speech or not self._raw_utterances.empty()
                or (self.turn is not None and self._transcribing == self.turn))

    def _may_reply(self, turn: str, revision: int) -> bool:
        return (self.turn == turn and self._agent_ready.is_set()
                and self._heard_revision == revision == self._listened_revision
                and not self._input_busy and self._heard.empty() and not self._incoming)

    async def _ready_for_output(self, turn: str, revision: int) -> bool:
        if self._flush_task is not None and not await asyncio.shield(self._flush_task):
            # 未確認上次的清除指令，先交還本人，避免連續送出過期內容。
            if self.turn == turn:
                await self.return_to_person()
            return False
        while self._may_reply(turn, revision):
            if self.segmenter.reply_ready:
                return True
            # 僅計算收到的音框中的靜音。斷線或封包中斷不能視為對方已說完。
            self._input_changed.clear()
            try:
                await asyncio.wait_for(self._input_changed.wait(), timeout=1.2)
            except asyncio.TimeoutError:
                return False
        return False

    async def _on_event(self, event: dict[str, Any]) -> None:
        kind = event.get("event")
        if kind == "call_status":
            state = str(event.get("state", ""))
            if state in ("dialing", "connecting", "ringing", "active", "held"):
                self.call_state = state
            elif state in ("disconnected", "disconnecting", "ended"):
                self._end_call(f"call_{state}")
            log.info("call_status state=%s", state)
        elif kind == "handoff":
            if event.get("owner") == "agent" and event.get("turn"):
                session = event["session"]
                if self.turn != event["turn"]:
                    self._drop_turn()
                    if self._session != session:
                        self.transcript.clear()
                        self.call_started_at = time.monotonic()
                        self._ended_at = None
                    self.turn = event["turn"]
                    self._update_model_timer()
                # Legacy bridge events omit mode. A turn reserved by dial/answer
                # is direct. A fresh grant on an existing call is a handoff.
                self.call_mode = event.get("mode", "direct" if self.call_mode == "direct" else "handoff")
                self._session = session
                self.end_reason = None
                self.call_state = "active"
                self.audio_state = "pcm_uplink_ready"
                self._agent_ready.set()
            else:
                self._drop_turn()
        elif kind == "uplink_drained" and self.turn and event.get("turn") == self.turn:
            self._drained_at = time.monotonic()
        elif kind == "uplink_warm" and self.turn and event.get("turn") == self.turn:
            if self._flush_task is None or self._flush_task.done():
                self._uplink_warm = True
        elif kind == "audio" and event.get("state") == "stopped":
            # The Mac stops the audio before the Android hangup acknowledgement.
            if self._ending_by:
                self._end_call("local_hangup")
            else:
                self._drop_turn()
        elif kind == "action_result":
            log.info("action_result action=%s ok=%s", event.get("action"), event.get("ok"))
            if event.get("action") == "hangup" and event.get("ok"):
                self._end_call("hangup")
            elif event.get("action") in ("dial", "answer") and not event.get("ok"):
                self._end_call("start_failed")
        elif kind == "bridge_closed":
            self._end_call("bridge_closed")
            self._session = None

    def _end_call(self, reason: str) -> None:
        if self.call_state != "ended":
            self._ended_at = time.monotonic()
            # Who ended it: our time cap, the agent's hangup, or the line
            # dropping (the far end, or Jason on the phone). The phone does
            # not tell those last two apart.
            self.end_reason = self._ending_by or (
                "bridge_closed" if reason == "bridge_closed" else "line_dropped"
            )
            log.info("call ended reason=%s end_reason=%s", reason, self.end_reason)
        self.call_state = "ended"
        self._drop_turn()

    def _drop_turn(self) -> None:
        # No partial audio, old listeners, speech callbacks or time caps carry
        # across a handoff. The transcript retains completed agent turns only.
        self.turn = None
        self._update_model_timer()
        self.call_mode = "person"
        self._turn_revision += 1
        self._heard_revision += 1
        self._listened_revision = self._heard_revision
        self._audio_sent = self._uplink_warm = False
        self._flush_task = None
        self._input_changed.set()
        self._agent_ready.clear()
        self.audio_state = "none"
        self._cancel_speech.set()
        self._cancel_speech = threading.Event()
        self._ending_by = None
        if self._cap_task and self._cap_task is not asyncio.current_task():
            self._cap_task.cancel()
        self._cap_task = None
        self.segmenter.reset()
        self._heard = asyncio.Queue()
        self._direct_audio = False
        self._incoming.clear()
        self._truncated = False
        while not self._raw_utterances.empty():
            self._raw_utterances.get_nowait()

    def _new_call(self, turn: str) -> None:
        self._drop_turn()
        self._session = None
        self.transcript.clear()
        self.turn = turn
        self._update_model_timer()
        self.call_mode = "direct"
        self.call_state = "dialing"
        self.end_reason = None
        self.call_started_at = time.monotonic()
        self._ended_at = None
        self._cap_task = asyncio.create_task(self._enforce_cap(self.call_started_at))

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
        return round((self._ended_at or time.monotonic()) - self.call_started_at, 1)

    async def transcribe_loop(self) -> None:
        while True:
            turn, utterance = await self._raw_utterances.get()
            self._transcribing = turn
            started = time.monotonic()
            try:
                text = await self.speech.transcribe(utterance, self.hotwords or None)
            except Exception:  # noqa: BLE001 - keep the loop alive
                log.exception("transcribe failed")
                text = ""
            finally:
                self._transcribing = None
                self._input_changed.set()
            log.info(
                "heard ms=%d chars=%d asr_ms=%d",
                len(utterance) / 16,
                len(text),
                (time.monotonic() - started) * 1000,
            )
            if turn != self.turn:
                continue
            if not text:
                # 把未辨識的後半句告知代理，不讓它只看前半句就當成完整指示。
                self._heard.put_nowait(None)
                continue
            self.transcript.append({"t": self._elapsed(), "who": "them", "text": text})
            self._heard.put_nowait(text)

    # ---- tool implementations ---------------------------------------------

    def snapshot(self) -> dict[str, Any]:
        return {
            "speech_models": self._models.model_state if self._models else "ready",
            "call_state": self.call_state,
            "call_mode": self.call_mode,
            "speaker": "agent" if self._agent_ready.is_set() else ("pending" if self.turn else "person"),
            "end_reason": self.end_reason,
            "audio_state": self.audio_state,
            "elapsed_s": self._elapsed(),
            "far_end_speaking": self.segmenter.in_speech,
            "listen_mode": "audio" if self._direct_audio else "text",
            "pending_heard": self._heard.qsize() + int(bool(self._incoming)),
            "heard_revision": self._heard_revision,
            "input_busy": self._input_busy,
            "uplink_warm": self._uplink_warm,
        }

    async def status(self) -> dict[str, Any]:
        result: dict[str, Any] = {"bridge_connected": self.bridge.connected.is_set(),
                                  "speech_target_dbfs": TARGET_SPEECH_DBFS, **self.snapshot()}
        if self.bridge.connected.is_set():
            reply = await self.bridge.request("status")
            for key in ("connected", "callActive", "peerBackend", "agentAudio", "queuedUplinkMs",
                        "handoffVersion", "agentRegistered", "agentWaiting", "callMode"):
                result[f"mac_{key}"] = reply.get(key)
        return result

    async def _start(self, op: str, direct_audio: bool = False, **args: str) -> dict[str, Any]:
        if self.turn or self._starting:
            return {"ok": False, "error": "call_in_progress"}
        self._starting = True
        self._update_model_timer()
        try:
            revision = self._turn_revision
            if self._models:
                if not await self._models.prepare():
                    return {"ok": False, "error": "speech_unavailable"}
                if revision != self._turn_revision:
                    return {"ok": False, "error": "call_changed"}
            reply = await self.bridge.request(op, **args)
            if not reply.get("ok") or not reply.get("turn"):
                return {"ok": False, "error": reply.get("error") or "handoff_not_supported"}
            # The socket reader can deliver an immediate failure or handoff in
            # the same read as the reply. Never resurrect a revoked turn.
            if self._turn_revision != revision:
                if self.turn == reply["turn"] and not self._input_busy and self._heard.empty():
                    self._direct_audio = direct_audio
                return {"ok": self.turn == reply["turn"], **self.snapshot()}
            self._new_call(reply["turn"])
            self._direct_audio = direct_audio
            if op == "answer":
                self.call_state = "connecting"
            return {"ok": True, **self.snapshot()}
        finally:
            self._starting = False
            self._update_model_timer()

    async def dial(self, number: str, direct_audio: bool = False) -> dict[str, Any]:
        return await self._start("dial", direct_audio, number=number)

    async def answer(self, direct_audio: bool = False) -> dict[str, Any]:
        return await self._start("answer", direct_audio)

    async def wait_for_handoff(self, timeout_s: float, direct_audio: bool = False) -> dict[str, Any]:
        self._pending_waits += 1
        self._update_model_timer()
        try:
            async with asyncio.timeout(max(0.1, min(timeout_s, 60.0))):
                if self._models and not await self._models.prepare():
                    return {"ready": False, "error": "speech_unavailable", **self.snapshot()}
                return await self._wait_prepared(direct_audio)
        except TimeoutError:
            return {"ready": self._agent_ready.is_set(), **self.snapshot()}
        finally:
            self._pending_waits -= 1
            self._update_model_timer()

    async def _wait_prepared(self, direct_audio: bool) -> dict[str, Any]:
        revision = self._turn_revision
        waiting_for_person = self.turn is None
        self._waiters += 1
        try:
            if self._waiters == 1 and self.bridge.connected.is_set():
                await self.bridge.request("waiting", ready=True)
            await self._agent_ready.wait()
            # 僅本次由本人交接的新輪次可切換，不能把舊資料或既有通話轉給模型。
            if (direct_audio and waiting_for_person and self.call_mode == "handoff"
                    and self._turn_revision == revision + 1 and not self._input_busy and self._heard.empty()):
                self._direct_audio = True
        except (asyncio.TimeoutError, ConnectionError):
            pass
        finally:
            self._waiters -= 1
            if not self._waiters and self.bridge.connected.is_set():
                try:
                    await self.bridge.request("waiting", ready=False)
                except (asyncio.TimeoutError, ConnectionError):
                    pass
        return {"ready": self._agent_ready.is_set(), **self.snapshot()}

    async def return_to_person(self) -> dict[str, Any]:
        if not self.turn:
            return {"ok": False, "error": "not_agent_turn", **self.snapshot()}
        turn = self.turn
        reply = await self.bridge.request("yield", turn=turn)
        if reply.get("ok") and self.turn == turn:
            self._drop_turn()
        return {"ok": bool(reply.get("ok")), **self.snapshot()}

    async def listen(self, timeout_s: float, *, audio: bool = False) -> dict[str, Any]:
        turn = self.turn
        if not turn:
            return {"heard": [], "error": "not_agent_turn", "timed_out": False, **self.snapshot()}
        if audio != self._direct_audio:
            return {"heard": [], "error": "listen_mode_mismatch", "timed_out": False, **self.snapshot()}
        deadline = time.monotonic() + max(1.0, min(timeout_s, 60.0))
        while self.turn == turn:
            # 不在辨識結束後重算靜音。若第二段已送進模型，等它回來再一起交付。
            if audio and self._incoming and not self._input_busy:
                self._listened_revision = self._heard_revision
                pcm = bytes(self._incoming)
                self._incoming.clear()
                truncated, self._truncated = self._truncated, False
                return {"_pcm": pcm, "clarification_needed": truncated,
                        "timed_out": False, **self.snapshot()}
            if not audio and not self._heard.empty() and not self._input_busy:
                heard = []
                while not self._heard.empty():
                    heard.append(self._heard.get_nowait())
                self._listened_revision = self._heard_revision
                return {"heard": [text for text in heard if text is not None],
                        "clarification_needed": None in heard, "timed_out": False, **self.snapshot()}
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            self._input_changed.clear()
            try:
                await asyncio.wait_for(self._input_changed.wait(), timeout=remaining)
            except asyncio.TimeoutError:
                break
        if self.turn != turn:
            return {"heard": [], "error": "turn_ended", "timed_out": False, **self.snapshot()}
        return {"heard": [], "timed_out": True, **self.snapshot()}

    def _stale(self, turn: str) -> dict[str, Any]:
        error = "turn_ended" if turn != self.turn else "listen_again"
        return {"ok": False, "error": error, **self.snapshot()}

    async def say(self, text: str, wait: bool, heard_revision: int | None = None) -> dict[str, Any]:
        text = text.strip()
        if not text:
            return {"ok": False, "error": "empty_text"}
        if self.call_state == "ended":
            return {"ok": False, "error": "call_ended"}
        turn = self.turn
        if not turn or not self._agent_ready.is_set():
            return {"ok": False, "error": "not_agent_turn", **self.snapshot()}
        revision = self._listened_revision if heard_revision is None else heard_revision
        async with self._speak_lock:
            if not self._may_reply(turn, revision):
                return self._stale(turn)
            cancel = self._cancel_speech
            started = time.monotonic()
            # 讓最後的靜音確認和合成並行。整句回驗前不能向手機送出任何片段。
            chunks: list[bytes] = []
            try:
                spoken = await self.speech.speak(text, chunks.append, cancel)
            except SpeechVerificationError:
                if cancel.is_set():
                    return self._stale(turn)
                return {"ok": False, "error": "speech_unverified", **self.snapshot()}
            if cancel.is_set() or not await self._ready_for_output(turn, revision):
                return self._stale(turn)
            if not chunks:
                return {"ok": False, "error": "speech_unverified", **self.snapshot()}
            if not self._uplink_warm:
                chunks[0] = UPLINK_LEAD_IN + chunks[0]
            for chunk in chunks:
                if cancel.is_set() or not self._may_reply(turn, revision):
                    return self._stale(turn)
                self._audio_sent = True
                self._drained_at = None
                await self.bridge.send_uplink(chunk, turn)
            seconds = spoken.seconds
            levels = getattr(spoken, "levels", [])
            log.info(
                "said chars=%d audio_s=%.1f synth_s=%.3f takes=%d warm=%s levels=%s",
                len(text), seconds, time.monotonic() - started, spoken.attempts, self._uplink_warm, levels,
            )
            if wait:
                deadline = time.monotonic() + seconds + 5
                while time.monotonic() < deadline and self.turn == turn and not cancel.is_set():
                    reply = await self.bridge.request("status")
                    if int(reply.get("queuedUplinkMs") or 0) == 0:
                        break
                    await asyncio.sleep(0.04)
            if cancel.is_set() or self.turn != turn:
                return self._stale(turn)
            self.transcript.append({"t": self._elapsed(), "who": "me", "text": text})
            return {"ok": True, "audio_s": round(seconds, 1), "levels": levels, **self.snapshot()}

    async def dtmf(self, digits: str, heard_revision: int | None = None) -> dict[str, Any]:
        turn = self.turn
        if not turn or not self._agent_ready.is_set():
            return {"ok": False, "error": "not_agent_turn", **self.snapshot()}
        revision = self._listened_revision if heard_revision is None else heard_revision
        if not await self._ready_for_output(turn, revision):
            return self._stale(turn)
        reply = await self.bridge.request("dtmf", digits=digits, turn=turn)
        if turn != self.turn:
            return self._stale(turn)
        if reply.get("ok"):
            self.transcript.append({"t": self._elapsed(), "who": "me", "text": f"[按鍵 {digits}]"})
        return {"ok": bool(reply.get("ok")), **self.snapshot()}

    async def hangup(self, by: str = "agent_hangup") -> dict[str, Any]:
        turn = self.turn
        if not turn:
            return {"ok": False, "error": "not_agent_turn", **self.snapshot()}
        self._ending_by = by
        self._cancel_speech.set()
        reply = await self.bridge.request("hangup", turn=turn)
        return {"ok": bool(reply.get("ok")), **self.snapshot()}


INSTRUCTIONS = """\
Hold a phone call through Jason's phone. Listen to the other party and speak
in Jason's voice.

By default use call_listen for locally transcribed text. Only when authorized to
send the far-end voice to an audio-capable model, set direct_audio=true at dial,
answer or before a handoff. While listen_mode=audio use call_listen_audio.
Listen to the actual WAV audio block. Never print base64 or guess a transcript
if audio is unavailable. Pass heard_revision from that result. Only incoming
speech bypasses local ASR. Outgoing speech is still verified.
- Keep each call_say short: one or two spoken sentences in Taiwan Mandarin.
- Write numbers the way you want them read aloud (e.g. 「一百號」, phone numbers digit by digit).
- call_listen returns what the other side said since the last call. If
  timed_out is true and far_end_speaking is false, they are waiting for you.
- Pass the latest heard_revision from either listen tool to call_say and call_dtmf.
  On listen_again or input_busy, listen for the correction and reconsider.
  Never replay an interrupted reply blindly. If clarification_needed is
  true, a phrase was unclear. Ask them to repeat it before acting.
  If speech_unverified, nothing
  was sent. Rephrase briefly, keeping all facts, or return control to Jason.
- Confirm quantities, names, addresses, times and negations against the
  authorized task. Ask about conflicting details before making commitments.
- For an IVR menu, prefer call_dtmf over speaking.
- Speech recognition can mishear a word or two (e.g. a Taiwan name heard as a
  similar mainland one). Read for meaning; do not treat odd words as a sign
  that the call or number is wrong.
- Answer quickly: an IVR waits only about 7 seconds after its question.
- When call_state is "ended", end_reason says why: time_cap (the safety
  cap), agent_hangup (you), line_dropped (the other side or Jason's phone;
  the phone cannot tell which). Report that, do not guess.
- For an authorized end-to-end call, use call_dial (allowlisted numbers
  only) or call_answer. In call_mode=direct, listen from connection and
  handle the whole conversation. No manual handoff or identity check is
  required for routine tasks such as placing an authorized delivery order.
  When the agreed task is complete, end the call with call_hangup.
- For an existing personal call, use call_wait_for_handoff. Never redial
  or answer to take over a call. In call_mode=handoff, return the call
  to Jason when done unless he authorized hanging up.
- In either mode, if the other party actually requires personal verification
  or Jason asks to take over, use call_return_to_person without hanging up.
  When speaker is person, do not listen, speak, press keys or hang up.
  Wait for an explicit new handoff before resuming.
"""


def build_server(agent: CallAgent):
    from mcp.server.mcpserver import MCPServer

    server = MCPServer(name="edgelink-call", instructions=INSTRUCTIONS)

    @server.tool(description="Bridge, phone and call state.")
    async def call_status() -> dict[str, Any]:
        return await agent.status()

    @server.tool(description="Start an authorized, fully agent-operated call to an allowlisted number. No manual handoff is needed.")
    async def call_dial(number: str, direct_audio: bool = False) -> dict[str, Any]:
        return await agent.dial(number, direct_audio)

    @server.tool(description="Wait silently for Jason to hand over an ongoing call from the Mac. Never dials or answers.")
    async def call_wait_for_handoff(timeout_s: float = 30.0, direct_audio: bool = False) -> dict[str, Any]:
        return await agent.wait_for_handoff(timeout_s, direct_audio)

    @server.tool(description="Stop listening and speaking and return this call to Jason without hanging up.")
    async def call_return_to_person() -> dict[str, Any]:
        return await agent.return_to_person()

    @server.tool(description="Answer an authorized incoming call in direct agent mode. No manual handoff is needed.")
    async def call_answer(direct_audio: bool = False) -> dict[str, Any]:
        return await agent.answer(direct_audio)

    @server.tool(
        description=(
            "Wait for the other side to finish speaking and return what they said (Traditional Chinese "
            "text). Returns early when they finish a sentence; timeout_s caps the wait."
        )
    )
    async def call_listen(timeout_s: float = 12.0) -> dict[str, Any]:
        return await agent.listen(timeout_s)

    @server.tool(
        description="In authorized direct_audio mode only, return the far-end reply as a WAV audio block "
                    "and its heard_revision. Never dials. No audio is returned in personal mode.",
        structured_output=False,
    )
    async def call_listen_audio(timeout_s: float = 12.0) -> mcp_types.CallToolResult:
        result = await agent.listen(timeout_s, audio=True)
        pcm = result.pop("_pcm", b"")
        return audio_response(result, pcm)

    @server.tool(
        description=(
            "Speak a short verified reply. Pass heard_revision from the listen result. If listen_again, "
            "listen for corrections first. wait=true waits for the Mac audio queue to drain."
        )
    )
    async def call_say(text: str, wait: bool = True, heard_revision: int | None = None) -> dict[str, Any]:
        return await agent.say(text, wait, heard_revision)

    @server.tool(description="Press phone keys (0-9, *, #; ',' pauses) for IVR menus.")
    async def call_dtmf(digits: str, heard_revision: int | None = None) -> dict[str, Any]:
        return await agent.dtmf(digits, heard_revision)

    @server.tool(description="Hang up the call.")
    async def call_hangup() -> dict[str, Any]:
        return await agent.hangup()

    @server.tool(description="Text history in memory. Direct-audio caller speech is not transcribed or retained here.")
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

    agent = CallAgent(Speech(), max_call_seconds)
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
