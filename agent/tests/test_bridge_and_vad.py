import numpy as np
import pytest

from edgelink_call_agent.bridge import CONTROL, UPLINK_PCM, drain_frames, encode_frame
from edgelink_call_agent.vad import Segmenter


def test_frame_roundtrip_and_partial():
    data = bytearray(encode_frame(CONTROL, b'{"op":"status"}') + encode_frame(UPLINK_PCM, b"\x01\x00\x02\x00"))
    tail = data[-3:]
    head = data[:-3]
    buffer = bytearray(head)
    frames = drain_frames(buffer)
    assert frames == [(CONTROL, b'{"op":"status"}')]
    buffer.extend(tail)
    assert drain_frames(buffer) == [(UPLINK_PCM, b"\x01\x00\x02\x00")]
    assert buffer == bytearray()


def test_bad_frame_type_raises():
    with pytest.raises(ValueError):
        drain_frames(bytearray(b"\x09\x00\x00\x00\x00"))


def tone(ms, amp=8000):
    t = np.arange(16 * ms) / 16000
    return (np.sin(2 * np.pi * 300 * t) * amp).astype("<i2").tobytes()


def silence(ms, amp=30):
    rng = np.random.default_rng(0)
    return (rng.standard_normal(16 * ms) * amp).astype("<i2").tobytes()


def test_segmenter_splits_on_silence():
    seg = Segmenter()
    out = []
    for chunk in (silence(500), tone(700), silence(1000), tone(400), silence(1000)):
        # Feed in 40 ms frames like the phone does.
        for i in range(0, len(chunk), 1280):
            out += seg.feed(chunk[i:i + 1280])
    assert len(out) == 2
    assert 0.7 <= len(out[0]) / 16000 <= 0.7 + 0.6 + 0.85  # tone + preroll + end silence
    assert not seg.in_speech


def test_segmenter_ignores_clicks_and_flushes():
    seg = Segmenter()
    assert seg.feed(silence(300) + tone(40) + silence(1000)) == []
    seg.feed(tone(600))
    assert seg.in_speech
    assert seg.flush() is not None
