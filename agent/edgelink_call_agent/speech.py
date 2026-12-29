"""Speech in and out, on one MLX worker thread.

ASR: Qwen3-ASR 1.7B (8-bit), the same family Voco uses.
TTS: Breeze TTS 2 voice direction with Jason's reference clip (VocoReplayLab
notes/voice-clone-clarity-20260924.md: temperature 0.7, English instruction
for clear Taiwan Mandarin). cfg is 3, not the talk's 6: on short phone
phrases cfg 6 passed an ASR check in 9/15 takes, cfg 3 in 13/15, pure clone
14/15 (2026-12-15, five phrases x three seeds). Every take is ASR-checked.

Nothing here writes audio or text to disk.
"""

from __future__ import annotations

import asyncio
import concurrent.futures
import gc
import logging
import os
import re
import threading
import time
import unicodedata
from dataclasses import dataclass
from typing import Callable

import numpy as np
from scipy.signal import resample_poly

log = logging.getLogger("edgelink.call_agent")

ASR_MODEL = "mlx-community/Qwen3-ASR-1.7B-8bit"
TTS_MODEL = "mlx-community/Breeze-TTS-2-mlx"
TTS_REVISION = "3c8829fb7fd335818f085cd2ef49b4100c0e46c8"
TTS_INSTRUCT = (
    "Speak clear, standard Taiwan Mandarin with crisp consonants and full vowels, "
    "at a steady, unhurried pace."
)


ASR_CONTEXT = "這是一通打到台灣的電話，對方說台灣華語。"
TTS_CFG = 3
MAX_TAKES = 3
_PUNCT = set("，。！？、；：,.!?;: 「」『』（）()…—-~～\n\t")
# ASR writes simplified forms; Taiwan text uses some characters OpenCC maps
# differently. Fold the ones that show up on the phone.
_FOLD = str.maketrans({"賬": "帳", "账": "帳", "帐": "帳", "裏": "裡", "台": "臺"})


@dataclass
class SpeakResult:
    seconds: float = 0.0
    attempts: int = 0
    worst_cer: float = 0.0


def is_prompt_echo(text: str) -> bool:
    """On near-silent audio the model can read the context prompt back."""
    return "打到台灣的電話" in text.replace("臺", "台")


def split_sentences(text: str) -> list[str]:
    """Splits at sentence ends; every piece ends with punctuation (Breeze runs
    away on unpunctuated short text)."""
    pieces: list[str] = []
    current = ""
    for char in text.strip():
        current += char
        if char in "。！？!?；;\n":
            if current.strip():
                pieces.append(current.strip())
            current = ""
    if current.strip():
        pieces.append(current.strip())
    out = []
    for piece in pieces:
        if piece[-1] not in "。！？!?；;，,":
            piece += "。"
        out.append(piece)
    return out


# 僅折合可確定等值的數字寫法。保留前導零、正負號、金額與範圍符號。
_DIGITS = str.maketrans("零〇一二兩三四五六七八九", "001223456789")
_NUMBER = re.compile(r"[0-9零〇一二兩三四五六七八九十百千萬億]+")
_UNITS = {"十": 10, "百": 100, "千": 1000}


def _spoken_integer(match: re.Match) -> str:
    raw = match.group()
    digits = raw.translate(_DIGITS)
    if digits.isascii() and digits.isdigit():
        return digits
    if "萬" in raw or "億" in raw or digits.startswith("0"):
        return raw
    # 僅接受明確的十、百、千位。像「一百二」一律保留原文，不猜是 102 或 120。
    value = 0
    unit = 10000
    pending = None
    zero = False
    for i, ch in enumerate(digits):
        if ch == "0" and pending is None and not zero:
            zero = True
            continue
        if ch.isdigit():
            if ch == "0" or pending is not None:
                return raw
            pending = int(ch)
            continue
        next_unit = _UNITS[ch]
        if i == 0 and ch == "十":
            pending = 1
        if pending is None or next_unit >= unit:
            return raw
        if value and (unit > next_unit * 10) != zero:
            return raw
        value += pending * next_unit
        unit, pending, zero = next_unit, None, False
    if pending is None:
        return raw if zero else str(value)
    if (unit > 10) != zero:
        return raw
    return str(value + pending)


