import asyncio

from edgelink_call_agent.server import UPLINK_LEAD_IN, CallAgent


class FakeBridge:
    def __init__(self):
        self.connected = asyncio.Event()
        self.sent = []
        self.requests = []

    async def request(self, op, timeout=5.0, **fields):
        self.requests.append(op)
        return {"ok": True, "queuedUplinkMs": 0, "turn": "turn-a"}

    async def send_uplink(self, pcm, turn):
        self.sent.append(pcm)


class FakeSpoken:
    seconds = 0.1
    attempts = 1
    worst_cer = 0.0


class FakeSpeech:
    async def speak(self, text, on_pcm, cancel):
        on_pcm(b"\x01\x00" * 160)
        on_pcm(b"\x02\x00" * 160)
        return FakeSpoken()


def make_agent():
    agent = CallAgent(FakeSpeech(), max_call_seconds=0.05)
    agent.bridge = FakeBridge()
    return agent


def test_time_cap_sets_end_reason():
    async def run():
        agent = make_agent()
        await agent.dial("0800080123")
        await asyncio.sleep(0.1)
        await agent._on_event({"event": "call_status", "state": "disconnected"})
        return agent
    agent = asyncio.run(run())
    assert agent.call_state == "ended"
    assert agent.end_reason == "time_cap"


def test_far_end_drop_is_line_dropped():
    async def run():
        agent = CallAgent(FakeSpeech(), max_call_seconds=60)
        agent.bridge = FakeBridge()
        await agent.dial("0800080123")
        await agent._on_event({"event": "call_status", "state": "disconnected"})
        assert agent._cap_task is None
        return agent
    assert asyncio.run(run()).end_reason == "line_dropped"


def test_say_leads_first_chunk_with_silence():
    async def run():
        agent = CallAgent(FakeSpeech(), max_call_seconds=60)
        agent.bridge = FakeBridge()
        await agent.dial("0800080123")
        await grant(agent)
        await agent.say("查帳單。", wait=False)
        await asyncio.sleep(0.01)
        agent._cap_task.cancel()
        return agent.bridge.sent
    sent = asyncio.run(run())
    assert sent[0].startswith(UPLINK_LEAD_IN) and len(sent[0]) == len(UPLINK_LEAD_IN) + 320
    assert sent[1] == b"\x02\x00" * 160

async def grant(agent, turn="turn-a", session="s1"):
    await agent._on_event({"event": "handoff", "owner": "agent", "turn": turn, "session": session})


async def reclaim(agent):
    await agent._on_event({"event": "handoff", "owner": "person"})


def test_personal_call_is_private_until_ui_handoff_and_after_reclaim():
    async def run():
        agent = make_agent()
        await agent._on_event({"event": "call_status", "state": "active"})
        for i in range(2):
            assert (await agent.listen(1))["error"] == "not_agent_turn"
            assert not (await agent.say("不該送出", False))["ok"]
            assert not (await agent.dtmf("5"))["ok"]
            assert not (await agent.hangup())["ok"]
            assert not agent.bridge.requests
            agent._on_downlink(b"\x00\x10" * 3200)
            assert not agent.segmenter.in_speech
            waiter = asyncio.create_task(agent.wait_for_handoff(1))
            await asyncio.sleep(0)
            await grant(agent, f"turn-{i}")
            assert (await waiter)["ready"]
            assert agent.snapshot()["speaker"] == "agent"
            agent._on_downlink(b"\x00\x10" * 3200)
            assert agent.segmenter.in_speech
            agent._heard.put_nowait("上一段")
            await reclaim(agent)
            assert agent.snapshot()["speaker"] == "person"
            assert agent._heard.empty() and not agent.segmenter.in_speech
            assert agent.call_state == "active"
    asyncio.run(run())


def test_yield_revokes_agent_cap_and_never_hangs_up_personal_call():
    async def run():
        agent = make_agent()
        await agent.dial("0800080123")
        await grant(agent)
        assert (await agent.return_to_person())["ok"]
        await grant(agent, "turn-b")
        await asyncio.sleep(0.09)
        assert agent.bridge.requests == ["dial", "yield"]
        assert agent.turn == "turn-b" and agent._cap_task is None
        await agent._on_event({"event": "bridge_closed"})
        assert agent.turn is None
        assert agent.end_reason == "bridge_closed"
    asyncio.run(run())


