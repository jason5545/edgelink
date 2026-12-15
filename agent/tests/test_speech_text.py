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
