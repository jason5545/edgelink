import asyncio
import threading

import pytest

from edgelink_call_agent.server import CallAgent
from edgelink_call_agent.speech import Speech, VoiceReference


class ProbeSpeech(Speech):
    def __init__(self):
        super().__init__(VoiceReference("", ""))
        self.events = []
        self.warm = threading.Event()
        self.warm.set()
        self.fail = False

    def _load(self):
        self.events.append("load")
        self._asr = object()
        assert self.warm.wait(2)
        if self.fail:
            raise ValueError("unavailable")
        self._tts = object()

    def _unload(self):
        self.events.append("unload")
        self._asr = self._tts = None


class OfflineBridge:
    def __init__(self):
        self.connected = asyncio.Event()
        self.connected.set()
        self.requests = []

    async def request(self, op, **fields):
        self.requests.append((op, fields.get("ready")))
        return {"ok": True, "turn": "offline"}


def fixture():
    speech = ProbeSpeech()
    agent = CallAgent(speech, model_idle_seconds=0.04)
    agent.bridge = OfflineBridge()
    return agent, speech


async def until(predicate):
    async with asyncio.timeout(1):
        while not predicate():
            await asyncio.sleep(.002)


@pytest.mark.parametrize("operation", ["dial", "answer"])
def test_no_models_for_status_and_no_phone_action_before_warmup(operation):
    async def run():
        agent, speech = fixture()
        assert (await agent.status())["speech_models"] == "cold"
        assert speech.events == []
        speech.warm.clear()
        start = asyncio.create_task(agent.dial("mock") if operation == "dial" else agent.answer())
        await until(lambda: speech.events)
        assert agent.bridge.requests == [("status", None)]
        assert agent.snapshot()["speech_models"] == "loading"
        speech.warm.set()
        assert (await start)["ok"]
        assert agent.bridge.requests[-1] == (operation, None)
        await asyncio.sleep(.08)
        assert agent.snapshot()["speech_models"] == "ready"
        await agent._on_event({"event": "bridge_closed"})
        await until(lambda: speech.events == ["load", "unload"])
        assert agent.snapshot()["speech_models"] == "cold"
    asyncio.run(run())


def test_waiters_share_warmup_and_hold_models_until_last_reclaim():
    async def run():
        agent, speech = fixture()
        speech.warm.clear()
        waiters = [asyncio.create_task(agent.wait_for_handoff(1)) for _ in range(2)]
        await until(lambda: speech.events)
        assert agent.bridge.requests == []
        waiters[0].cancel()
        await asyncio.gather(waiters[0], return_exceptions=True)
        speech.warm.set()
        await until(lambda: agent.bridge.requests == [("waiting", True)])
        await asyncio.sleep(.08)
        assert speech.events == ["load"]
        await agent._on_event({"event": "handoff", "owner": "agent", "session": "s", "turn": "t"})
        assert (await waiters[1])["ready"]
        assert agent.bridge.requests[-1] == ("waiting", False)
        await asyncio.sleep(.08)
        assert speech.events == ["load"]
        await agent._on_event({"event": "handoff", "owner": "person"})
        await until(lambda: speech.events == ["load", "unload"])
    asyncio.run(run())


def test_cancelled_only_request_does_not_keep_models_or_start_call():
    async def run():
        agent, speech = fixture()
        speech.warm.clear()
        task = asyncio.create_task(agent.dial("mock"))
        await until(lambda: speech.events)
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)
        speech.warm.set()
        await until(lambda: speech.events == ["load", "unload"])
        assert not agent.bridge.requests
    asyncio.run(run())


def test_failed_warmup_releases_partial_models_and_allows_retry():
    async def run():
        agent, speech = fixture()
        speech.fail = True
        result = await agent.wait_for_handoff(1)
        assert not result["ready"] and result["error"] == "speech_unavailable"
        assert speech.events == ["load", "unload"] and speech._asr is None
        assert not agent.bridge.requests
        speech.fail = False
        assert (await agent.answer())["ok"]
        assert speech.events[-1] == "load"
        await agent._on_event({"event": "call_status", "state": "ended"})
        await until(lambda: speech.events.count("unload") == 2)
    asyncio.run(run())


