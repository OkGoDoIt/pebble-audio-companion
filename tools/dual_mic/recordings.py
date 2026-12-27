"""Everyday recordings with both microphones, out of the app's own files, as two-channel WAV.

    python recordings.py SEGMENTS                       # how much of each has the second microphone
    python recordings.py SEGMENTS --out FOLDER [--from 2026-12-28] [--to 2026-12-30] [--id ID ...]

SEGMENTS is the app's `segments` folder, from a phone backup or copied off the phone. Channel 1 is
the recording (the lower right microphone), channel 2 the upper left one, silent wherever the watch
recorded only the first. Position in the file is position in the recording, as the transcript has it.
They hold people's voices: keep them on this computer and never commit them.
"""
import argparse
import datetime
import json
import struct
import wave
from pathlib import Path

import numpy as np

RECORD = struct.Struct("<IQH")
NARROWBAND_BITS = (0, 43, 119, 160, 220, 300, 364, 492, 79)
WIDEBAND_BITS = (4, 36, 112, 192, 352)


def _frame_bytes(entry):
    """How long the wideband Speex frame `entry` starts with is (spec section 5.1); 0 if it is not one."""
    total, bits = len(entry) * 8, int.from_bytes(entry, "big")
    field = lambda at, n: bits >> (total - at - n) & ((1 << n) - 1) if at + n <= total else -1
    narrow = field(0, 5)
    if not 1 <= narrow <= 8:
        return 0
    wide = field(NARROWBAND_BITS[narrow], 4)
    if not 8 <= wide <= 12:
        return 0
    length = (NARROWBAND_BITS[narrow] + WIDEBAND_BITS[wide - 8] + 7) // 8
    return length if length <= len(entry) else 0


def split(entry):
    """The first microphone's frame and the second's, which is empty when there is only one."""
    first = _frame_bytes(entry)
    rest = entry[first:]
    return (entry[:first], rest) if first and rest and _frame_bytes(rest) == len(rest) else (entry, b"")


def read(log):
    """A recording's frames in order, as (first, second) pairs."""
    data, at, frames = Path(log).read_bytes(), 0, []
    while at + RECORD.size <= len(data):
        sequence, _, length = RECORD.unpack_from(data, at)
        at += RECORD.size
        if length > 200 or at + length > len(data):
            break
        frames.append((sequence, data[at : at + length]))
        at += length
    return [split(entry) for _, entry in sorted(frames, key=lambda f: f[0])]


def write(pairs, path):
    import speex_lab

    both = np.stack([speex_lab.decode([p[k] for p in pairs]) for k in (0, 1)], axis=1)
    with wave.open(str(path), "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(16000)
        w.writeframes(both.astype("<i2").tobytes())


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("segments", type=Path)
    p.add_argument("--out", type=Path)
    p.add_argument("--from", dest="first", default="")
    p.add_argument("--to", dest="last", default="9999")
    p.add_argument("--id", nargs="*")
    a = p.parse_args()
    if a.out:
        a.out.mkdir(parents=True, exist_ok=True)
    totals = np.zeros(2)
    for log in sorted(a.segments.glob("*.spxlog")):
        name = log.stem
        note = log.with_name(name + ".meta.json")
        if (a.id and name not in a.id) or not note.exists():
            continue
        meta = json.loads(note.read_text())
        when = datetime.datetime.fromtimestamp(meta["receivedAtMs"] / 1000)
        if not a.first <= when.date().isoformat() <= a.last:
            continue
        pairs = read(log)
        second = sum(1 for p in pairs if p[1])
        if not second:
            continue
        totals += (len(pairs), second)
        # Each model has its microphones in other places, so what fits one may not fit the other.
        watch = (meta.get("capturedBy") or {}).get("hardware") or "unknown watch"
        print(f"{when:%Y-%m-%d %H:%M}  {name}  {watch}  {len(pairs) / 50:7.0f} s, both microphones {second / len(pairs):4.0%}")
        if a.out:
            write(pairs, a.out / f"{name}.wav")
    print(f"{totals[0] / 180000:.1f} hours, {totals[1] / 180000:.1f} of them with both microphones")


if __name__ == "__main__":
    main()