def test_late_speech_and_waiting_speech_do_not_cross_handoff():
    async def run():
        agent = make_agent()
        started = asyncio.Event()
        resume = asyncio.Event()

        async def late(text, on_pcm, cancel):
            started.set()
            await resume.wait()
            assert cancel.is_set()
            on_pcm(b"\x00\x02")
            return FakeSpoken()

        agent.speech.speak = late
        await grant(agent)
        first = asyncio.create_task(agent.say("舊句子", False))
        await started.wait()
        second = asyncio.create_task(agent.say("排隊中的句子", False))
        old_listen = asyncio.create_task(agent.listen(10))
        await asyncio.sleep(0)
        await reclaim(agent)
        await grant(agent, "turn-b")
        agent._heard.put_nowait("新對話")
        resume.set()
        assert not (await first)["ok"]
        assert not (await second)["ok"]
        assert (await asyncio.wait_for(old_listen, 1))["heard"] == []
        assert agent._heard.get_nowait() == "新對話"
        assert agent.bridge.sent == [] and agent.transcript == []
    asyncio.run(run())


def test_late_asr_result_discarded_after_reclaim():
    async def run():
        agent = make_agent()
        entered = asyncio.Event()
        resume = asyncio.Event()

        async def asr(*args):
            entered.set()
            await resume.wait()
            return "前一輪"

        agent.speech.transcribe = asr
        await grant(agent)
        worker = asyncio.create_task(agent.transcribe_loop())
        agent._raw_utterances.put_nowait((agent.turn, [1]))
        await entered.wait()
        await reclaim(agent)
        await grant(agent, "turn-b")
        resume.set()
        await asyncio.sleep(0)
        assert agent.transcript == [] and agent._heard.empty()
        worker.cancel()
        await asyncio.gather(worker, return_exceptions=True)
    asyncio.run(run())


def test_mcp_initiated_cap_reason_survives_audio_stop():
    async def run():
        agent = make_agent()
        await agent.dial("0800080123")
        await grant(agent)
        await asyncio.sleep(0.1)
        await agent._on_event({"event": "audio", "state": "stopped"})
        await agent._on_event({"event": "call_status", "state": "ended"})
        assert agent.end_reason == "time_cap"
        assert agent.bridge.requests == ["dial", "hangup"]
    asyncio.run(run())


def test_late_dial_reply_cannot_reclaim_personal_call():
    async def run():
        agent = make_agent()

        async def race(op, **args):
            await grant(agent)
            await reclaim(agent)
            return {"ok": True, "turn": "turn-a"}

        agent.bridge.request = race
        reply = await agent.dial("0800080123")
        assert not reply["ok"]
        assert reply["speaker"] == "person"
        assert agent.turn is None and agent._cap_task is None
    asyncio.run(run())


def test_mcp_wait_and_return_leave_the_same_call_active():
    from edgelink_call_agent.server import build_server

    async def run():
        agent = make_agent()
        server = build_server(agent)
        agent.bridge.connected.set()
        await agent._on_event({"event": "call_status", "state": "active"})

        async def use(name, **args):
            reply = await server.call_tool(name, args)
            assert not reply.is_error
            return reply.structured_content

        waiter = asyncio.create_task(use("call_wait_for_handoff", timeout_s=2))
        await asyncio.sleep(0)
        assert agent.bridge.requests == ["waiting"]
        await grant(agent)
        assert (await waiter)["ready"]
        assert (await use("call_return_to_person"))["speaker"] == "person"
        assert agent.call_state == "active"
        assert not (await use("call_hangup"))["ok"]
        assert not (await use("call_dtmf", digits="5"))["ok"]
        assert agent.bridge.requests == ["waiting", "waiting", "yield"]
    asyncio.run(run())