def test_boot_does_not_open_voice_reference_or_load_models(monkeypatch):
    from edgelink_call_agent import server
    import uvicorn

    async def noop(*args):
        pass

    def unexpected(*args):
        pytest.fail("啟動服務時不應讀取語音樣本或載入模型")

    monkeypatch.setattr(VoiceReference, "load_default", unexpected)
    monkeypatch.setattr(Speech, "_load", unexpected)
    monkeypatch.setattr(server, "load_or_create_token", lambda: "unused")
    monkeypatch.setattr(server.BridgeClient, "run_forever", noop)
    monkeypatch.setattr(CallAgent, "transcribe_loop", noop)
    monkeypatch.setattr(uvicorn.Server, "serve", noop)
    asyncio.run(server.serve(0, 55))


def test_wait_timeout_can_be_extended_without_reloading_or_advertising_early():
    async def run():
        agent, speech = fixture()
        speech.warm.clear()
        reply = await agent.wait_for_handoff(.1)
        assert not reply["ready"] and reply["speech_models"] == "loading"
        assert not agent.bridge.requests
        next_wait = asyncio.create_task(agent.wait_for_handoff(.15))
        speech.warm.set()
        await until(lambda: agent.bridge.requests)
        assert not (await next_wait)["ready"]
        assert agent.bridge.requests == [("waiting", True), ("waiting", False)]
        await until(lambda: speech.events == ["load", "unload"])
    asyncio.run(run())


def test_call_change_during_warmup_prevents_late_answer():
    async def run():
        agent, speech = fixture()
        speech.warm.clear()
        start = asyncio.create_task(agent.answer())
        await until(lambda: speech.events)
        await agent._on_event({"event": "call_status", "state": "ended"})
        speech.warm.set()
        assert (await start)["error"] == "call_changed"
        assert not agent.bridge.requests
        await until(lambda: speech.events == ["load", "unload"])
    asyncio.run(run())


def test_new_request_queues_behind_unload_and_rewarms():
    async def run():
        agent, speech = fixture()
        unloading, resume = threading.Event(), threading.Event()
        original = speech._unload

        def hold():
            unloading.set()
            assert resume.wait(2)
            original()

        speech._unload = hold
        assert (await agent.dial("mock"))["ok"]
        await agent._on_event({"event": "call_status", "state": "ended"})
        await until(unloading.is_set)
        second = asyncio.create_task(agent.answer())
        await asyncio.sleep(.02)
        assert agent.bridge.requests == [("dial", None)]
        assert speech.model_state == "loading"
        resume.set()
        assert (await second)["ok"]
        assert speech.events == ["load", "unload", "load"]
        await agent._on_event({"event": "bridge_closed"})
        await until(lambda: speech.events.count("unload") == 2)
    asyncio.run(run())


def test_unrelated_idle_events_and_status_do_not_postpone_unload():
    async def run():
        agent, speech = fixture()
        assert (await agent.answer())["ok"]
        await agent._on_event({"event": "handoff", "owner": "person"})
        for _ in range(10):
            await agent.status()
            await agent._on_event({"event": "bridge_closed"})
            await asyncio.sleep(.01)
        assert speech.events == ["load", "unload"]
    asyncio.run(run())


def test_two_concurrent_start_requests_cannot_both_reach_phone():
    async def run():
        agent, speech = fixture()
        original = agent.bridge.request

        async def slow_request(*args, **kwargs):
            reply = await original(*args, **kwargs)
            await asyncio.sleep(.02)
            return reply

        agent.bridge.request = slow_request
        speech.warm.clear()
        start = asyncio.create_task(agent.dial("mock"))
        await until(lambda: speech.events)
        second = asyncio.create_task(agent.answer())
        await asyncio.sleep(.01)
        speech.warm.set()
        assert (await start)["ok"]
        assert agent.bridge.requests == [("dial", None)]
        assert (await second)["error"] == "call_in_progress"
        await agent._on_event({"event": "bridge_closed"})
        await until(lambda: speech.events == ["load", "unload"])
    asyncio.run(run())
