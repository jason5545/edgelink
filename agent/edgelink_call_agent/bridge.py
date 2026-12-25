"""Client for EdgeLinkMac's local agent bridge (docs/protocol.md「代理通話橋接」).

Frames: u8 type || u32be length || payload.
  1 control  JSON, both directions
  2 downlink PCM s16le 16 kHz mono (app -> agent)
  4 uplink   36-byte ASCII turn UUID + PCM s16le 16 kHz mono (agent -> app)
"""

from __future__ import annotations

import asyncio
import itertools
import json
import os
import struct
from typing import Any, Awaitable, Callable

CONTROL = 1
DOWNLINK_PCM = 2
UPLINK_PCM = 4
HEADER = struct.Struct(">BI")
MAX_PAYLOAD = 4 * 1024 * 1024


def default_socket_path() -> str:
    return os.path.expanduser("~/Library/Application Support/EdgeLink/agent-bridge.sock")


def encode_frame(frame_type: int, payload: bytes) -> bytes:
    if frame_type not in (CONTROL, DOWNLINK_PCM, UPLINK_PCM):
        raise ValueError("unknown frame type")
    if len(payload) > MAX_PAYLOAD:
        raise ValueError("payload too large")
    return HEADER.pack(frame_type, len(payload)) + payload


def drain_frames(buffer: bytearray) -> list[tuple[int, bytes]]:
    """Pops complete frames off `buffer`. Raises ValueError on a bad frame."""
    frames: list[tuple[int, bytes]] = []
    while len(buffer) >= HEADER.size:
        frame_type, length = HEADER.unpack_from(buffer, 0)
        if frame_type not in (CONTROL, DOWNLINK_PCM, UPLINK_PCM) or length > MAX_PAYLOAD:
            raise ValueError("bad frame")
        total = HEADER.size + length
        if len(buffer) < total:
            break
        frames.append((frame_type, bytes(buffer[HEADER.size:total])))
        del buffer[:total]
    return frames


class BridgeClient:
    """Keeps one connection to the bridge, reconnecting when the app restarts."""

    def __init__(
        self,
        on_event: Callable[[dict[str, Any]], Awaitable[None]],
        on_downlink: Callable[[bytes], None],
        socket_path: str | None = None,
    ) -> None:
        self._path = socket_path or default_socket_path()
        self._on_event = on_event
        self._on_downlink = on_downlink
        self._writer: asyncio.StreamWriter | None = None
        self._ids = itertools.count(1)
        self._pending: dict[int, asyncio.Future[dict[str, Any]]] = {}
        self.connected = asyncio.Event()
        self._registered = False

    async def run_forever(self) -> None:
        while True:
            try:
                reader, writer = await asyncio.open_unix_connection(self._path)
            except OSError:
                await asyncio.sleep(2)
                continue
            self._writer = writer
            self.connected.set()
            try:
                await self._read_loop(reader)
            except (OSError, ValueError, asyncio.IncompleteReadError):
                pass
            finally:
                self.connected.clear()
                self._registered = False
                self._writer = None
                for future in self._pending.values():
                    if not future.done():
                        future.set_exception(ConnectionError("bridge closed"))
                self._pending.clear()
                writer.close()
                await self._on_event({"event": "bridge_closed"})
            await asyncio.sleep(1)

    async def _read_loop(self, reader: asyncio.StreamReader) -> None:
        buffer = bytearray()
        while True:
            chunk = await reader.read(65536)
            if not chunk:
                return
            buffer.extend(chunk)
            for frame_type, payload in drain_frames(buffer):
                if frame_type == DOWNLINK_PCM:
                    self._on_downlink(payload)
                elif frame_type == CONTROL:
                    event = json.loads(payload)
                    if not isinstance(event, dict):
                        continue
                    if event.get("event") == "hello" and event.get("handoffVersion") == 1:
                        # Never wait for a reply on the reader task itself.
                        writer = self._writer
                        if writer is not None:
                            writer.write(encode_frame(CONTROL, b'{"op":"register","id":0,"handoffVersion":1}'))
                            await writer.drain()
                    if event.get("event") == "reply" and isinstance(event.get("id"), int):
                        if event.get("op") == "register" and event["id"] == 0:
                            self._registered = bool(event.get("ok"))
                            continue
                        future = self._pending.pop(event["id"], None)
                        if future and not future.done():
                            future.set_result(event)
                            continue
                    await self._on_event(event)

    async def request(self, op: str, timeout: float = 5.0, **fields: Any) -> dict[str, Any]:
        if self._writer is None:
            raise ConnectionError("EdgeLinkMac agent bridge not connected")
        if op in ("dial", "answer") and not self._registered:
            # Older Mac builds decide to use the agent on socket connect.
            # Never start a physical call against one of those builds.
            return {"ok": False, "error": "handoff_not_ready"}
        request_id = next(self._ids)
        future: asyncio.Future[dict[str, Any]] = asyncio.get_running_loop().create_future()
        self._pending[request_id] = future
        body = json.dumps({"op": op, "id": request_id, **fields}).encode()
        self._writer.write(encode_frame(CONTROL, body))
        await self._writer.drain()
        try:
            return await asyncio.wait_for(future, timeout)
        finally:
            self._pending.pop(request_id, None)

    async def send_uplink(self, pcm: bytes, turn: str) -> None:
        if self._writer is None:
            raise ConnectionError("EdgeLinkMac agent bridge not connected")
        self._writer.write(encode_frame(UPLINK_PCM, turn.encode("ascii") + pcm))
        await self._writer.drain()