def test_mcp_direct_calls_do_not_wait_for_a_personal_turn():
    from edgelink_call_agent.server import build_server

    async def run(op):
        agent = CallAgent(FakeSpeech(), max_call_seconds=60)
        agent.bridge = FakeBridge()
        server = build_server(agent)

        async def use(name, **args):
            reply = await server.call_tool(name, args)
            assert not reply.is_error
            return reply.structured_content

        args = {"number": "0800080123"} if op == "dial" else {}
        start = await use("call_" + op, **args)
        assert start["ok"] and start["call_mode"] == "direct"
        assert start["speaker"] == "pending"
        # The bridge activates the agent on phone audio readiness, without
        # a user transfer, an identity-check step or a wait_for_handoff tool.
        await agent._on_event({"event": "handoff", "owner": "agent", "turn": "turn-a",
                               "session": "s1", "mode": "direct"})
        agent._heard.put_nowait("您好")
        response = await use("call_listen", timeout_s=0.15)
        assert response["heard"] == ["您好"] and response["call_mode"] == "direct"
        assert (await use("call_say", text="您好", wait=False))["ok"]
        await asyncio.sleep(0.01)
        assert agent.bridge.sent
        assert (await use("call_hangup"))["ok"]
        await agent._on_event({"event": "action_result", "action": "hangup", "ok": True})
        assert agent.bridge.requests == [op, "hangup"]
        assert agent.call_mode == "person" and agent.end_reason == "agent_hangup"

    for op in ("dial", "answer"):
        asyncio.run(run(op))


def test_direct_call_can_be_reclaimed_and_transferred_without_redial():
    async def run():
        agent = make_agent()
        await agent.dial("0800080123")
        await grant(agent)
        assert agent.snapshot()["call_mode"] == "direct"
        await reclaim(agent)
        assert agent.snapshot()["call_mode"] == "person"
        assert not (await agent.hangup())["ok"]
        await grant(agent, "turn-b")
        assert agent.snapshot()["call_mode"] == "handoff"
        assert agent._cap_task is None
        assert agent.bridge.requests == ["dial"]
    asyncio.run(run())


# 直接提供能量測試用的固定樣本值，不啟用音訊裝置、模型或手機連線。
def feed(agent, speech_ms, pause_ms=0):
    agent._on_downlink(b"\x00\x10" * (speech_ms * 16) + bytes(pause_ms * 32))


def test_asr_at_400ms_but_no_speech_until_800ms_of_received_quiet():
    async def run():
        agent = make_agent()
        await grant(agent)

        async def asr(*args):
            return "兩份"

        agent.speech.transcribe = asr
        worker = asyncio.create_task(agent.transcribe_loop())
        feed(agent, 100, 380)
        assert agent._raw_utterances.empty()
        feed(agent, 0, 20)
        result = await asyncio.wait_for(agent.listen(1), 0.2)
        assert result["heard"] == ["兩份"]
        speaking = asyncio.create_task(agent.say("好。", False, result["heard_revision"]))
        await asyncio.sleep(0)
        assert not speaking.done() and not agent.bridge.sent
        feed(agent, 0, 380)
        await asyncio.sleep(0)
        assert not agent.bridge.sent
        feed(agent, 0, 20)
        assert (await asyncio.wait_for(speaking, .2))["ok"]
        assert agent.bridge.sent
        worker.cancel()
        await asyncio.gather(worker, return_exceptions=True)
    asyncio.run(run())


def test_asr_in_progress_does_not_lose_second_clause():
    async def run():
        agent = make_agent()
        await grant(agent)
        started, release = asyncio.Event(), asyncio.Event()

        async def asr(*args):
            started.set()
            await release.wait()
            return "下午才有外送。"

        agent.speech.transcribe = asr
        agent._heard.put_nowait("有外送。")
        feed(agent, 100, 800)
        worker = asyncio.create_task(agent.transcribe_loop())
        await started.wait()
        reply = asyncio.create_task(agent.listen(2))
        await asyncio.sleep(.45)
        assert not reply.done() and agent.snapshot()["input_busy"]
        assert not (await agent.say("那就中午。", False))["ok"]
        release.set()
        assert (await asyncio.wait_for(reply, .2))["heard"] == ["有外送。", "下午才有外送。"]
        worker.cancel()
        await asyncio.gather(worker, return_exceptions=True)
    asyncio.run(run())