def _normalize(text: str) -> str:
    text = unicodedata.normalize("NFC", text).translate(_FOLD).lower()
    text = re.sub(r"[０-９]", lambda m: str(int(m.group())), text)
    text = _NUMBER.sub(_spoken_integer, text)
    # 標點可省略，但不能把 1.5 當作 15，也不能把兩組數字接成一組。
    text = re.sub(r"(?<=\d)[.．點](?=\d)", "·", text)
    text = re.sub(r"(?<=\d)[,，、\s]+(?=\d)", "|", text)
    return "".join(ch for ch in text if ch not in _PUNCT)


class SpeechVerificationError(Exception):
    """合成內容無法確認，整次發話均不送出。"""


def char_error_rate(reference: str, hypothesis: str) -> float:
    ref = _normalize(reference)
    hyp = _normalize(hypothesis)
    if not ref:
        return 0.0 if not hyp else 1.0
    previous = list(range(len(hyp) + 1))
    for i, r in enumerate(ref, 1):
        current = [i]
        for j, h in enumerate(hyp, 1):
            current.append(min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (r != h)))
        previous = current
    return min(1.0, previous[-1] / len(ref))


def max_seconds_for(text: str) -> float:
    return 0.5 * sum(ch not in _PUNCT for ch in text) + 1.2


def agent_dir() -> str:
    return os.path.expanduser("~/Library/Application Support/EdgeLink/agent")


@dataclass
class VoiceReference:
    audio_path: str
    text: str

    @classmethod
    def load_default(cls) -> "VoiceReference":
        base = agent_dir()
        with open(os.path.join(base, "voice-ref.txt"), encoding="utf-8") as handle:
            text = handle.read().strip()
        return cls(os.path.join(base, "voice-ref.wav"), text)


def float_to_pcm16(audio: np.ndarray) -> bytes:
    clipped = np.clip(audio, -1.0, 1.0)
    return (clipped * 32767.0).astype("<i2").tobytes()


def resample_24k_to_16k(audio: np.ndarray) -> np.ndarray:
    return resample_poly(audio, 2, 3).astype(np.float32)


