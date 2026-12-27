"""python -m pytest tools/dual_mic -q   (or run the file). Known sounds in, known answers out."""
import sys
import wave
from pathlib import Path

import numpy as np
from scipy.signal import butter, sosfilt

sys.path.insert(0, str(Path(__file__).resolve().parent))
import check
import compare
import fuse
import recordings
import simulate
import speex_lab

FS = 16000


def _delayed(x, samples):
    freqs = np.fft.rfftfreq(len(x), 1 / FS)
    return np.fft.irfft(np.fft.rfft(x) * np.exp(-2j * np.pi * freqs * samples / FS), len(x))


def _talker(rng, seconds=8):
    """Speech-like: band-limited noise in syllables, with pauses."""
    n = seconds * FS
    x = sosfilt(butter(2, [200, 5000], "band", fs=FS, output="sos"), rng.normal(size=n))
    beat = np.clip(np.sin(2 * np.pi * 3 * np.arange(n) / FS), 0, 1) ** 0.5
    pause = (np.arange(n) // (FS // 2) % 4 != 3).astype(float)
    x = x * beat * pause
    return x / x.std()


def _clean_share_db(y, clean, taps=48):
    """How far everything that is not the talker lies below the talker, whatever short filter or
    fraction of a sample the talker went through."""
    n = len(y)
    size = 2 * n
    fy, fc = np.fft.rfft(y, size), np.fft.rfft(clean, size)
    auto = np.fft.irfft(fc * fc.conj(), size)
    cross = np.roll(np.fft.irfft(fy * fc.conj(), size), taps // 2)[:taps]
    matrix = auto[np.abs(np.subtract.outer(np.arange(taps), np.arange(taps)))]
    filt = np.linalg.solve(matrix + 1e-6 * auto[0] * np.eye(taps), cross)
    part = np.roll(np.convolve(clean, filt)[:n], -(taps // 2))
    y, part = y[2000:-2000], part[2000:-2000]
    return 10 * np.log10((part @ part) / ((y - part) @ (y - part)))


def _scene(kind, delay=1.5):
    rng = np.random.default_rng(5)
    s = _talker(rng)
    speech = np.stack([_delayed(s, -delay / 2), _delayed(s, delay / 2)], -1)
    if kind == "separate":  # each microphone's own noise: rubbing, hiss
        noise = rng.normal(size=speech.shape)
    elif kind == "diffuse":
        noise = simulate.diffuse_pair(rng.normal(size=len(s)), rng.normal(size=len(s)))
    else:  # a steady sound from the other side
        hum = rng.normal(size=len(s))
        noise = np.stack([_delayed(hum, 0.8), _delayed(hum, -0.8)], -1)
    noise = noise / noise.std()
    return s, 300 * speech, 300 * 10 ** (-5 / 20) * noise


def test_delay_is_found_with_its_sign():
    for delay in (-1.7, 0.0, 1.2):
        _, speech, noise = _scene("diffuse", delay)
        spec = fuse._spec(speech + noise)
        assert abs(fuse.gcc_lag(spec, fuse.speech_mask(spec)) - delay) < 0.25


def _saved(folder, pair):
    pair = pair.copy()
    pair[:480] = 32000 * np.exp(-np.arange(480) / 120)[:, None]  # the pop reaches both microphones at once
    with wave.open(str(folder / "clip.wav"), "wb") as w:
        w.setparams((2, 2, FS, 0, "NONE", ""))
        w.writeframes(np.round(pair).clip(-32768, 32767).astype("<i2").tobytes())
    return check.read(folder / "clip.wav")


def test_the_pop_a_clip_opens_with_is_left_out(tmp_path):
    rng = np.random.default_rng(5)
    voice = _talker(rng) * 300
    hiss = rng.standard_normal((len(voice), 2)) * 3
    heard = _saved(tmp_path, np.stack([voice, _delayed(voice, 1.5)], -1) + hiss)
    assert np.abs(heard).max() < 10000
    assert abs(check.describe(heard)["lag"] - 1.5) < 0.2

    knocks = hiss.copy()
    for at, louder in ((2 * FS, 0), (4 * FS, 1)):
        knock = rng.standard_normal(320) * np.exp(-np.arange(320) / 60) * 2000
        knocks[at : at + 320] += knock[:, None] * np.where(np.arange(2) == louder, 1, 0.3)
    found = check.taps(_saved(tmp_path, knocks))
    assert [round(at) for at, _ in found] == [2, 4]
    assert found[0][1] > 5 and found[1][1] < -5


def test_combining_two_microphones_beats_either():
    gain = {}
    for kind in ("separate", "diffuse", "direction"):
        s, speech, noise = _scene(kind)
        for name in fuse.METHODS:
            gain[kind, name] = _clean_share_db(fuse.fuse(name, speech + noise), s)
    alone = {k: max(gain[k, "mic0"], gain[k, "mic1"]) for k in ("separate", "diffuse", "direction")}
    # Two independent noises average down by 3 dB
    assert gain["separate", "das"] > alone["separate"] + 2.0
    # A sound from one other direction is what a beamformer is for
    assert gain["direction", "mvdr"] > alone["direction"] + 6
    assert gain["direction", "mvdr_online"] > alone["direction"] + 3
    for kind in alone:
        assert gain[kind, "mvdr"] > alone[kind] + 1.5, kind
    return gain


def test_a_covered_microphone_is_left_out():
    s, speech, noise = _scene("separate")
    speech[:, 0] *= 0.1
    mixed = speech + noise
    clear = _clean_share_db(fuse.fuse("mic1", mixed), s)
    for name in ("segment_best", "band_weighted", "mvdr"):
        assert _clean_share_db(fuse.fuse(name, mixed), s) > clear - 1.0, name
    assert _clean_share_db(fuse.fuse("average", mixed), s) < clear - 1.0


def test_no_method_looks_at_which_microphone_is_first():
    _, speech, noise = _scene("diffuse")
    mixed = speech + noise
    for name in fuse.METHODS:
        if name in ("mic0", "mic1"):
            continue
        a, b = fuse.fuse(name, mixed), fuse.fuse(name, mixed[:, ::-1])
        assert np.corrcoef(a, b)[0, 1] > 0.97, name


def test_the_watch_codec_keeps_length_and_level():
    _, speech, _ = _scene("diffuse")
    coded = speex_lab.round_trip(speech[:, 0])
    plain = speex_lab.boosted(speech[:, 0])
    assert len(coded) == len(plain)
    assert 0.5 < coded.std() / plain.std() < 1.5


def test_a_stored_recording_comes_back_as_two_channels(tmp_path):
    fixtures = Path(recordings.__file__).resolve().parents[2] / "spec/fixtures"
    sent = (fixtures / "stream_data_second_mic.bin").read_bytes()[20:]
    entries = [sent[2:86], sent[88:130]]
    assert [tuple(map(len, recordings.split(e))) for e in entries] == [(42, 42), (42, 0)]
    # Out of order on disk, as a refilled gap is, and cut short at the end
    log = b"".join(recordings.RECORD.pack(n, n * 320, len(entries[n])) + entries[n] for n in (1, 0))
    (tmp_path / "a.spxlog").write_bytes(log + log[:30])
    pairs = recordings.read(tmp_path / "a.spxlog")
    assert pairs == [recordings.split(e) for e in entries]
    recordings.write(pairs, tmp_path / "a.wav")
    with wave.open(str(tmp_path / "a.wav")) as w:
        assert (w.getnchannels(), w.getnframes()) == (2, 640)
        assert not np.frombuffer(w.readframes(640), "<i2").reshape(-1, 2)[320:, 1].any()


def test_voting_keeps_what_most_transcripts_say():
    texts = ["we met dana at the store", "we met dana at a store today", "he met dana at the store today"]
    assert compare.vote([t.split() for t in texts]) == "we met dana at the store today".split()
    assert compare.vote([["one"], ["two"]]) == ["one"]


if __name__ == "__main__":
    for (kind, name), db in test_combining_two_microphones_beats_either().items():
        print(f"{kind:10s} {name:15s} {db:6.1f} dB")
