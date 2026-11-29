#!/usr/bin/env python3
"""Synthesize Pidgy's onboarding sound set (original, procedural, no samples).

Writes 16-bit mono 44.1 kHz WAVs into Sources/Resources/Sounds/. Every cue is
short, soft, and mastered quiet — onboarding should feel tactile, not loud.
Re-run after tweaking a recipe:  python3 scripts/generate_onboarding_sounds.py
"""
import pathlib
import wave

import numpy as np

SR = 44_100
OUT = pathlib.Path(__file__).resolve().parent.parent / "Sources" / "Resources" / "Sounds"
rng = np.random.default_rng(7)


def t(seconds):
    return np.arange(int(SR * seconds)) / SR


def env(n, attack, release, curve=3.0):
    """Attack/exponential-release envelope over n samples."""
    a = max(1, int(SR * attack))
    e = np.ones(n)
    e[:a] = np.linspace(0, 1, a) ** 2
    rest = n - a
    if rest > 0:
        e[a:] = np.exp(-np.linspace(0, curve, rest) * (1 / max(release, 1e-3)) * 0.35)
    return e


def lowpass(x, cutoff):
    """One-pole low-pass; cutoff may be an array (sweep)."""
    cutoff = np.broadcast_to(cutoff, x.shape)
    y = np.zeros_like(x)
    acc = 0.0
    for i, (s, c) in enumerate(zip(x, cutoff)):
        k = 1 - np.exp(-2 * np.pi * c / SR)
        acc += k * (s - acc)
        y[i] = acc
    return y


def highpass(x, cutoff):
    return x - lowpass(x, cutoff)


def tone(freq, seconds, partials=((1, 1.0),), detune=0.0):
    tt = t(seconds)
    out = np.zeros_like(tt)
    for mult, amp in partials:
        out += amp * np.sin(2 * np.pi * freq * mult * tt * (1 + detune * mult))
    return out


def soft_clip(x, drive=1.2):
    return np.tanh(x * drive) / np.tanh(drive)


def reverb(x, seconds=0.9, mix=0.22):
    """Tiny feedback-delay 'room' so cues sit in a space, not on top of it."""
    out = np.concatenate([x, np.zeros(int(SR * seconds))])
    wet = np.zeros_like(out)
    for delay, gain in ((0.031, 0.35), (0.047, 0.30), (0.071, 0.24), (0.113, 0.18), (0.163, 0.12)):
        d = int(SR * delay)
        buf = np.zeros_like(out)
        buf[d:] = out[:-d] * gain
        # Each tap decays as it repeats.
        for k in range(1, 4):
            dd = d * (k + 1)
            if dd < len(out):
                buf[dd:] += out[:-dd] * gain * (0.5 ** k)
        wet += buf
    wet = lowpass(wet, 3200)
    tail = np.exp(-np.linspace(0, 6, len(out)))
    return out + mix * wet * tail


def master(x, peak_db):
    x = x - np.mean(x)
    peak = np.max(np.abs(x)) or 1.0
    x = x / peak * (10 ** (peak_db / 20))
    fade = min(len(x), int(SR * 0.01))
    x[-fade:] *= np.linspace(1, 0, fade)
    return x


