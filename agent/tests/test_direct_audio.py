import asyncio
import base64
import io
import wave

from edgelink_call_agent.server import MAX_LISTEN_BYTES, CallAgent, build_server


class MockPhone:
    def __init__(self):
        self.connected = asyncio.Event()
        self.operations = []

    async def request(self, op, **fields):
        self.operations.append(op)
        return {"ok": True, "turn": "offline"}


def fixture():
    agent = CallAgent(None)
    agent.bridge = MockPhone()
    return agent, build_server(agent)


async def connect(agent, mode="direct"):
    await agent._on_event({"event": "handoff", "owner": "agent", "turn": "offline",
                           "mode": mode, "session": "local-test"})


def speak(agent):
    frames = (b"\x10\x08" * 1600) + bytes(12800)
    agent._on_downlink(frames)
    return frames


def test_audio_block_round_trip_and_revision():
    async def run():
        a, server = fixture()
        result = await server.call_tool("call_dial", {"number": "mock", "direct_audio": True})
        assert result.structured_content["listen_mode"] == "audio"
        await connect(a)
        original = speak(a)
        assert a._raw_utterances.empty() and not a.transcript
        assert (await a.listen(1))["error"] == "listen_mode_mismatch"
        assert (await a.say("尚未聽完", False))["error"] == "listen_again"
        r = await server.call_tool("call_listen_audio", {})
        assert not r.is_error
        assert [part.type for part in r.content] == ["text", "audio"]
        assert r.structured_content["heard_revision"] == a.snapshot()["heard_revision"]
        assert r.structured_content["audio_s"] == 0.5
        assert not r.structured_content["pending_heard"]
        assert "_pcm" not in r.structured_content
        assert "data" not in r.content[0].text
        block = r.content[1]
        assert block.mime_type == "audio/wav"
        with wave.open(io.BytesIO(base64.b64decode(block.data)), "rb") as f:
            assert (f.getnchannels(), f.getsampwidth(), f.getframerate()) == (1, 2, 16000)
            assert f.readframes(f.getnframes()) == original
        assert not a._incoming and not a.transcript
        old = a.snapshot()["heard_revision"]
        speak(a)
        assert not (await a.dtmf("3", old))["ok"]
        await a.return_to_person()
        assert not a._incoming and a.snapshot()["listen_mode"] == "text"
        assert a.bridge.operations == ["dial", "yield"]
    asyncio.run(run())


def test_no_audio_in_person_or_default_text_mode():
    async def run():
        a, server = fixture()
        for authorized in (False, True):
            if authorized:
                await a.answer()
                await connect(a)
            speak(a)
            result = await server.call_tool("call_listen_audio", {})
            assert [part.type for part in result.content] == ["text"]
            assert result.structured_content["error"] == ("listen_mode_mismatch" if authorized else "not_agent_turn")
            assert not a._incoming
            assert a._raw_utterances.qsize() == int(authorized)
        await a.return_to_person()
    asyncio.run(run())


def test_opt_in_handoff_does_not_expose_old_speech():
    async def run():
        a, server = fixture()
        speak(a)
        waiting = asyncio.create_task(a.wait_for_handoff(1, direct_audio=True))
        await asyncio.sleep(0)
        await connect(a, "handoff")
        assert (await waiting)["listen_mode"] == "audio"
        assert not a._incoming
        pending = asyncio.create_task(server.call_tool("call_listen_audio", {"timeout_s": 4.0}))
        await asyncio.sleep(.02)
        await a._on_event({"event": "handoff", "owner": "person"})
        reply = await asyncio.wait_for(pending, .5)
        assert [part.type for part in reply.content] == ["text"]
        assert reply.structured_content["error"] == "turn_ended"
        await connect(a, "handoff")
        assert a.snapshot()["listen_mode"] == "text"
    asyncio.run(run())


def test_bounded_buffer_reports_truncation_and_clears_on_disconnect():
    async def run():
        a, server = fixture()
        await a.answer(direct_audio=True)
        await connect(a)
        for _ in range(45):
            speak(a)
        assert len(a._incoming) <= MAX_LISTEN_BYTES
        r = await server.call_tool("call_listen_audio", {})
        assert r.structured_content["clarification_needed"]
        assert r.structured_content["audio_s"] == 20
        speak(a)
        await a._on_event({"event": "bridge_closed"})
        assert not a._incoming and a.turn is None
    asyncio.run(run())
