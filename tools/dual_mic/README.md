# Comparing the watch's two microphones

Tools for one question: does combining both microphones give better transcripts than the one recorded
today, and if so, how and where should they be combined?

Recordings come from Settings, Diagnostics, Two-microphone test in the app, on a watch whose firmware
has it (spec section 4.9). They hold people's voices: keep them on this computer and never commit them.
Everything here runs offline.

## Set up

```sh
uv venv && uv pip install numpy scipy soundfile torch transformers rapidfuzz whisper-normalizer pytest
export PEBBLEOS_DIR=/path/to/PebbleOS     # for its Speex; only needed the first time
```

Parakeet TDT 0.6B v3 must already be in the Hugging Face cache.

## With recordings

```sh
# Copy them from the phone (unlocked, connected)
xcrun devicectl device copy from --device DEVICE --domain-type appDataContainer \
  --domain-identifier dev.audiocompanion.app --source Documents/MicTests --destination MicTests

python check.py MicTests                             # anything wrong with them?
python check.py MicTests/<find-the-mics clip>.wav --taps   # which port is which microphone
python compare.py MicTests --out results             # the clips read from the screen

python playlist.py make LibriSpeech/test-other playlist.wav --minutes 40
#   ... play playlist.wav from a loudspeaker while the app records Speaker playback ...
python playlist.py find playlist.wav MicTests spoken.pkl
python compare.py spoken.pkl --out results-spoken
```

`compare.py --help` says what `@watch` and `@app` mean. Scores are against `mic0@watch`, which is what
the watch does today. A change counts only when its 95% range stays on one side of zero. About 5,000
words are needed to see a 2-point change, and about 20,000 to see 1 point, so a dozen clips can show
only large ones. Choose a method on one set of recordings and confirm it on another.

## With everyday recordings

A watch whose firmware can (spec section 5.1) records both microphones all day, and the app keeps the
second beside the first in the same files. The app itself only ever uses the first.

```sh
python recordings.py BACKUP/segments                                  # which recordings have both
python recordings.py BACKUP/segments --out both --from 2026-12-28     # two-channel WAV of each
```

These have been through the watch's codec already, so compare them as they are: `@watch` would code
them a second time. Nobody has written down what was said in them, so a score needs a reference first.

## Without recordings

`simulate.py` makes pretend ones from the real spacing of the microphones, to check the tools and to
see what the codec does to each method. It leaves out the wrist, sleeves, and wind, so it cannot say
what a watch would gain.

`python -m pytest .` checks the methods on sounds with known answers.
