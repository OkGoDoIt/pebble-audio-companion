"""Pretend two-microphone recordings, to check the tools and to study the codec before real ones exist.

    python simulate.py OUT.pkl --speech LibriSpeech/test-other --noise NOISE_DIR [--clips 40]

The microphones are where the watch's case has them. Rooms, noise, levels and the watch's angle are
drawn at random. WHAT IT LEAVES OUT: the wrist and the case standing between a talker and a microphone,
sleeves as they really are, wind, and mismatch between the two microphones. Results from it say how
the methods behave, not how much a watch would gain.
"""
import argparse
import glob
import os
import pickle
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import numpy as np
import soundfile as sf
from scipy.signal import butter, fftconvolve, sosfilt

FS = 16000
C = 343.0
# Metres from the middle of the watch: right, up, towards the glass (from the published case CAD)
MICS = np.array([[-0.0152, 0.0140, -0.008], [0.0153, -0.0131, -0.008]])
SPACING = float(np.linalg.norm(MICS[0] - MICS[1]))
CONDITIONS = ("quiet", "noisy", "talkers", "moving", "distant")
SPEECH_DBFS = -56.5  # loudest tenth of 20 ms frames, before the watch's 3x gain, as measured
SELF_NOISE_DBFS = -87.0


def _rotation(rng):
    q = rng.normal(size=4)
    w, x, y, z = q / np.linalg.norm(q)
    return np.array(
        [
            [1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)],
            [2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)],
            [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)],
        ]
    )


def _direction(rng):
    v = rng.normal(size=3)
    return v / np.linalg.norm(v)


def room_response(room, source, mics, rt60, rng):
    """Both microphones' impulse responses: early echoes by mirror images, then a diffuse tail."""
    absorb = min(0.9, 0.161 * room.prod() / (rt60 * 2 * (room[0] * room[1] + room[1] * room[2] + room[0] * room[2])))
    bounce = np.sqrt(1 - absorb)
    early = int(0.05 * FS)
    direct = np.linalg.norm(source - mics.mean(0)) / C * FS
    count = np.ceil((0.05 + direct / FS) * C / (2 * room)).astype(int) + 1
    grid = np.stack(np.meshgrid(*[np.arange(-n, n + 1) for n in count], indexing="ij"), -1).reshape(-1, 3)
    out = np.zeros((int(rt60 * FS) + early + int(direct) + 64, 2))
    taps = np.arange(-15, 17)
    for flip in np.ndindex(2, 2, 2):
        flip = np.array(flip)
        images = (1 - 2 * flip) * source + 2 * grid * room
        hits = (np.abs(grid - flip) + np.abs(grid)).sum(1)
        for m in range(2):
            distance = np.linalg.norm(images - mics[m], axis=1)
            at = distance / C * FS
            use = at < direct + early
            whole = np.floor(at[use]).astype(int)
            where = whole[:, None] + taps + 16
            shape = np.sinc(taps - (at[use] - whole)[:, None]) * np.hanning(34)[1:-1]
            np.add.at(out[:, m], where, (bounce ** hits[use] / distance[use])[:, None] * shape)
    # Later echoes come from everywhere: as alike at the two microphones as a diffuse field is
    start = int(direct) + early + 16
    n = len(out) - start
    tail = diffuse_pair(rng.normal(size=n), rng.normal(size=n))
    level = np.sqrt((out[start - 400 : start] ** 2).mean()) or 1e-4
    out[start:] += tail * level * 10 ** (-3 * np.arange(n) / (rt60 * FS))[:, None]
    return out / np.abs(out).max()


def diffuse_pair(a, b):
    """Two independent noises made as alike as a diffuse field is at the microphones' spacing."""
    freqs = np.fft.rfftfreq(len(a), 1 / FS)
    alike = np.sinc(2 * freqs * SPACING / C)
    fa, fb = np.fft.rfft(a), np.fft.rfft(b)
    return np.stack([a, np.fft.irfft(alike * fa + np.sqrt(1 - alike**2) * fb, len(a))], -1)


def surrounding_noise(track, n, turn, rng, waves=24):
    """Real noise arriving from many directions at once, each with a stretch of its own."""
    size = n + 64
    freqs = np.fft.rfftfreq(size, 1 / FS)
    out = np.zeros((size, 2))
    for _ in range(waves):
        start = rng.integers(0, len(track) - size)
        spectrum = np.fft.rfft(track[start : start + size])
        delays = (MICS @ turn.T) @ _direction(rng) / C
        for m in range(2):
            out[:, m] += np.fft.irfft(spectrum * np.exp(-2j * np.pi * freqs * delays[m]), size)
    return out[32 : 32 + n]


def _rms(x):
    return np.sqrt((x**2).mean()) + 1e-12


