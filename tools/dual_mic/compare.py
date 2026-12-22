"""Which way of using two microphones gives the best transcript?

    python compare.py CLIPS --out RESULTS [--variants mic0@watch,mvdr@watch,...] [--set main|all]

CLIPS is a folder of test recordings from the app (stereo .wav with a .json beside each), or a file
made by simulate.py. A variant is `method@place`:

    @pcm    combined, never compressed: what the method itself is worth
    @watch  combined on the watch, then compressed once, as a recording is
    @app    each microphone compressed on its own, combined in the app (twice the data)
    @watch16, @app16   the same two at 16.8 kbit/s, the higher rate being considered
    @sides  sum and difference compressed, then turned back into two and combined in the app
    vote@P  each microphone and the best beamformer transcribed on their own at P, words voted on

Everything is compared with `mic0@watch`, which is what recordings are today. Results are kept in
RESULTS, one file a variant, so a run can be stopped and continued. All of it runs on this computer.
"""
import argparse
import json
import os
import pickle
import time
import wave
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

os.environ.setdefault("OMP_NUM_THREADS", "1")
os.environ.setdefault("VECLIB_MAXIMUM_THREADS", "1")
import numpy as np

import fuse
import speex_lab

BASELINE = "mic0@watch"
VOTERS = ("mic0", "mic1", "mvdr")
MAIN = [f"{m}@{p}" for p in ("watch", "watch16") for m in fuse.METHODS] + [f"{m}@app16" for m in VOTERS] + ["vote@app16"]
PLACES = ("pcm", "watch", "watch16", "app", "app16", "sides")
RATES = {"watch": speex_lab.WATCH_BIT_RATE, "app": speex_lab.WATCH_BIT_RATE, "watch16": 16800, "app16": 16800}


def load(path):
    path = Path(path)
    if path.is_file():
        return pickle.loads(path.read_bytes())
    clips = []
    for note in sorted(path.glob("*.json")):
        info = json.loads(note.read_text())
        sound = note.with_suffix(".wav")
        if not info.get("reference_text") or not sound.exists():
            continue
        if info.get("crc_ok") is False or info.get("dropped_ms") or info.get("overruns"):
            print(f"left out {note.stem}: audio is missing or damaged")
            continue
        with wave.open(str(sound)) as w:
            assert (w.getnchannels(), w.getsampwidth(), w.getframerate()) == (2, 2, 16000), sound
            pcm = np.frombuffer(w.readframes(w.getnframes()), "<i2").reshape(-1, 2)
        clips.append(
            dict(id=note.stem, condition=info["condition"], speaker=note.stem, pcm=pcm, reference=info["reference_text"])
        )
    return clips


def render(job):
    """One clip through one variant: what the recognizer hears."""
    pcm, variant = job
    method, place = variant.split("@")
    if place == "pcm":
        return speex_lab.boosted(fuse.fuse(method, pcm))
    if place in ("watch", "watch16"):
        return speex_lab.round_trip(fuse.fuse(method, pcm), RATES[place])
    if place in ("app", "app16"):
        two = np.stack([speex_lab.round_trip(pcm[:, c], RATES[place]) for c in range(2)], -1)
    elif place == "sides":
        half = pcm.astype(np.float64)
        middle = speex_lab.round_trip((half[:, 0] + half[:, 1]) / 2).astype(np.float64)
        side = speex_lab.round_trip((half[:, 0] - half[:, 1]) / 2).astype(np.float64)
        two = np.stack([middle + side, middle - side], -1)
    else:
        raise SystemExit(f"unknown place {place}: use one of {', '.join(PLACES)}")
    return np.clip(np.round(fuse.fuse(method, two)), -32768, 32767).astype(np.int16)


# ---- words -----------------------------------------------------------------------------------------


def words(text):
    global _normalize
    try:
        _normalize
    except NameError:
        from whisper_normalizer.english import EnglishTextNormalizer

        _normalize = EnglishTextNormalizer()
    return _normalize(text).split()


def _alignment(a, b):
    """Pairs (word or None, word or None) of the cheapest edit path."""
    cost = np.zeros((len(a) + 1, len(b) + 1), int)
    cost[:, 0], cost[0] = np.arange(len(a) + 1), np.arange(len(b) + 1)
    for i in range(1, len(a) + 1):
        for j in range(1, len(b) + 1):
            same = b[j - 1] in a[i - 1] if isinstance(a[i - 1], (set, dict)) else a[i - 1] == b[j - 1]
            cost[i, j] = min(cost[i - 1, j - 1] + (not same), cost[i - 1, j] + 1, cost[i, j - 1] + 1)
    i, j, path = len(a), len(b), []
    while i or j:
        same = i and j and (b[j - 1] in a[i - 1] if isinstance(a[i - 1], (set, dict)) else a[i - 1] == b[j - 1])
        if i and j and cost[i, j] == cost[i - 1, j - 1] + (not same):
            path.append((a[i - 1], b[j - 1]))
            i, j = i - 1, j - 1
        elif i and cost[i, j] == cost[i - 1, j] + 1:
            path.append((a[i - 1], None))
            i -= 1
        else:
            path.append((None, b[j - 1]))
            j -= 1
    return path[::-1]


