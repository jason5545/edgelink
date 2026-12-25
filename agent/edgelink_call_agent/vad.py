"""Energy-based utterance segmenter for 16 kHz telephone downlink audio.

The downlink carries only the far end (VOICE_DOWNLINK), so the agent's own
speech never shows up here and no echo handling is needed.
"""

from __future__ import annotations

from dataclasses import dataclass, field

import numpy as np

SAMPLE_RATE = 16_000
FRAME_SAMPLES = 320  # 20 ms


@dataclass
class VadConfig:
    start_frames: int = 3          # 60 ms of speech opens an utterance
    end_silence_ms: int = 400      # 先交給辨識，發話前另檢查停頓
    reply_silence_ms: int = 800
    preroll_ms: int = 600         # 300 ms clipped the first syllable often enough to flip words
    max_utterance_ms: int = 20_000
    min_speech_ms: int = 60       # 保留「不」、「三」等短更正
    margin_db: float = 12.0        # above the tracked noise floor
    absolute_floor_db: float = -50.0


@dataclass
class Segmenter:
    config: VadConfig = field(default_factory=VadConfig)
    noise_db: float = -60.0
    _pending: np.ndarray = field(default_factory=lambda: np.zeros(0, dtype=np.int16))
    _preroll: list[np.ndarray] = field(default_factory=list)
    _utterance: list[np.ndarray] = field(default_factory=list)
    _in_speech: bool = False
    _speech_run: int = 0
    _silence_run: int = 0
    _speech_frames: int = 0
    revision: int = 0
    quiet_ms: int = 0

    @property
    def reply_ready(self) -> bool:
        return (not self._in_speech and not self._speech_run
                and (self.revision == 0 or self.quiet_ms >= self.config.reply_silence_ms))

    @property
    def in_speech(self) -> bool:
        return self._in_speech

    def reset(self) -> None:
        self._pending = np.zeros(0, dtype=np.int16)
        self._preroll.clear()
        self._utterance.clear()
        self._in_speech = False
        self._speech_run = self._silence_run = self._speech_frames = 0
        self.quiet_ms = self.revision = 0
        self.noise_db = -60.0

    def feed(self, pcm: bytes) -> list[np.ndarray]:
        """Returns finished utterances (int16 arrays)."""
        samples = np.frombuffer(pcm, dtype="<i2")
        data = np.concatenate([self._pending, samples])
        whole = len(data) // FRAME_SAMPLES * FRAME_SAMPLES
        self._pending = data[whole:].copy()
        done: list[np.ndarray] = []
        for start in range(0, whole, FRAME_SAMPLES):
            utterance = self._frame(data[start:start + FRAME_SAMPLES])
            if utterance is not None:
                done.append(utterance)
        return done

    def flush(self) -> np.ndarray | None:
        """Closes an open utterance (call ended)."""
        if not self._in_speech:
            return None
        return self._close()

    def _frame(self, frame: np.ndarray) -> np.ndarray | None:
        cfg = self.config
        rms = float(np.sqrt(np.mean((frame.astype(np.float32) / 32768.0) ** 2)) + 1e-9)
        db = 20.0 * np.log10(rms)
        speech = db > max(self.noise_db + cfg.margin_db, cfg.absolute_floor_db)
        self.quiet_ms = 0 if speech else self.quiet_ms + 20
        if not speech:
            # Track the floor quickly downward, slowly upward.
            rate = 0.2 if db < self.noise_db else 0.01
            self.noise_db += (db - self.noise_db) * rate
        preroll_frames = cfg.preroll_ms // 20
        if not self._in_speech:
            self._preroll.append(frame)
            if len(self._preroll) > preroll_frames:
                self._preroll.pop(0)
            self._speech_run = self._speech_run + 1 if speech else 0
            if self._speech_run >= cfg.start_frames:
                self._in_speech = True
                self.revision += 1
                self._utterance = list(self._preroll)
                self._preroll = []
                self._speech_frames = self._speech_run
                self._silence_run = 0
            return None
        self._utterance.append(frame)
        if speech:
            self._speech_frames += 1
            self._silence_run = 0
        else:
            self._silence_run += 1
        length_ms = len(self._utterance) * 20
        if self._silence_run * 20 >= cfg.end_silence_ms or length_ms >= cfg.max_utterance_ms:
            return self._close()
        return None

    def _close(self) -> np.ndarray | None:
        utterance = np.concatenate(self._utterance) if self._utterance else None
        speech_ms = self._speech_frames * 20
        self._utterance = []
        self._in_speech = False
        self._speech_run = self._silence_run = self._speech_frames = 0
        if utterance is None or speech_ms < self.config.min_speech_ms:
            return None
        return utterance
