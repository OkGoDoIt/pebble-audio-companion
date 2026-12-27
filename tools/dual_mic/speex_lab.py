"""Puts audio through the watch's own Speex: `round_trip(samples)`, and `decode(frames)`.

Builds a small library from a PebbleOS checkout the first time (PEBBLEOS_DIR, or the checkout beside
this repository), into the build directory next to this file.
"""
import ctypes
import os
import re
import subprocess
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
FRAME = 320
WATCH_BIT_RATE = 9800
WATCH_GAIN = 3


def _pebbleos():
    named = os.environ.get("PEBBLEOS_DIR")
    for path in [Path(named)] if named else [p / "PebbleOS" for p in HERE.parents]:
        if (path / "third_party/speex/speex/libspeex").is_dir():
            return path
    raise SystemExit("Set PEBBLEOS_DIR to a PebbleOS checkout with its Speex submodule")


def _library():
    lib = HERE / "build" / "libspeex_lab.dylib"
    source = HERE / "speex_lab.c"
    if not lib.exists() or lib.stat().st_mtime < source.stat().st_mtime:
        root = _pebbleos() / "third_party/speex"
        listed = re.findall(r"^  (speex/libspeex/\S+\.c)$", (root / "CMakeLists.txt").read_text(), re.M)
        defines = "HAVE_CONFIG_H OS_SUPPORT_CUSTOM FIXED_POINT DISABLE_FLOAT_API DISABLE_VBR DISABLE_WARNINGS"
        lib.parent.mkdir(exist_ok=True)
        subprocess.run(
            ["cc", "-O2", "-fPIC", "-shared", "-w", "-o", str(lib)]
            + [f"-D{d}" for d in defines.split()]
            # Pointers are wider here than on the watch, so its stacks are too small
            + ["-DDISABLE_NOTIFICATIONS", "-DNB_ENC_STACK=20000", "-DNB_DEC_STACK=(6000*sizeof(spx_sig_t))"]
            + [f"-I{p}" for p in (HERE / "speex_shim", root, root / "speex/include", root / "speex/libspeex")]
            + [str(root / f) for f in listed]
            + [str(source)],
            check=True,
        )
    return ctypes.CDLL(str(lib))


_lib = None


def round_trip(samples, bit_rate=WATCH_BIT_RATE, gain=WATCH_GAIN):
    """What the phone gets back for raw microphone samples: whole frames, `gain` times louder."""
    global _lib
    if _lib is None:
        _lib = _library()
    pcm = np.clip(np.round(samples), -32768, 32767).astype(np.int16)
    frames = len(pcm) // FRAME
    pcm = np.ascontiguousarray(pcm[: frames * FRAME])
    out = np.zeros(frames * FRAME, np.int16)
    pointer = lambda a: a.ctypes.data_as(ctypes.POINTER(ctypes.c_int16))
    if _lib.lab_round_trip(pointer(pcm), frames, bit_rate, gain, pointer(out)) < 0:
        raise RuntimeError("Speex could not decode its own frame")
    return out


def decode(frames):
    """One microphone's stored Speex frames as samples; an empty frame is 20 ms of silence."""
    global _lib
    if _lib is None:
        _lib = _library()
    lengths = np.array([len(f) for f in frames], np.int32)
    out = np.zeros(len(frames) * FRAME, np.int16)
    done = _lib.lab_decode(
        b"".join(frames), lengths.ctypes.data_as(ctypes.POINTER(ctypes.c_int32)), len(frames),
        out.ctypes.data_as(ctypes.POINTER(ctypes.c_int16)))
    if done < 0:
        raise RuntimeError("a stored frame is not Speex")
    return out


def boosted(samples, gain=WATCH_GAIN):
    """The same samples without the codec, at the level the codec would have had."""
    whole = len(samples) // FRAME * FRAME
    return np.clip(np.round(np.asarray(samples[:whole]) * gain), -32768, 32767).astype(np.int16)
