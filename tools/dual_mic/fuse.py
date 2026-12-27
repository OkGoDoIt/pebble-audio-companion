"""Ways of turning the watch's two microphones into one signal.

Every method takes a float array of shape (samples, 2) at 16 kHz and returns one channel of the same
length, using nothing but the recording itself: no reference, no known direction, no labels. Channel 0
is the microphone ordinary recordings use.

METHODS maps a name to (function, what it is). `online` ones only look back, so they could run on the
watch; the others see the whole clip and show what more looking ahead would buy.
"""
import numpy as np
from scipy.ndimage import minimum_filter1d, uniform_filter1d
from scipy.signal import istft, stft

FS = 16000
NFFT = 512
HOP = 128
SPACING_M = 0.0408  # port to port, from the published case CAD
SPEED_OF_SOUND = 343.0
MAX_LAG = 1.25 * SPACING_M / SPEED_OF_SOUND * FS  # samples; sound bends round the case a little
FREQS = np.fft.rfftfreq(NFFT, 1 / FS)
EPS = 1e-10


def _spec(x):
    """(freq, frame, channel)"""
    return np.moveaxis(stft(x, FS, nperseg=NFFT, noverlap=NFFT - HOP, axis=0)[2], 1, -1)


def _wave(spec, n):
    y = istft(spec, FS, nperseg=NFFT, noverlap=NFFT - HOP)[1]
    return np.pad(y, (0, max(0, n - len(y))))[:n]


# ---- what the clip says about itself ---------------------------------------------------------------