def write(name, x, peak_db=-9.0):
    x = master(x, peak_db)
    OUT.mkdir(parents=True, exist_ok=True)
    data = (np.clip(x, -1, 1) * 32767).astype("<i2").tobytes()
    with wave.open(str(OUT / f"{name}.wav"), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(data)
    print(f"{name}.wav  {len(x) / SR:.2f}s")


# --- Cues -------------------------------------------------------------------

def whoosh():
    """Air moving past — the flock arriving. Band-passed noise, swelling."""
    d = 1.6
    n = int(SR * d)
    noise = rng.standard_normal(n)
    sweep = np.concatenate([np.linspace(400, 2600, n // 2), np.linspace(2600, 700, n - n // 2)])
    # Two passes = 12 dB/oct: reads as air, not hiss.
    x = lowpass(lowpass(highpass(noise, 180), sweep), sweep)
    shape = np.sin(np.linspace(0, np.pi, n)) ** 1.6
    return reverb(x * shape, 0.6, 0.18)


def flutter():
    """A few quick wingbeats: short filtered noise bursts, slowing down."""
    d = 0.55
    n = int(SR * d)
    x = np.zeros(n)
    times = [0.0, 0.07, 0.135, 0.205, 0.29, 0.39]
    for i, start in enumerate(times):
        s = int(SR * start)
        burst = int(SR * 0.05)
        if s + burst > n:
            break
        b = rng.standard_normal(burst)
        b = lowpass(lowpass(highpass(b, 500), 2600 - i * 250), 2600 - i * 250)
        b *= np.hanning(burst) * (1 - i * 0.12)
        x[s:s + burst] += b
    return reverb(x, 0.4, 0.15)


def tick():
    """A soft key tick for typing: tiny click + a hint of wood."""
    d = 0.06
    n = int(SR * d)
    click = rng.standard_normal(n) * np.exp(-np.linspace(0, 40, n))
    click = lowpass(highpass(click, 1800), 6000)
    body = tone(1900, d) * np.exp(-np.linspace(0, 60, n)) * 0.4
    return click + body


def pop():
    """A glass droplet splitting off: a short sine with a falling pitch."""
    d = 0.22
    tt = t(d)
    f = 880 * np.exp(-tt * 9) + 420
    phase = 2 * np.pi * np.cumsum(f) / SR
    x = np.sin(phase) * env(len(tt), 0.003, 0.25, curve=8)
    x += 0.25 * np.sin(2 * phase) * env(len(tt), 0.002, 0.1, curve=12)
    return reverb(x, 0.35, 0.2)


def chime():
    """Connected: two soft bell notes a fifth apart, gently overlapping."""
    bell = ((1, 1.0), (2.01, 0.28), (3.0, 0.12), (4.17, 0.06))
    a = tone(659.25, 1.3, bell) * env(int(SR * 1.3), 0.004, 0.9, curve=5)
    b = tone(987.77, 1.2, bell) * env(int(SR * 1.2), 0.004, 0.8, curve=5)
    x = np.zeros(int(SR * 1.45))
    x[: len(a)] += a
    off = int(SR * 0.11)
    x[off: off + len(b)] += 0.8 * b
    return reverb(x, 0.9, 0.25)


def error():
    """Not quite: a low, muted double knock."""
    x = np.zeros(int(SR * 0.42))
    for start, f in ((0.0, 196.0), (0.13, 174.6)):
        n = int(SR * 0.2)
        s = int(SR * start)
        k = tone(f, 0.2, ((1, 1.0), (2.0, 0.2))) * env(n, 0.002, 0.18, curve=10)
        x[s:s + n] += lowpass(k, 1200)
    return reverb(x, 0.3, 0.12)


def keycap():
    """A keyboard key going down and up, a little deeper than a tick."""
    d = 0.14
    n = int(SR * d)
    x = np.zeros(n)
    for start, amp in ((0.0, 1.0), (0.055, 0.55)):
        s = int(SR * start)
        m = int(SR * 0.04)
        c = rng.standard_normal(m) * np.exp(-np.linspace(0, 30, m))
        c = lowpass(highpass(c, 900), 4200) * amp
        c += tone(620, 0.04) * np.exp(-np.linspace(0, 45, m)) * 0.5 * amp
        x[s:s + m] += c
    return x


def swish():
    """A soft turn-of-page for step changes."""
    d = 0.42
    n = int(SR * d)
    noise = rng.standard_normal(n)
    sweep = np.linspace(900, 3800, n)
    x = lowpass(lowpass(highpass(noise, 400), sweep), sweep) * np.sin(np.linspace(0, np.pi, n)) ** 2.2
    return x


def finale():
    """Done: a rising three-note figure that resolves, plus a breath of air."""
    bell = ((1, 1.0), (2.0, 0.22), (3.01, 0.08))
    notes = ((523.25, 0.0), (659.25, 0.12), (783.99, 0.24), (1046.5, 0.40))
    x = np.zeros(int(SR * 2.2))
    for i, (f, start) in enumerate(notes):
        dur = 1.6 - i * 0.15
        n = int(SR * dur)
        s = int(SR * start)
        x[s:s + n] += tone(f, dur, bell) * env(n, 0.006, 1.0, curve=4.5) * (0.9 if i < 3 else 0.7)
    air = whoosh()[: len(x)]
    x[: len(air)] += 0.18 * air
    return reverb(x, 1.2, 0.3)


def midi_hz(m):
    return 440.0 * 2 ** ((m - 69) / 12)


def ambient():
    """The setup bed: a soft pad cycling F(add9) - Am7 - Dm - Cmaj7, sparse high
    plucks and the odd double chirp, through a low-pass and a feedback delay.

    Rendered as one seamless loop: every tail that runs past the end is folded
    back onto the head, and the delay is run over three copies (the middle one
    is kept) so the echo wraps around too.
    """
    local = np.random.default_rng(11)
    chord_len = 6.0
    chords = [[53, 60, 64, 69], [57, 60, 64, 67], [50, 57, 60, 65], [48, 55, 59, 64]]
    count = 8
    loop = int(SR * chord_len * count)
    pad = np.zeros(loop)
    direct = np.zeros(loop)  # chirps skip the filter and the delay

    def add(buf, x, start):
        """Mix x into buf at start, wrapping the overflow to the head."""
        idx = (np.arange(len(x)) + start) % loop
        np.add.at(buf, idx, x)

    for i in range(count):
        start = int(SR * i * chord_len)
        length = chord_len + 1.6
        n = int(SR * length)
        attack = int(SR * 1.8)
        shape = np.concatenate([np.linspace(0, 1, attack), np.linspace(1, 0, n - attack)])
        for m in chords[i % 4]:
            f = midi_hz(m)
            tri = 2 / np.pi * np.arcsin(np.sin(2 * np.pi * f * 2 ** (-4 / 1200) * t(length)))
            sine = np.sin(2 * np.pi * f * 2 ** (6 / 1200) * t(length))
            add(pad, (tri + sine) * shape * 0.035, start)

    notes = [72, 74, 76, 79, 81, 84]
    step = 1.3
    for k in range(int(chord_len * count / step)):
        if local.random() < 0.45:
            continue
        f = midi_hz(notes[int(local.integers(len(notes)))])
        n = int(SR * 1.7)
        e = np.concatenate([np.linspace(0, 0.05, int(SR * 0.01)),
                            0.05 * np.exp(np.linspace(0, np.log(0.0001 / 0.05), n - int(SR * 0.01)))])
        add(pad, np.sin(2 * np.pi * f * t(1.7))[:len(e)] * e, int(SR * k * step))

    for k in range(int(chord_len * count / 6.2)):
        if local.random() < 0.4:
            continue
        base = int(SR * (k * 6.2 + 1.1))
        for d in (0.0, 0.13):
            n = int(SR * 0.1)
            tt = np.arange(n) / SR
            f = 2400 * (4100 / 2400) ** np.clip(tt / 0.07, 0, 1)
            phase = 2 * np.pi * np.cumsum(f) / SR
            e = np.interp(tt, [0, 0.02, 0.09], [0, 0.018, 0])
            add(direct, np.sin(phase) * e, base + int(SR * d))

    def wet_chain(x):
        x3 = np.tile(x, 3)
        x3 = lowpass(x3, 1300)
        d = int(SR * 0.42)
        out = x3.copy()
        echo = np.zeros_like(x3)
        for a in range(d, len(x3), d):
            b = min(a + d, len(x3))
            echo[a:b] = x3[a - d:b - d] + 0.38 * echo[a - d:b - d]
        out += 0.32 * echo
        return out[loop:2 * loop]

    mix = wet_chain(pad) + direct
    # Halve the rate (nothing up there but the chirps) to keep the file small.
    half = (mix[0::2] + mix[1::2]) / 2
    return half


def write_loop(name, x, peak_db=-14.0):
    x = x - np.mean(x)
    x = x / (np.max(np.abs(x)) or 1.0) * (10 ** (peak_db / 20))
    data = (np.clip(x, -1, 1) * 32767).astype("<i2").tobytes()
    with wave.open(str(OUT / f"{name}.wav"), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR // 2)
        w.writeframes(data)
    print(f"{name}.wav  {len(x) * 2 / SR:.2f}s (loop)")


if __name__ == "__main__":
    write("onboarding-whoosh", whoosh(), -14)
    write("onboarding-flutter", flutter(), -15)
    write("onboarding-tick", tick(), -24)
    write("onboarding-pop", pop(), -16)
    write("onboarding-chime", chime(), -12)
    write("onboarding-error", error(), -15)
    write("onboarding-keycap", keycap(), -14)
    write("onboarding-swish", swish(), -22)
    write("onboarding-finale", finale(), -11)
    write_loop("onboarding-ambient", ambient())