def errors(reference, heard):
    from rapidfuzz.distance import Levenshtein

    return Levenshtein.distance(reference, heard)


def vote(texts):
    """ROVER: line the transcripts up word by word and keep what most say; ties go to the first."""
    slots = [{w: 1.0} for w in texts[0]]
    for n, text in enumerate(texts[1:], 1):
        merged = []
        for slot, word in _alignment(slots, text):
            slot = dict(slot) if slot else {None: float(n)}
            slot[word] = slot.get(word, 0) + 1
            merged.append(slot)
        slots = merged
    # Dictionaries keep the order words arrived in, so the first transcript wins a tie
    return [w for w in (max(s, key=s.get) for s in slots) if w is not None]


# ---- running and reporting -------------------------------------------------------------------------


def run(clips, variants, out, workers):
    import asr

    out.mkdir(parents=True, exist_ok=True)
    keys = [c["id"] for c in clips]
    with ProcessPoolExecutor(max_workers=workers) as pool:
        for variant in variants:
            kept = out / f"{variant}.json"
            if variant.startswith("vote@") or (kept.exists() and set(keys) <= set(json.loads(kept.read_text()))):
                continue
            begun = time.time()
            heard = list(pool.map(render, [(c["pcm"], variant) for c in clips], chunksize=4))
            rendered = time.time()
            texts = asr.transcribe(heard)
            kept.write_text(json.dumps(dict(zip(keys, texts)), indent=0))
            print(f"{variant:22s} {rendered - begun:5.0f} s combining, {time.time() - rendered:5.0f} s recognizing", flush=True)


def tally(clips, variants, out):
    """{variant: errors for each clip}, and each clip's reference length."""
    references = [words(c["reference"]) for c in clips]
    counts = {}
    for variant in variants:
        method, place = variant.split("@")
        names = [f"{v}@{place}" for v in VOTERS] if method == "vote" else [variant]
        if not all((out / f"{n}.json").exists() for n in names):
            continue
        kept = [json.loads((out / f"{n}.json").read_text()) for n in names]
        heard = [[words(k[c["id"]]) for k in kept] for c in clips]
        heard = [vote(h) if len(h) > 1 else h[0] for h in heard]
        counts[variant] = np.array([errors(r, h) for r, h in zip(references, heard)])
    return counts, np.array([len(r) for r in references])


def interval(change, lengths, groups, draws=4000):
    """95% range of the change in word error rate if other people and clips had been drawn."""
    _, index = np.unique(groups, return_inverse=True)
    e, w = np.bincount(index, change), np.bincount(index, lengths)
    chosen = np.random.default_rng(0).integers(0, len(e), (draws, len(e)))
    return np.percentile(100 * e[chosen].sum(1) / w[chosen].sum(1), [2.5, 97.5])


def report(clips, counts, lengths, baseline=BASELINE):
    condition = np.array([c["condition"] for c in clips])
    groups = np.array([c["speaker"] for c in clips])
    parts = [("all", np.ones(len(clips), bool))] + [(c, condition == c) for c in dict.fromkeys(condition)]
    lines = [
        f"Word error rate, then the change from `{baseline}` with its 95% range. Lower is better.",
        "A change is only a finding when its range stays on one side of zero.",
        "",
        "| variant | " + " | ".join(f"{name} ({lengths[m].sum()} words)" for name, m in parts) + " |",
        "|---|" + "---|" * len(parts),
    ]
    for variant in sorted(counts, key=lambda v: counts[v].sum()):
        row = []
        for _, mask in parts:
            total, change = lengths[mask].sum(), counts[variant] - counts[baseline]
            text = f"{100 * counts[variant][mask].sum() / total:.1f}"
            if variant != baseline:
                low, high = interval(change[mask], lengths[mask], groups[mask])
                mark = "**" if low > 0 or high < 0 else ""
                text += f" {mark}{100 * change[mask].sum() / total:+.1f}{mark} [{low:+.1f}, {high:+.1f}]"
            row.append(text)
        lines.append(f"| {variant} | " + " | ".join(row) + " |")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("clips")
    parser.add_argument("--out", required=True)
    parser.add_argument("--variants", help="comma-separated; the baseline is always added")
    parser.add_argument("--set", choices=("main", "all"), default="main")
    parser.add_argument("--workers", type=int, default=max(1, (os.cpu_count() or 4) // 2))
    args = parser.parse_args()
    clips = load(args.clips)
    if not clips:
        raise SystemExit("no usable clips there")
    if args.variants:
        variants = args.variants.split(",")
    else:
        variants = MAIN if args.set == "main" else [f"{m}@{p}" for p in PLACES for m in fuse.METHODS]
    needed = [BASELINE] + [f"{v}@{x.split('@')[1]}" for x in variants if x.startswith("vote@") for v in VOTERS]
    variants = list(dict.fromkeys(needed + variants))
    out = Path(args.out)
    run(clips, variants, out, args.workers)
    counts, lengths = tally(clips, variants, out)
    text = report(clips, counts, lengths)
    (out / "report.md").write_text(text + "\n")
    print(text)


if __name__ == "__main__":
    main()
