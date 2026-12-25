from edgelink_call_agent.speech import char_error_rate, max_seconds_for, split_sentences


def test_split_adds_terminal_punctuation():
    assert split_sentences("查詢帳單") == ["查詢帳單。"]
    assert split_sentences("好，我要三杯雞。再一個炒青菜") == ["好，我要三杯雞。", "再一個炒青菜。"]
    assert split_sentences("請問有外送嗎？謝謝！") == ["請問有外送嗎？", "謝謝！"]


def test_cer_folds_simplified_and_punctuation():
    assert char_error_rate("查詢帳單。", "查詢賬單") == 0.0
    assert char_error_rate("查詢帳單。", "查询账单") > 0  # simplified 查询 is not folded; ASR output goes through s2tw first
    assert char_error_rate("好的，謝謝。", "好的，曉得。") == 0.5
    assert char_error_rate("對。", "") == 1.0


def test_max_seconds():
    assert max_seconds_for("查詢帳單。") == 0.5 * 4 + 1.2


def test_prompt_echo_is_dropped():
    from edgelink_call_agent.speech import is_prompt_echo
    assert is_prompt_echo("這是一通打到臺灣的電話，對方說臺灣華語。")
    assert not is_prompt_echo("中華電信您好")


def test_equivalent_numbers_preserve_value_and_leading_zeroes():
    for intended, heard in [
        ("一百二十號", "120號"),
        ("兩份", "2份"),
        ("兩百零五元", "２０５元"),
        ("一千零二十元", "1020元"),
        ("電話零九一二三四五六七八", "電話0912345678"),
        ("一點五公斤", "1.5公斤"),
    ]:
        assert char_error_rate(intended, heard) == 0
    for intended, heard in [
        ("一百二號", "102號"), ("零一二", "12"), ("1.5", "15"),
        ("一、二", "12"), ("一百二十號", "130號"), ("不要加辣", "要加辣"),
    ]:
        assert char_error_rate(intended, heard) > 0


def test_bad_retries_never_send_even_the_first_verified_sentence(monkeypatch):
    from edgelink_call_agent import speech as module
    from threading import Event
    import pytest
    from unittest.mock import Mock

    speech = object.__new__(module.Speech)
    speech._render = Mock(return_value=[1])
    monkeypatch.setattr(module, "resample_24k_to_16k", lambda _: [1])
    monkeypatch.setattr(module, "float_to_pcm16", lambda _: b"fixture")
    for want, wrong in [
        ("我要訂兩份炒飯。", "我要訂三份炒飯。"), ("炒青菜一份。", "炒青椒一份。"),
        ("麻煩不要加辣。", "麻煩要加辣。"), ("七點前送到。", "六點前送到。"),
        ("送到中山路一百二十號。", "送到中山路一百三十號。"),
        ("不要。", "可以。"),
    ]:
        speech._transcribe_sync = Mock(side_effect=["您好"] + [wrong] * module.MAX_TAKES)
        out = []
        with pytest.raises(module.SpeechVerificationError):
            speech._speak_sync("您好。" + want, out.append, Event())
        assert not out
        assert speech._transcribe_sync.call_count == module.MAX_TAKES + 1


def test_synthesis_cancellation_stops_at_next_chunk():
    from edgelink_call_agent.speech import Speech
    from threading import Event
    speech = object.__new__(Speech)
    cancel = Event()

    def chunks(*args):
        yield [1]
        cancel.set()
        yield [2]
        raise AssertionError("不該繼續合成")

    speech._tts_stream = chunks
    assert speech._render("測試", True, cancel) is None
