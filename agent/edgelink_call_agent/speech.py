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

import concurrent.futures
import os
import threading
from dataclasses import dataclass
from typing import Callable

import numpy as np
from scipy.signal import resample_poly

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
ACCEPT_CER = 0.2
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


def _normalize(text: str) -> str:
    return "".join(ch for ch in text if ch not in _PUNCT).translate(_FOLD).lower()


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
    return 0.5 * len(_normalize(text)) + 1.2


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
    def __init__(self, voice: VoiceReference) -> None:
        self._voice = voice
        self._pool = concurrent.futures.ThreadPoolExecutor(max_workers=1, thread_name_prefix="mlx")
        self._asr = None
        self._tts = None
        self._to_traditional = None

    def load(self) -> None:
        self._pool.submit(self._load).result()

    def _load(self) -> None:
        from huggingface_hub import snapshot_download
        from mlx_audio.stt.utils import load_model as load_stt
        from mlx_audio.tts.utils import load_model as load_tts
        from opencc import OpenCC

        self._asr = load_stt(ASR_MODEL)
        self._tts = load_tts(snapshot_download(TTS_MODEL, revision=TTS_REVISION))
        self._to_traditional = OpenCC("s2tw")
        # Warm both up so the first real turn is fast.
        self._asr.generate(np.zeros(16_000, dtype=np.float32), language="Chinese")
        for _ in self._tts_stream("好。"):
            pass

    async def transcribe(self, pcm16: np.ndarray, hotwords: list[str] | None = None) -> str:
        import asyncio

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
        """Synthesizes `text` sentence by sentence, checks each take with ASR,
        and pushes accepted 16 kHz PCM to `on_pcm` as soon as it passes, so
        later sentences render while earlier ones play."""
        import asyncio

        return await asyncio.get_running_loop().run_in_executor(
            self._pool, self._speak_sync, text, on_pcm, cancel
        )

    def _speak_sync(self, text: str, on_pcm: Callable[[bytes], None], cancel: threading.Event) -> SpeakResult:
        result = SpeakResult()
        for sentence in split_sentences(text):
            if cancel.is_set():
                break
            take = self._best_take(sentence, cancel)
            if take is None:
                continue
            audio16, cer, attempts = take
            result.seconds += len(audio16) / 16_000
            result.attempts += attempts
            result.worst_cer = max(result.worst_cer, cer)
            on_pcm(float_to_pcm16(audio16))
        return result

    def _best_take(self, sentence: str, cancel: threading.Event):
        """Breeze clone takes are unreliable, especially on short phrases
        (2026-12-15: 「查詢帳單」 ran to the token cap in 3/3 seeds). Render up
        to MAX_TAKES, keep the first whose ASR matches, else the closest."""
        best = None
        for attempt in range(1, MAX_TAKES + 1):
            if cancel.is_set():
                return None
            # First take: clarity instruction. Retries: pure clone, which
            # passed 14/15 short-phrase checks at ~0.9 s a take (vs ~1.4 s).
            audio = self._render(sentence, directed=attempt == 1)
            audio16 = resample_24k_to_16k(audio)
            heard = self._transcribe_sync(audio16, None)
            cer = char_error_rate(sentence, heard)
            plausible = len(audio16) / 16_000 <= max_seconds_for(sentence)
            if plausible and cer <= ACCEPT_CER:
                return audio16, cer, attempt
            if plausible and (best is None or cer < best[1]):
                best = (audio16, cer, attempt)
        return best

    def _render(self, text: str, directed: bool = True) -> np.ndarray:
        return np.concatenate(list(self._tts_stream(text, directed)))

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
