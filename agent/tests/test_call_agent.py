import asyncio

from edgelink_call_agent.server import UPLINK_LEAD_IN, CallAgent


class FakeBridge:
    def __init__(self):
        self.sent = []
        self.requests = []

    async def request(self, op, timeout=5.0, **fields):
        self.requests.append(op)
        return {"ok": True, "queuedUplinkMs": 0}

    async def send_uplink(self, pcm):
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
        agent._cap_task.cancel()
        return agent
    assert asyncio.run(run()).end_reason == "line_dropped"


def test_say_leads_first_chunk_with_silence():
    async def run():
        agent = CallAgent(FakeSpeech(), max_call_seconds=60)
        agent.bridge = FakeBridge()
        await agent.dial("0800080123")
        agent.audio_state = "pcm_uplink_ready"
        await agent.say("查帳單。", wait=False)
        await asyncio.sleep(0.01)
        agent._cap_task.cancel()
        return agent.bridge.sent
    sent = asyncio.run(run())
    assert sent[0].startswith(UPLINK_LEAD_IN) and len(sent[0]) == len(UPLINK_LEAD_IN) + 320
    assert sent[1] == b"\x02\x00" * 160
