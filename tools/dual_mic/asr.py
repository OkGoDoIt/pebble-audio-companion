"""Offline speech recognition for scoring: nothing leaves this computer.

Parakeet TDT 0.6B v3 through transformers, the model family the app runs on the phone, with the same
levelling the app applies first. Give it 16 kHz int16 clips; get back text.
"""
import glob
import math
import os

import numpy as np
from scipy.signal import lfilter

os.environ.setdefault("HF_HUB_OFFLINE", "1")
MODEL = "models--nvidia--parakeet-tdt-0.6b-v3"
_loaded = None

# The app's VoiceNoteLevel: 80 Hz high-pass, loudest tenth of frames to -22 dBFS, at most +30 dB, limiter
_w = 2 * math.pi * 80 / 16000
_a, _c = math.sin(_w) / math.sqrt(2), math.cos(_w)
_B = np.array([(1 + _c) / 2, -(1 + _c), (1 + _c) / 2]) / (1 + _a)
_A = np.array([1, -2 * _c / (1 + _a), (1 - _a) / (1 + _a)])


def level(pcm, target=-22.0, most=30.0):
    y = lfilter(_B, _A, np.asarray(pcm, dtype=np.float64))
    frames = y[: len(y) // 320 * 320].reshape(-1, 320)
    loud = np.percentile(10 * np.log10((frames**2).mean(1) + 1e-9) - 20 * math.log10(32768), 90)
    y = y * 10 ** (np.clip(target - loud, 0, most) / 20)
    ceiling, block = 10 ** (-3 / 20) * 32767, 80
    if np.abs(y).max() > ceiling:
        padded = np.pad(np.abs(y), (0, -len(y) % block)).reshape(-1, block).max(1)
        want = np.minimum(1, ceiling / np.maximum(padded, 1))
        release, envelope = math.exp(-block / 800), 1.0
        for i, gain in enumerate(want):
            envelope = want[i] = min(gain, 1 - (1 - envelope) * release)
        y = y * np.repeat(want, block)[: len(y)]
    return (np.clip(y, -32768, 32767) / 32768).astype(np.float32)


def _load():
    global _loaded
    if _loaded is None:
        import torch
        import transformers

        transformers.logging.set_verbosity_error()
        found = glob.glob(os.path.expanduser(f"~/.cache/huggingface/hub/{MODEL}/snapshots/*"))
        if not found:
            raise SystemExit("Parakeet v3 is not in the Hugging Face cache; download it first")
        device = "mps" if torch.backends.mps.is_available() else "cpu"
        processor = transformers.AutoProcessor.from_pretrained(found[0])
        model = transformers.ParakeetForTDT.from_pretrained(found[0], dtype=torch.float32)
        _loaded = processor, model.eval().to(device), device
    return _loaded


def transcribe(clips, batch=24):
    import torch

    processor, model, device = _load()
    waves = [level(c) for c in clips]
    order = sorted(range(len(waves)), key=lambda i: len(waves[i]))
    out = [""] * len(waves)
    for start in range(0, len(order), batch):
        chosen = order[start : start + batch]
        with torch.inference_mode():
            inputs = processor([waves[i] for i in chosen], sampling_rate=16000, return_tensors="pt").to(device)
            made = model.generate(**inputs)
            made = made.sequences if hasattr(made, "sequences") else made
        for i, text in zip(chosen, processor.batch_decode(made, skip_special_tokens=True)):
            out[i] = text
    return out