class Speech:
    def __init__(self, voice: VoiceReference | None = None) -> None:
        self._voice = voice
        self._pool = concurrent.futures.ThreadPoolExecutor(max_workers=1, thread_name_prefix="mlx")
        self._asr = None
        self._tts = None
        self._to_traditional = None
        self._prepared: asyncio.Future[bool] | None = None

    @property
    def model_state(self) -> str:
        if self._prepared is None:
            return "cold"
        if not self._prepared.done():
            return "loading"
        return "ready" if self._prepared.result() else "cold"

    async def prepare(self) -> bool:
        # 同時待命只暖機一次。單一 MCP 請求取消時，其他請求仍可等同一份結果。
        if self.model_state == "cold":
            self._prepared = asyncio.get_running_loop().run_in_executor(self._pool, self._warm)
        return await asyncio.shield(self._prepared)

    def release(self) -> None:
        # 先撤銷就緒狀態。卸載、推論和下一次暖機在同一條執行緒依序執行。
        if self.model_state != "cold":
            self._pool.submit(self._unload)
        self._prepared = None

    def _warm(self) -> bool:
        started = time.monotonic()
        log.info("loading models")
        try:
            self._load()
        except Exception as exc:
            log.error("speech model load failed: %s", type(exc).__name__)
        else:
            log.info("models ready in %.1fs", time.monotonic() - started)
            return True
        # 離開例外範圍後才清理，避免 traceback 仍持有載入到一半的權重。
        self._unload()
        return False

    def _unload(self) -> None:
        self._asr = self._tts = self._to_traditional = None
        gc.collect()
        try:
            import mlx.core as mx
            mx.clear_cache()
            log.info("models unloaded active_mib=%.1f cache_mib=%.1f",
                     mx.get_active_memory() / 2**20, mx.get_cache_memory() / 2**20)
        except Exception as exc:
            log.warning("speech cache cleanup failed: %s", type(exc).__name__)

    def _load(self) -> None:
        from huggingface_hub import snapshot_download
        from mlx_audio.stt.utils import load_model as load_stt
        from mlx_audio.tts.utils import load_model as load_tts
        from opencc import OpenCC

        if self._voice is None:
            self._voice = VoiceReference.load_default()
        self._asr = load_stt(ASR_MODEL)
        self._tts = load_tts(snapshot_download(TTS_MODEL, revision=TTS_REVISION))
        self._to_traditional = OpenCC("s2tw")
        # Warm both up so the first real turn is fast.
        self._asr.generate(np.zeros(16_000, dtype=np.float32), language="Chinese")
        for _ in self._tts_stream("好。"):
            pass

    async def transcribe(self, pcm16: np.ndarray, hotwords: list[str] | None = None) -> str:
        audio = pcm16.astype(np.float32) / 32768.0
        return await asyncio.get_running_loop().run_in_executor(
            self._pool, self._transcribe_sync, audio, hotwords
        )

    def _transcribe_sync(self, audio: np.ndarray, hotwords: list[str] | None) -> str:
        # A Taiwan context steers borderline words to Taiwan usage without
        # per-call hotwords (2026-12-15: a clipped greeting came out as
        # 「中國電信」 plain, 「中華電信」 with this prompt).
        kwargs = {"language": "Chinese", "system_prompt": ASR_CONTEXT}
        if hotwords:
            kwargs["hotwords"] = hotwords
        result = self._asr.generate(audio, **kwargs)
        text = self._to_traditional.convert((getattr(result, "text", "") or "").strip())
        if is_prompt_echo(text):
            return ""
        return text

    async def speak(
        self,
        text: str,
        on_pcm: Callable[[bytes], None],
        cancel: threading.Event,
    ) -> SpeakResult:
        """只在本次發話的每一句都通過回驗後，才交給通話服務。"""
        return await asyncio.get_running_loop().run_in_executor(
            self._pool, self._speak_sync, text, on_pcm, cancel
        )

    def _speak_sync(self, text: str, on_pcm: Callable[[bytes], None], cancel: threading.Event) -> SpeakResult:
        result = SpeakResult()
        verified = []
        for sentence in split_sentences(text):
            if cancel.is_set():
                return result
            take = self._best_take(sentence, cancel)
            if cancel.is_set():
                return result
            if take is None:
                raise SpeechVerificationError()
            audio16, attempts = take
            result.seconds += len(audio16) / 16_000
            result.attempts += attempts
            verified.append(float_to_pcm16(audio16))
        if not verified:
            raise SpeechVerificationError()
        for pcm in verified:
            if not cancel.is_set():
                on_pcm(pcm)
        return result

    def _best_take(self, sentence: str, cancel: threading.Event):
        # 整句比對，涵蓋未預先列出的菜名、地址、數量與否定詞。
        expected = _normalize(sentence)
        if not expected:
            return None
        for attempt in range(1, MAX_TAKES + 1):
            if cancel.is_set():
                return None
            audio = self._render(sentence, directed=attempt == 1, cancel=cancel)
            if cancel.is_set():
                return None
            if audio is None or not len(audio):
                continue
            audio16 = resample_24k_to_16k(audio)
            if len(audio16) / 16_000 > max_seconds_for(sentence):
                continue
            heard = self._transcribe_sync(audio16, None)
            if _normalize(heard) == expected:
                return audio16, attempt
        return None

    def _render(self, text: str, directed: bool, cancel: threading.Event) -> np.ndarray | None:
        chunks = []
        for chunk in self._tts_stream(text, directed):
            if cancel.is_set():
                return None
            chunks.append(chunk)
        return np.concatenate(chunks) if chunks else None

    def _tts_stream(self, text: str, directed: bool = True):
        # About 12.5 codec tokens per second, ~3 characters per second, with
        # 2x headroom; Breeze can run away without a cap.
        max_tokens = max(60, int(len(text) / 3 * 12.5 * 2))
        direction = {"instruct": TTS_INSTRUCT, "cfg_scale": TTS_CFG} if directed else {}
        for result in self._tts.generate(
            text=text,
            ref_audio=self._voice.audio_path,
            ref_text=self._voice.text,
            **direction,
            temperature=0.7,
            max_tokens=max_tokens,
            stream=True,
            streaming_interval=0.6,
        ):
            yield np.asarray(result.audio, dtype=np.float32)
