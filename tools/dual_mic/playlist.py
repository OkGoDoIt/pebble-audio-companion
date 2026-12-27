"""Speech with known words to play from a loudspeaker near the watch, and finding it in the clips.

    python playlist.py make LibriSpeech/test-other playlist.wav [--minutes 20]
    python playlist.py find playlist.wav CLIPS OUT.pkl

`make` writes the sound to play and playlist.json, which says when each sentence is. `find` lines each
"Speaker playback" clip up with it by ear, cuts out the sentences that fell whole inside the clip, and
writes them for compare.py. Use public recordings only: LibriSpeech is readings of old books.
"""
import argparse
import glob
import json
import pickle
from pathlib import Path

import numpy as np
from scipy.signal import resample_poly

FS = 16000
RATE = 200  # envelope samples a second


def make(speech, out, minutes, seed=3):
    import soundfile as sf

    texts = {}
    for path in glob.glob(f"{speech}/*/*/*.trans.txt"):
        for line in open(path):
            name, text = line.split(" ", 1)
            texts[name] = text.strip()
    paths = [p for p in sorted(glob.glob(f"{speech}/*/*/*.flac")) if 3 <= sf.info(p).duration <= 11]
    np.random.default_rng(seed).shuffle(paths)
    sound, notes, at = [np.zeros(FS)], [], FS
    for path in paths:
        if at > minutes * 60 * FS:
            break
        x = sf.read(path, dtype="float32")[0]
        x = x * (0.06 / (np.sqrt((x**2).mean()) + 1e-9))
        notes.append(dict(id=Path(path).stem, start=at, end=at + len(x), text=texts[Path(path).stem]))
        gap = np.zeros(int(0.7 * FS))
        sound += [np.clip(x, -0.99, 0.99), gap]
        at += len(x) + len(gap)
    sf.write(out, np.concatenate(sound), FS)
    Path(out).with_suffix(".json").write_text(json.dumps(notes))
    print(f"{len(notes)} sentences, {sum(len(n['text'].split()) for n in notes)} words, {at / FS / 60:.1f} min")


def _shape(x):
    """How loud it is over time, in a few bands: survives a loudspeaker and a room."""
    from scipy.signal import butter, sosfilt

    out = []
    for low, high in ((300, 800), (800, 2000), (2000, 5000)):
        band = np.abs(sosfilt(butter(2, [low, high], "band", fs=FS, output="sos"), x))
        env = np.log(resample_poly(band, 1, FS // RATE).clip(0) + 1e-4 * band.max() + 1e-9)
        out.append((env - env.mean()) / (env.std() + 1e-9))
    return np.stack(out)


def locate(clip, playlist_shape):
    """(sample in the playlist the clip starts at, how clearly it stands out)"""
    small = _shape(clip)
    size = playlist_shape.shape[1] + small.shape[1]
    score = sum(
        np.fft.irfft(np.fft.rfft(big, size) * np.fft.rfft(part, size).conj(), size)
        for big, part in zip(playlist_shape, small)
    )[: playlist_shape.shape[1] - small.shape[1] + 1]
    best = int(np.argmax(score))
    rest = np.r_[score[: max(0, best - RATE)], score[best + RATE :]]
    return best * (FS // RATE), float(score[best] / (rest.max() + 1e-9))


def find(playlist, folder, out):
    import soundfile as sf

    import check

    notes = json.loads(Path(playlist).with_suffix(".json").read_text())
    shape = _shape(sf.read(playlist, dtype="float64")[0])
    made = []
    for note in sorted(Path(folder).glob("*.json")):
        info = json.loads(note.read_text())
        if not info.get("condition", "").startswith("speaker") or info.get("crc_ok") is False or info.get("dropped_ms"):
            continue
        pcm = check.read(note.with_suffix(".wav"))
        start, clear = locate(pcm.astype(np.float64).mean(1), shape)
        if clear < 1.3:
            print(f"{note.stem}: could not tell which part of the playlist this is")
            continue
        inside = [n for n in notes if n["start"] - start > 0.2 * FS and n["end"] - start < len(pcm) - 0.5 * FS]
        for n in inside:
            cut = pcm[int(n["start"] - start - 0.2 * FS) : int(n["end"] - start + 0.4 * FS)]
            made.append(
                dict(id=f"{note.stem}/{n['id']}", condition=info["condition"], speaker=n["id"].split("-")[0], pcm=cut, reference=n["text"])
            )
        print(f"{note.stem}: {len(inside)} sentences")
    Path(out).write_bytes(pickle.dumps(made))
    print(f"{len(made)} sentences, {sum(len(m['reference'].split()) for m in made)} words")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="what", required=True)
    a = sub.add_parser("make")
    a.add_argument("speech")
    a.add_argument("out")
    a.add_argument("--minutes", type=float, default=20)
    b = sub.add_parser("find")
    b.add_argument("playlist")
    b.add_argument("clips")
    b.add_argument("out")
    args = parser.parse_args()
    if args.what == "make":
        make(args.speech, args.out, args.minutes)
    else:
        find(args.playlist, args.clips, args.out)


if __name__ == "__main__":
    main()
