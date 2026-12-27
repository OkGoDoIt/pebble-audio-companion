"""Look over test recordings before trusting any comparison made from them.

    python check.py FOLDER            every clip: levels, clipping, delay and likeness of the two mics
    python check.py CLIP.wav --taps   which microphone is which, from "Find the microphones"

FOLDER holds the .wav and .json pairs the app saves. Says plainly when something looks wrong.
"""
import argparse
import json
import wave
from pathlib import Path

import numpy as np
from scipy.signal import butter, coherence, sosfiltfilt

import fuse

FS = 16000
START_POP = FS // 10  # the microphones power up with a full-scale pop, about 30 ms long


def read(path):
    """A clip's two channels, without the pop it opens with: louder than any voice, it decides the delay by itself."""
    with wave.open(str(path)) as w:
        if (w.getnchannels(), w.getsampwidth(), w.getframerate()) != (2, 2, FS):
            raise SystemExit(f"{path} is not a 16 kHz two-microphone clip")
        return np.frombuffer(w.readframes(w.getnframes()), "<i2").reshape(-1, 2)[START_POP:]


def dbfs(x, percent):
    frames = x[: len(x) // 320 * 320].reshape(-1, 320).astype(np.float64)
    return np.percentile(10 * np.log10((frames**2).mean(1) + 1e-3), percent) - 20 * np.log10(32768)


def describe(pcm):
    x = pcm.astype(np.float64)
    spec = fuse._spec(x)
    mask = fuse.speech_mask(spec)
    freqs, alike = coherence(x[:, 0], x[:, 1], FS, nperseg=512)
    band = lambda low, high: float(alike[(freqs >= low) & (freqs < high)].mean())
    return dict(
        seconds=len(pcm) / FS,
        loud=[dbfs(pcm[:, c], 90) for c in range(2)],
        quiet=[dbfs(pcm[:, c], 10) for c in range(2)],
        clipped=int((np.abs(pcm.astype(int)) >= 32767).sum()),
        lag=float(fuse.gcc_lag(spec, mask)),
        alike=[band(200, 1000), band(1000, 3000), band(3000, 7000)],
    )


def problems(d):
    found = []
    if min(d["loud"]) < -85:
        found.append("a microphone heard almost nothing")
    if abs(d["loud"][0] - d["loud"][1]) > 10:
        found.append("one microphone is much quieter: covered, or not working")
    if abs(d["lag"]) > 2.2:
        found.append("the delay is longer than the watch is wide: channels may have slipped")
    if d["alike"][0] < 0.1:
        found.append("the microphones have almost nothing in common")
    if d["alike"][2] > 0.98:
        found.append("the two channels are nearly the same signal: this may be one microphone twice")
    if d["clipped"]:
        found.append(f"{d['clipped']} samples clipped")
    return found


def taps(pcm):
    """Knocks on the case, and which microphone each was louder on."""
    x = sosfiltfilt(butter(2, 300, "high", fs=FS, output="sos"), pcm.astype(np.float64), axis=0)
    energy = np.convolve((x**2).sum(1), np.ones(160) / 160, "same")
    limit = max(np.median(energy) * 100, energy.max() / 50)
    found, at = [], 0
    while at < len(energy):
        if energy[at] > limit:
            window = x[max(0, at - 160) : at + 800]
            peak = np.abs(window).max(0)
            found.append(((at + START_POP) / FS, 20 * np.log10((peak[0] + 1) / (peak[1] + 1))))
            at += int(0.25 * FS)
        at += 1
    return found


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("path")
    parser.add_argument("--taps", action="store_true")
    args = parser.parse_args()
    path = Path(args.path)
    if args.taps:
        knocks = taps(read(path))
        for second, louder in knocks:
            print(f"{second:5.1f} s  microphone {0 if louder > 0 else 1} louder by {abs(louder):4.1f} dB")
        if len(knocks) >= 6:
            # Upper left first, then lower right, with the longest wait between them
            waits = np.diff([k[0] for k in knocks])
            split = int(np.argmax(waits)) + 1
            first, second = (np.mean([k[1] for k in part]) for part in (knocks[:split], knocks[split:]))
            if abs(first - second) > 3:
                print(f"\nThe upper left port is microphone {0 if first > second else 1}.")
                return
        print("\nNot clear enough to tell. Record it again and tap harder, close to each opening.")
        return
    for clip in sorted(path.glob("*.wav")) if path.is_dir() else [path]:
        d = describe(read(clip))
        note = clip.with_suffix(".json")
        info = json.loads(note.read_text()) if note.exists() else {}
        warn = problems(d) + [f"{k}: {info[k]}" for k in ("dropped_ms", "overruns") if info.get(k)]
        warn += ["the copy did not match the watch's"] if info.get("crc_ok") is False else []
        print(
            f"{clip.stem}: {d['seconds']:.0f} s, speech {d['loud'][0]:.0f} / {d['loud'][1]:.0f} dBFS, "
            f"background {d['quiet'][0]:.0f} / {d['quiet'][1]:.0f}, delay {d['lag']:+.2f} samples, "
            f"alike {d['alike'][0]:.2f} {d['alike'][1]:.2f} {d['alike'][2]:.2f}"
            + "".join(f"\n    CHECK: {w}" for w in warn)
        )


if __name__ == "__main__":
    main()