def _speech_level(x):
    frames = x[: len(x) // 320 * 320].reshape(-1, 320)
    return np.percentile(10 * np.log10((frames**2).mean(1) + 1e-12), 90)


def make_clip(job):
    path, text, other, condition, noise_paths, seed = job
    rng = np.random.default_rng(seed)
    speech = np.pad(sf.read(path, dtype="float64")[0], (int(0.6 * FS), int(0.4 * FS)))
    n = len(speech)
    room = rng.uniform([3.5, 3.0, 2.4], [7.0, 5.5, 3.0])
    centre = room * rng.uniform(0.3, 0.7, 3)
    centre[2] = rng.uniform(0.7, 1.2)
    turn = _rotation(rng)
    rt60 = rng.uniform(0.45, 0.8) if condition == "distant" else rng.uniform(0.2, 0.5)
    distance = dict(quiet=0.4, noisy=0.4, talkers=0.8, moving=0.45, distant=2.6)[condition]

    def place(metres):
        for _ in range(100):
            spot = centre + _direction(rng) * metres * rng.uniform(0.8, 1.2)
            if ((spot > 0.2) & (spot < room - 0.2)).all():
                return spot
        return np.clip(spot, 0.2, room - 0.2)

    def hear(signal, spot, angle=turn):
        response = room_response(room, spot, centre + MICS @ angle.T, rt60, rng)
        return np.stack([fftconvolve(signal, response[:, m])[:n] for m in range(2)], -1)

    mouth = place(distance)
    x = hear(speech, mouth)
    if condition == "moving":
        # The arm turns: three angles, faded into each other over the clip
        parts = [x, hear(speech, mouth, _rotation(rng)), hear(speech, mouth, _rotation(rng))]
        fades = np.maximum(0, 1 - np.abs(np.linspace(0, 2, n)[:, None] - np.arange(3)))
        x = sum(p / _rms(p) * fades[:, i : i + 1] for i, p in enumerate(parts))
    x = x / _rms(x)

    track = sf.read(noise_paths[rng.integers(len(noise_paths))], dtype="float64")[0]
    snr = dict(quiet=(18, 25), noisy=(0, 8), talkers=(12, 18), moving=(8, 15), distant=(8, 15))[condition]
    noise = surrounding_noise(track, n, turn, rng)
    x = x + noise / _rms(noise) * 10 ** (-rng.uniform(*snr) / 20)
    if condition == "talkers":
        second = np.resize(sf.read(other, dtype="float64")[0], n)
        second = hear(second, place(1.8))
        x = x + second / _rms(second) * 10 ** (-rng.uniform(3, 9) / 20)
    if condition == "moving":
        # Cloth and skin on one port: muffled, with knocks and rubs the other barely has
        worse = rng.integers(2)
        muffled = sosfilt(butter(1, 1500, "low", fs=FS, output="sos"), x[:, worse])
        x[:, worse] = 0.35 * x[:, worse] + 0.65 * muffled
        rub = sosfilt(butter(2, [80, 1800], "band", fs=FS, output="sos"), rng.normal(size=(n, 2)), axis=0)
        gate = np.zeros(n)
        for _ in range(int(n / FS * 1.5)):
            at, width = rng.integers(0, n), int(rng.uniform(0.05, 0.3) * FS)
            gate[at : at + width] = np.hanning(width)[: len(gate[at : at + width])]
        rub = rub / _rms(rub) * gate[:, None]
        share = np.array([1.0, 0.2]) if worse == 0 else np.array([0.2, 1.0])
        x = x + rub * share * rng.uniform(0.7, 1.8)

    level = np.clip(rng.normal(SPEECH_DBFS, 5), -70, -47)
    x = x * 10 ** ((level - _speech_level(x.mean(1))) / 20)
    x = x + rng.normal(size=x.shape) * 10 ** (SELF_NOISE_DBFS / 20)
    return dict(
        id=f"{condition}-{Path(path).stem}",
        condition=condition,
        speaker=Path(path).stem.split("-")[0],
        reference=text,
        pcm=np.clip(np.round(x * 32768), -32768, 32767).astype(np.int16),
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("out")
    parser.add_argument("--speech", required=True)
    parser.add_argument("--noise", required=True)
    parser.add_argument("--clips", type=int, default=40, help="for each condition")
    parser.add_argument("--seed", type=int, default=1)
    args = parser.parse_args()
    texts = {}
    for path in glob.glob(f"{args.speech}/*/*/*.trans.txt"):
        for line in open(path):
            name, text = line.split(" ", 1)
            texts[name] = text.strip()
    rng = np.random.default_rng(args.seed)
    by_speaker = {}
    for path in sorted(glob.glob(f"{args.speech}/*/*/*.flac")):
        if 5 <= sf.info(path).duration <= 14:
            by_speaker.setdefault(Path(path).parts[-3], []).append(path)
    speakers = sorted(by_speaker)
    noise = sorted(glob.glob(f"{args.noise}/**/*.wav", recursive=True))
    jobs = []
    for i in range(args.clips):
        for k, condition in enumerate(CONDITIONS):
            who = speakers[(i * len(CONDITIONS) + k) % len(speakers)]
            path = by_speaker[who][rng.integers(len(by_speaker[who]))]
            rival = by_speaker[speakers[(speakers.index(who) + 7) % len(speakers)]]
            jobs.append((path, texts[Path(path).stem], rival[rng.integers(len(rival))], condition, noise, int(rng.integers(2**31))))
    with ProcessPoolExecutor(max_workers=max(1, (os.cpu_count() or 4) // 2)) as pool:
        clips = list(pool.map(make_clip, jobs, chunksize=4))
    with open(args.out, "wb") as out:
        pickle.dump(clips, out)
    minutes = sum(len(c["pcm"]) for c in clips) / FS / 60
    print(f"{len(clips)} clips, {minutes:.1f} min, {sum(len(c['reference'].split()) for c in clips)} words")


if __name__ == "__main__":
    main()