def noise_psd(power, seconds=1.5):
    """Noise power per band and frame by minimum statistics, looking back only."""
    smooth = np.empty_like(power)
    state = power[:, 0].copy()
    for t in range(power.shape[1]):
        state = 0.85 * state + 0.15 * power[:, t]
        smooth[:, t] = state
    width = max(3, int(seconds * FS / HOP))
    low = minimum_filter1d(smooth, width, axis=1, origin=(width - 1) // 2, mode="nearest")
    return 1.8 * low + EPS  # the minimum of a smoothed periodogram sits below its mean


def speech_mask(spec):
    """0 to 1: how much of each band and frame is speech rather than steady noise. Goes by the
    clearer microphone, so a covered one does not hide the talker."""
    power = np.abs(spec) ** 2
    snr = np.maximum(*[power[..., c] / noise_psd(power[..., c]) for c in range(2)])
    snr = uniform_filter1d(snr, 3, axis=0)
    return np.clip((snr - 1.5) / 6.0, 0, 1)


def _covariance(spec, weight):
    w = weight / (weight.sum(1, keepdims=True) + EPS)
    return np.einsum("ft,ftc,ftd->fcd", w, spec, spec.conj())


def gcc_lag(spec, weight=None):
    """Samples channel 1 trails channel 0 by, to about a hundredth of a sample."""
    cross = spec[..., 1] * spec[..., 0].conj()
    if weight is not None:
        cross = cross * weight
    cross = cross.sum(1)
    cross = cross / (np.abs(cross) + EPS)
    cross[(FREQS < 200) | (FREQS > 6000)] = 0
    lags = np.arange(-MAX_LAG, MAX_LAG + 0.01, 0.02)
    score = np.real(np.exp(2j * np.pi * np.outer(lags, FREQS) / FS) @ cross)
    return lags[np.argmax(score)]


def _align(spec, lag):
    """Both channels moved half the lag each, so they meet in the middle."""
    turn = np.exp(1j * np.pi * FREQS * np.asarray(lag)[..., None] / FS)
    turn = turn[:, None] if turn.ndim == 1 else turn.T
    return np.stack([spec[..., 0] * turn.conj(), spec[..., 1] * turn], -1)


def channel_snr(spec):
    """Per band and frame signal over noise for each channel, smoothed over about half a second."""
    power = np.abs(spec) ** 2
    noise = np.stack([noise_psd(power[..., c]) for c in range(2)], -1)
    width = int(0.5 * FS / HOP)
    signal = uniform_filter1d(np.maximum(power - noise, 0), width, axis=1)
    return signal / noise, noise


# ---- the methods -----------------------------------------------------------------------------------


def mic0(x):
    return x[:, 0]


def mic1(x):
    return x[:, 1]


def average(x):
    return x.mean(1)


def delay_and_sum(x):
    spec = _spec(x)
    return _wave(_align(spec, gcc_lag(spec, speech_mask(spec))).mean(-1), len(x))


def delay_and_sum_tracking(x, seconds=0.75):
    spec = _spec(x)
    mask = speech_mask(spec)
    lags = np.zeros(spec.shape[1])
    lag, width = 0.0, int(seconds * FS / HOP)
    for start in range(0, spec.shape[1], width // 3):
        window = slice(max(0, start - width), start + 1)
        if mask[:, window].mean() > 0.05:
            lag += 0.5 * (gcc_lag(spec[:, window], mask[:, window]) - lag)
        lags[start : start + width // 3] = lag
    return _wave(_align(spec, lags).mean(-1), len(x))


def segment_best(x, seconds=0.5):
    """The clearer microphone, chosen again every half second with a crossfade."""
    spec = _spec(x)
    spec = _align(spec, gcc_lag(spec, speech_mask(spec)))
    snr, _ = channel_snr(spec)
    band = (FREQS > 300) & (FREQS < 5000)
    score = np.log10(snr[band] + 0.1).mean(0)
    want = (score[:, 1] > score[:, 0]).astype(float)
    pick = uniform_filter1d(want, int(seconds * FS / HOP), mode="nearest") > 0.5
    fade = uniform_filter1d(pick.astype(float), 8, mode="nearest")
    return _wave(spec[..., 0] * (1 - fade) + spec[..., 1] * fade, len(x))


def band_best(x):
    """The clearer microphone in each third of an octave, moving slowly, on aligned channels."""
    spec = _spec(x)
    spec = _align(spec, gcc_lag(spec, speech_mask(spec)))
    share = _band_share(spec)
    fade = uniform_filter1d((share > 0.5).astype(float), 12, axis=1, mode="nearest")
    return _wave(spec[..., 0] * (1 - fade) + spec[..., 1] * fade, len(x))


def _band_share(spec):
    """How much of the summed signal-to-noise ratio channel 1 has, by third of an octave."""
    snr, _ = channel_snr(spec)
    edges = np.unique(np.searchsorted(FREQS, 100 * 2 ** (np.arange(0, 20) / 3)))
    share = np.full(spec.shape[:2], 0.5)
    for low, high in zip(np.r_[0, edges], np.r_[edges, len(FREQS)]):
        if high > low:
            total = snr[low:high].mean(0)
            share[low:high] = total[:, 1] / (total.sum(-1) + EPS)
    return share


def band_weighted(x):
    """Channels summed in each band in proportion to how clear each is there (ratio combining)."""
    spec = _spec(x)
    spec = _align(spec, gcc_lag(spec, speech_mask(spec)))
    share = np.clip(_band_share(spec), 0.05, 0.95)
    return _wave(spec[..., 0] * (1 - share) + spec[..., 1] * share, len(x))


def _mvdr_weights(speech, noise, loading):
    """Distortionless weights towards the talker as the microphone average hears them."""
    trace = np.real(np.einsum("...cc->...", noise))[..., None, None] / 2
    noise = noise + (loading * trace + EPS) * np.eye(2)
    # Whitened principal direction: the talker's transfer to both microphones, noise taken out
    chol = np.linalg.cholesky(noise)
    inv = np.linalg.inv(chol)
    white = inv @ speech @ np.conj(np.swapaxes(inv, -1, -2))
    steer = (chol @ np.linalg.eigh(white)[1][..., -1:])[..., 0]
    scale = steer.sum(-1, keepdims=True) / 2
    small = np.abs(scale) < 0.2 * np.linalg.norm(steer, axis=-1, keepdims=True)
    steer = np.where(small, 1.0 + 0j, steer / np.where(small, 1, scale))
    w = np.linalg.solve(noise, steer[..., None])[..., 0]
    return w / (np.einsum("...c,...c->...", steer.conj(), w)[..., None] + EPS)


def mvdr(x, loading=0.03):
    """Minimum-variance beamformer fitted to the whole clip."""
    spec = _spec(x)
    mask = speech_mask(spec)
    w = _mvdr_weights(_covariance(spec, mask), _covariance(spec, (1 - mask) ** 2), loading)
    return _wave(np.einsum("fc,ftc->ft", w.conj(), spec), len(x))


def mvdr_online(x, loading=0.05, speech_s=0.8, noise_s=1.5):
    """The same beamformer, learning as it goes and looking back only."""
    spec = _spec(x)
    mask = speech_mask(spec)
    outer = np.einsum("ftc,ftd->ftcd", spec, spec.conj())
    start = np.einsum("fcc->f", outer[:, :20].mean(1)).real[:, None, None] / 2 * np.eye(2)
    speech = start.astype(complex) + 0.5 * start[..., :1, :1].real
    noise = start.astype(complex)
    keep_s, keep_n = np.exp(-HOP / FS / speech_s), np.exp(-HOP / FS / noise_s)
    out = np.empty(spec.shape[:2], complex)
    w = np.full((len(FREQS), 2), 0.5 + 0j)
    for t in range(spec.shape[1]):
        ms, mn = mask[:, t, None, None], (1 - mask[:, t, None, None]) ** 2
        speech += (1 - keep_s) * ms * (outer[:, t] - speech)
        noise += (1 - keep_n) * mn * (outer[:, t] - noise)
        if t % 4 == 0:
            w = _mvdr_weights(speech, noise, loading)
        out[:, t] = np.einsum("fc,fc->f", w.conj(), spec[:, t])
    return _wave(out, len(x))


def _coherence_gain(spec, floor):
    """Gain from how alike the channels are: sound from one place is, sound from everywhere is not."""
    keep = np.exp(-HOP / FS / 0.06)
    p0, p1, cross = [np.empty(spec.shape[:2], complex) for _ in range(3)]
    a = b = c = np.zeros(len(FREQS), complex)
    for t in range(spec.shape[1]):
        a = keep * a + (1 - keep) * np.abs(spec[:, t, 0]) ** 2
        b = keep * b + (1 - keep) * np.abs(spec[:, t, 1]) ** 2
        c = keep * c + (1 - keep) * spec[:, t, 0] * spec[:, t, 1].conj()
        p0[:, t], p1[:, t], cross[:, t] = a, b, c
    gamma = cross / np.sqrt(np.real(p0 * p1) + EPS)
    gamma = gamma * np.minimum(1, 0.999 / (np.abs(gamma) + EPS))
    diffuse = np.sinc(2 * FREQS * SPACING_M / SPEED_OF_SOUND)[:, None]
    # Coherent-to-diffuse ratio, no direction needed (Schwarz and Kellermann 2015, estimator 3)
    mag2, re = np.abs(gamma) ** 2, np.real(gamma)
    inside = diffuse**2 * re**2 - diffuse**2 * mag2 + diffuse**2 - 2 * diffuse * re + mag2
    ratio = (diffuse * re - mag2 - np.sqrt(np.maximum(inside, 0))) / (mag2 - 1)
    ratio = np.maximum(np.real(ratio), 0)
    return np.maximum(1 - np.sqrt(1 / (1 + ratio)), 0) * (1 - floor) + floor


def coherence_filter(x, floor=0.35):
    """Delay-and-sum, then turned down where the two microphones disagree."""
    spec = _spec(x)
    aligned = _align(spec, gcc_lag(spec, speech_mask(spec)))
    return _wave(aligned.mean(-1) * _coherence_gain(spec, floor), len(x))


def mvdr_coherence(x, floor=0.5):
    spec = _spec(x)
    y = _spec(np.stack([mvdr(x)] * 2, -1))[..., 0]
    return _wave(y * _coherence_gain(spec, floor), len(x))


def mvdr_plus_average(x):
    """Half beamformer, half plain sum: less of the damage recognizers dislike."""
    return 0.5 * mvdr(x) + 0.5 * delay_and_sum(x)


METHODS = {
    "mic0": (mic0, "microphone recorded today, alone"),
    "mic1": (mic1, "the other microphone, alone"),
    "average": (average, "plain average"),
    "das": (delay_and_sum, "delay-and-sum, one delay a clip"),
    "das_track": (delay_and_sum_tracking, "delay-and-sum, following movement (online)"),
    "segment_best": (segment_best, "clearer microphone each half second (a switch)"),
    "band_best": (band_best, "clearer microphone in each band"),
    "band_weighted": (band_weighted, "bands weighted by clearness"),
    "mvdr": (mvdr, "MVDR beamformer fitted to the clip"),
    "mvdr_online": (mvdr_online, "MVDR beamformer, adapting (online)"),
    "mvdr_mix": (mvdr_plus_average, "half MVDR, half delay-and-sum"),
    "coherence": (coherence_filter, "delay-and-sum with coherence noise reduction"),
    "mvdr_coherence": (mvdr_coherence, "MVDR with coherence noise reduction"),
}


def fuse(name, x):
    """Runs a method on int16 or float samples and gives back int16-scaled floats."""
    y = METHODS[name][0](np.asarray(x, dtype=np.float64))
    return np.nan_to_num(y)