def test_correction_cancels_old_reply_at_short_and_long_pauses():
    async def run(pause):
        agent = make_agent()
        await grant(agent)
        started, release = asyncio.Event(), asyncio.Event()

        async def synth(text, push, cancel):
            started.set()
            await release.wait()
            assert cancel.is_set()
            push(b"stale")
            return FakeSpoken()

        texts = iter(["兩份", "不，三份"])
        async def asr(*args):
            return next(texts)

        agent.speech.transcribe = asr
        agent.speech.speak = synth
        worker = asyncio.create_task(agent.transcribe_loop())
        feed(agent, 180, pause)
        if pause < 400:
            assert agent._raw_utterances.empty()
            assert not (await agent.say("兩份。", False))["ok"]
            assert not agent.bridge.sent
            return
        old = (await agent.listen(1))["heard_revision"]
        task = asyncio.create_task(agent.say("兩份。", False, old))
        await started.wait()
        feed(agent, 80)
        assert not (await agent.dtmf("2",old))["ok"]
        feed(agent, 0, 800)
        release.set()
        assert (await task)["error"] == "listen_again"
        assert (await agent.listen(1))["heard"] == ["不，三份"]
        assert (await agent.say("兩份。", False, old))["error"] == "listen_again"
        assert not agent.bridge.sent
        assert not agent.bridge.requests
        worker.cancel()
        await asyncio.gather(worker, return_exceptions=True)
    for pause in (350, 600, 900, 1500):
        asyncio.run(run(pause))


def test_barge_in_interrupts_playback_and_cold_start_requires_matching_warm_ack():
    async def run():
        agent = make_agent()
        await grant(agent)
        await agent._on_event({"event": "uplink_warm", "turn": "stale"})
        assert not agent.snapshot()["uplink_warm"]
        await agent._on_event({"event": "uplink_warm", "turn": agent.turn})
        assert (await agent.say("您好。", False))["ok"]
        assert len(agent.bridge.sent[0]) == 320
        feed(agent, 80)
        await asyncio.sleep(0)
        assert agent.bridge.requests == ["clear_uplink"]
        assert not agent.snapshot()["uplink_warm"]
        assert (await agent.say("上一句", False))["error"] == "listen_again"
        await reclaim(agent)
        assert not agent.turn and agent.bridge.requests == ["clear_uplink"]
    asyncio.run(run())


def test_say_reports_unverified_without_sending_or_logging_success():
    from edgelink_call_agent.speech import SpeechVerificationError
    async def run():
        agent = make_agent()
        await grant(agent)
        async def fail(*args):
            raise SpeechVerificationError()
        agent.speech.speak = fail
        assert (await agent.say("兩份。", False))["error"] == "speech_unverified"
        assert agent.bridge.sent == [] and agent.transcript == []
    asyncio.run(run())


def test_unrecognized_correction_requires_clarification_and_prevents_stale_response():
    async def run():
        agent = make_agent()
        await grant(agent)
        first_revision = agent.snapshot()["heard_revision"]
        agent._heard.put_nowait("可以外送")

        async def empty(*args):
            return ""

        agent.speech.transcribe = empty
        worker = asyncio.create_task(agent.transcribe_loop())
        feed(agent, 100, 900)
        result = await agent.listen(1)
        assert result["clarification_needed"] and result["heard"] == ["可以外送"]
        assert not (await agent.say("好", False, first_revision))["ok"]
        assert not agent.bridge.sent
        worker.cancel()
        await asyncio.gather(worker, return_exceptions=True)
    asyncio.run(run())


def test_call_duration_stops_at_hangup():
    async def run():
        agent = make_agent()
        await grant(agent)
        await agent._on_event({"event":"call_status", "state":"ended"})
        duration = agent.snapshot()["elapsed_s"]
        await asyncio.sleep(.12)
        assert agent.snapshot()["elapsed_s"] == duration
    asyncio.run(run())
