#!/usr/bin/env python3
"""Synthetic spoken fixtures and capture comparator for live-dictation CI.

Run on macOS for real spoken fixtures (uses `say`) and use `self-test` on any
platform with ffmpeg and numpy.  `check` is read-only and never modifies the
source fixture or the saved CAF.

Exit codes for `check`: 0 match, 1 content mismatch, 2 setup/input error.
"""
from __future__ import annotations

import math
import shutil
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

import numpy as np

FIXTURE_RATE = 48000
ANALYSIS_RATE = 16000

FIXTURES = {
    "sentence": {"text": "The final word is pineapple", "peak_db": -3.0},
    "quiet": {"text": "Hello world", "peak_db": -38.0},
    "first": {"text": "Please remember the silver lantern", "peak_db": -3.0},
    "second": {"text": "Next we count the yellow marbles", "peak_db": -3.0},
    "silent": {"text": None, "peak_db": None, "duration": 1.5},
}

# Comparator limits.  The capture is aligned by normalized cross-correlation,
# then checked in the beginning, body and tail of the source so that a cut-off
# ending cannot hide behind a good average match.
FULL_CORR_MIN = 0.72
SEGMENT_CORR_MIN = 0.62
TAIL_CORR_MIN = 0.70
TAIL_SECONDS = 0.45
LOCAL_SEARCH_SECONDS = 0.02


class SetupError(Exception):
    """Missing tool, unreadable input, or malformed audio (exit code 2)."""


def require_ffmpeg() -> str:
    path = shutil.which("ffmpeg")
    if not path:
        raise SetupError("ffmpeg not found on PATH")
    return path


def decode_audio(path: Path, rate: int = ANALYSIS_RATE) -> np.ndarray:
    """Decode any ffmpeg-readable audio to mono float64 at `rate`."""
    if not path.is_file():
        raise SetupError(f"audio file does not exist: {path}")
    ffmpeg = require_ffmpeg()
    cmd = [
        ffmpeg, "-v", "error", "-nostdin", "-i", str(path),
        "-vn", "-ac", "1", "-ar", str(rate), "-f", "f32le", "pipe:1",
    ]
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if proc.returncode != 0:
        detail = proc.stderr.decode("utf-8", "replace").strip().splitlines()
        reason = detail[-1] if detail else f"ffmpeg exited {proc.returncode}"
        raise SetupError(f"could not decode {path}: {reason}")
    data = np.frombuffer(proc.stdout, dtype="<f4").astype(np.float64)
    if data.size and not np.all(np.isfinite(data)):
        raise SetupError(f"decoded audio has non-finite samples: {path}")
    return data


def write_wav(path: Path, samples: np.ndarray, rate: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    clipped = np.clip(samples, -1.0, 1.0)
    pcm = np.round(clipped * 32767.0).astype("<i2")
    with wave.open(str(path), "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(rate)
        wav.writeframes(pcm.tobytes())


def frame_rms(samples: np.ndarray, rate: int, frame_ms: float = 10.0,
              hop_ms: float = 5.0) -> tuple[np.ndarray, int, int]:
    frame = max(1, int(round(rate * frame_ms / 1000.0)))
    hop = max(1, int(round(rate * hop_ms / 1000.0)))
    if samples.size == 0:
        return np.zeros(0, dtype=np.float64), frame, hop
    if samples.size < frame:
        padded = np.zeros(frame, dtype=np.float64)
        padded[: samples.size] = samples
        return np.array([math.sqrt(float(np.mean(padded * padded)))]), frame, hop
    sq = samples * samples
    cs = np.concatenate(([0.0], np.cumsum(sq)))
    starts = np.arange(0, samples.size - frame + 1, hop)
    energy = (cs[starts + frame] - cs[starts]) / frame
    return np.sqrt(np.maximum(energy, 0.0)), frame, hop


def active_span(samples: np.ndarray, rate: int,
                rel_db: float = -40.0) -> tuple[int, int] | None:
    """First/last sample of non-silent frames, relative to the peak frame."""
    rms, frame, hop = frame_rms(samples, rate)
    if rms.size == 0:
        return None
    peak = float(np.max(rms))
    if peak <= 1e-7:
        return None
    threshold = peak * (10.0 ** (rel_db / 20.0))
    active = np.flatnonzero(rms >= threshold)
    if active.size == 0:
        return None
    start = int(active[0] * hop)
    end = int(active[-1] * hop + frame)
    return max(0, start), min(samples.size, end)


def trim_and_normalize(samples: np.ndarray, rate: int, peak_db: float,
                       rel_db: float = -45.0) -> tuple[np.ndarray, float, float]:
    """Trim leading/trailing silence and scale the peak to `peak_db` dBFS.

    Returns (processed, trimmed_lead_seconds, trimmed_trail_seconds).  The end
    is left essentially flush with the last voiced frame so releasing the
    dictation hotkey right at the end of the WAV does not drop a word.
    """
    samples = np.asarray(samples, dtype=np.float64)
    if samples.size == 0:
        return samples, 0.0, 0.0
    samples = samples - float(np.mean(samples))
    span = active_span(samples, rate, rel_db=rel_db)
    if span is None:
        return np.zeros_like(samples), 0.0, 0.0
    start, end = span
    # Keep 10 ms on each side so frame boundaries do not clip an onset.
    margin = int(rate * 0.010)
    start = max(0, start - margin)
    end = min(samples.size, end + margin)
    trimmed = samples[start:end].copy()
    # A short fade avoids a click without adding trailing silence.
    fade = min(trimmed.size // 2, int(rate * 0.003))
    if fade > 1:
        ramp = np.linspace(0.0, 1.0, fade)
        trimmed[:fade] *= ramp
        trimmed[-fade:] *= ramp[::-1]
    peak = float(np.max(np.abs(trimmed))) if trimmed.size else 0.0
    if peak > 0:
        trimmed *= (10.0 ** (peak_db / 20.0)) / peak
    return trimmed, start / rate, (samples.size - end) / rate


def synthesize_mac(text: str, words_per_minute: int) -> np.ndarray:
    say = shutil.which("say")
    if not say:
        raise SetupError("say not found; creating spoken fixtures requires macOS")
    with tempfile.TemporaryDirectory(prefix="murmur-say-") as tmp:
        aiff = Path(tmp) / "speech.aiff"
        proc = subprocess.run(
            [say, "-r", str(words_per_minute), "-o", str(aiff), text],
            capture_output=True, text=True,
        )
        if proc.returncode != 0 or not aiff.is_file():
            raise SetupError(f"say failed for {text!r}: {proc.stderr.strip() or proc.returncode}")
        return decode_audio(aiff, FIXTURE_RATE)


def make_fixture(name: str, out_path: Path) -> None:
    if name not in FIXTURES:
        raise SetupError(
            f"unknown fixture {name!r}; expected one of {', '.join(FIXTURES)}"
        )
    spec = FIXTURES[name]
    out_path.parent.mkdir(parents=True, exist_ok=True)
    if spec["text"] is None:
        samples = np.zeros(int(round(FIXTURE_RATE * spec["duration"])), dtype=np.float64)
        write_wav(out_path, samples, FIXTURE_RATE)
        print(f"{name}: {spec['duration']:.3f}s, digital silence")
        return
    samples = synthesize_mac(spec["text"], 245 if name == "quiet" else 170)
    processed, trimmed_lead, trimmed_trail = trim_and_normalize(
        samples, FIXTURE_RATE, spec["peak_db"]
    )
    duration = processed.size / FIXTURE_RATE
    peak = float(np.max(np.abs(processed))) if processed.size else 0.0
    peak_dbfs = 20.0 * math.log10(peak) if peak > 0 else float("-inf")
    if not np.isfinite(peak_dbfs):
        raise SetupError(f"say produced no audible speech for {spec['text']!r}")
    if name == "quiet" and duration >= 1:
        raise SetupError(f"quiet fixture must contain under one second of speech; got {duration:.3f}s")
    write_wav(out_path, processed, FIXTURE_RATE)
    print(
        f"{name}: {duration:.3f}s, peak {peak_dbfs:.1f} dBFS, "
        f"trimmed lead {trimmed_lead:.3f}s trail {trimmed_trail:.3f}s, "
        f"text {spec['text']!r}"
    )


def _window(signal: np.ndarray, start: int, length: int) -> np.ndarray:
    out = np.zeros(length, dtype=np.float64)
    src_start = max(0, start)
    src_end = min(signal.size, start + length)
    if src_end <= src_start:
        return out
    dst_start = src_start - start
    out[dst_start:dst_start + (src_end - src_start)] = signal[src_start:src_end]
    return out


def pearson(a: np.ndarray, b: np.ndarray) -> float:
    if a.size == 0 or b.size == 0:
        return 0.0
    a0 = a - float(np.mean(a))
    b0 = b - float(np.mean(b))
    denom = math.sqrt(float(np.dot(a0, a0)) * float(np.dot(b0, b0)))
    if denom <= 1e-18:
        return 0.0
    return float(np.dot(a0, b0) / denom)


def best_alignment(src: np.ndarray, cap: np.ndarray) -> tuple[int, float]:
    """Return (lag, normalized correlation) placing src inside cap."""
    n, m = src.size, cap.size
    if n == 0 or m == 0 or m < n:
        return 0, 0.0
    size = 1 << (m + n - 1).bit_length()
    src0 = src - float(np.mean(src))
    esrc = float(np.dot(src0, src0))
    if esrc <= 1e-18:
        return 0, 0.0
    cc = np.fft.irfft(
        np.fft.rfft(cap, size) * np.conj(np.fft.rfft(src0, size)), size
    )[: m - n + 1]
    # Local Pearson denominator: variance of each capture window.
    cs = np.concatenate(([0.0], np.cumsum(cap)))
    csq = np.concatenate(([0.0], np.cumsum(cap * cap)))
    win_sum = cs[n:n + (m - n + 1)] - cs[: m - n + 1]
    win_sq = csq[n:n + (m - n + 1)] - csq[: m - n + 1]
    var = np.maximum(win_sq - (win_sum * win_sum) / n, 0.0)
    denom = np.sqrt(esrc * var)
    valid = denom > 1e-18
    if not np.any(valid):
        return 0, 0.0
    scores = np.zeros_like(cc)
    scores[valid] = cc[valid] / denom[valid]
    # Ignore numerically impossible values from tiny floating-point error.
    scores = np.clip(scores, -1.0, 1.0)
    lag = int(np.argmax(scores))
    return lag, float(scores[lag])


def check_capture(source_path: Path, capture_path: Path) -> tuple[int, str]:
    src_raw = decode_audio(source_path, ANALYSIS_RATE)
    cap_raw = decode_audio(capture_path, ANALYSIS_RATE)

    src_peak = float(np.max(np.abs(src_raw))) if src_raw.size else 0.0
    cap_peak = float(np.max(np.abs(cap_raw))) if cap_raw.size else 0.0

    # Silence can never prove that speech was preserved.
    source_silent = src_raw.size == 0 or src_peak < 1e-4
    capture_silent = cap_raw.size == 0 or cap_peak < 1e-4
    if source_silent:
        return 1, "MISMATCH: source contains no speech"
    if capture_silent:
        return 1, "MISMATCH: capture is silent or empty"

    src_span = active_span(src_raw, ANALYSIS_RATE, rel_db=-40.0)
    cap_span = active_span(cap_raw, ANALYSIS_RATE, rel_db=-40.0)
    if src_span is None:
        return 1, "MISMATCH: source has no active speech span"
    if cap_span is None:
        return 1, "MISMATCH: capture has no active speech span"

    # Small margin on the source avoids clipping word tails at the boundary.
    margin = int(ANALYSIS_RATE * 0.010)
    s0 = max(0, src_span[0] - margin)
    s1 = min(src_raw.size, src_span[1] + margin)
    src = src_raw[s0:s1]
    src_dur = src.size / ANALYSIS_RATE
    cap_dur = (cap_span[1] - cap_span[0]) / ANALYSIS_RATE

    short_tol = max(0.05, 0.03 * src_dur)
    long_tol = max(0.15, 0.05 * src_dur)
    if cap_dur < src_dur - short_tol:
        return 1, (
            f"MISMATCH: capture is truncated ({cap_dur:.3f}s active vs "
            f"{src_dur:.3f}s source, short tolerance {short_tol:.3f}s)"
        )
    if cap_dur > src_dur + long_tol:
        return 1, (
            f"MISMATCH: capture has extra activity ({cap_dur:.3f}s active vs "
            f"{src_dur:.3f}s source, long tolerance {long_tol:.3f}s)"
        )

    if cap_raw.size < src.size:
        return 1, (
            f"MISMATCH: capture shorter than source waveform "
            f"({cap_raw.size} vs {src.size} samples)"
        )

    lag, full_corr = best_alignment(src, cap_raw)
    if full_corr < FULL_CORR_MIN:
        return 1, (
            f"MISMATCH: waveform does not match "
            f"(full correlation {full_corr:.3f} < {FULL_CORR_MIN:.2f})"
        )

    n = src.size
    segments = [
        ("beginning", 0, max(1, int(n * 0.25)), SEGMENT_CORR_MIN),
        ("body", int(n * 0.25), max(int(n * 0.25) + 1, int(n * 0.75)), SEGMENT_CORR_MIN),
        ("ending", int(n * 0.75), n, SEGMENT_CORR_MIN),
        ("last_audio", max(0, n - int(TAIL_SECONDS * ANALYSIS_RATE)), n, TAIL_CORR_MIN),
    ]
    search = int(LOCAL_SEARCH_SECONDS * ANALYSIS_RATE)
    details = []
    for label, start, end, needed in segments:
        if end <= start:
            continue
        piece = src[start:end]
        best = -1.0
        for offset in range(-search, search + 1, 2):
            window = _window(cap_raw, lag + start + offset, piece.size)
            score = pearson(piece, window)
            if score > best:
                best = score
        details.append(f"{label}={best:.3f}")
        if best < needed:
            return 1, (
                f"MISMATCH: {label} spoken audio does not match "
                f"({best:.3f} < {needed:.2f}; {', '.join(details)})"
            )

    return 0, (
        f"MATCH: full={full_corr:.3f}, {', '.join(details)}, "
        f"active {cap_dur:.3f}s vs {src_dur:.3f}s"
    )


def _synthetic_phrase(seed: int, duration: float = 2.4,
                      rate: int = FIXTURE_RATE) -> np.ndarray:
    """Deterministic speech-like waveform for the Linux self-test."""
    rng = np.random.default_rng(seed)
    total = int(round(duration * rate))
    out = np.zeros(total, dtype=np.float64)
    t_all = np.arange(total) / rate
    pos = 0
    while pos < total - int(0.05 * rate):
        syllable = int(rng.uniform(0.10, 0.24) * rate)
        gap = int(rng.uniform(0.015, 0.035) * rate)
        syllable = min(syllable, total - pos)
        f0 = rng.uniform(150.0, 520.0)
        t = np.arange(syllable) / rate
        partials = rng.uniform(0.3, 1.0, size=5)
        wave_data = np.zeros(syllable, dtype=np.float64)
        for k, amp in enumerate(partials, start=1):
            wave_data += amp * np.sin(2.0 * np.pi * f0 * k * t + rng.uniform(0, 2 * np.pi))
        # Smooth syllable envelope.
        win = np.hanning(syllable)
        out[pos:pos + syllable] += wave_data * win
        pos += syllable + gap
    # A little broadband motion makes the waveform less periodic.
    noise = rng.standard_normal(total) * 0.05
    noise = np.convolve(noise, np.ones(8) / 8.0, mode="same")
    out += noise
    envelope = 0.65 + 0.35 * np.sin(2 * np.pi * 2.3 * t_all)
    out *= envelope
    peak = float(np.max(np.abs(out)))
    if peak > 0:
        out *= 0.5 / peak
    return out


def _encode_capture(samples: np.ndarray, rate: int, out_path: Path,
                    caf_rate: int | None = None) -> None:
    with tempfile.TemporaryDirectory(prefix="murmur-selftest-") as tmp:
        wav = Path(tmp) / "capture.wav"
        write_wav(wav, samples, rate)
        if caf_rate is None:
            shutil.copyfile(wav, out_path)
            return
        ffmpeg = require_ffmpeg()
        proc = subprocess.run(
            [ffmpeg, "-v", "error", "-nostdin", "-y", "-i", str(wav),
             "-ac", "1", "-ar", str(caf_rate), "-c:a", "pcm_s16le", str(out_path)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        if proc.returncode != 0:
            detail = proc.stderr.decode("utf-8", "replace").strip()
            raise SetupError(f"could not encode test capture: {detail}")


def self_test() -> int:
    failures: list[str] = []
    checks = 0

    def expect(name: str, got: int, want: int, note: str = "") -> None:
        nonlocal checks
        checks += 1
        if got != want:
            failures.append(f"{name}: got {got}, want {want} {note}")
            print(f"FAIL {name}: got {got}, want {want} {note}")
        else:
            print(f"PASS {name}: rc={got} {note}")

    # Fixture contract checks that do not need macOS or say.
    if FIXTURES["sentence"]["text"] != "The final word is pineapple":
        failures.append("sentence text changed")
    if FIXTURES["first"]["text"] != "Please remember the silver lantern":
        failures.append("first text changed")
    if FIXTURES["second"]["text"] != "Next we count the yellow marbles":
        failures.append("second text changed")
    if len(FIXTURES["quiet"]["text"].split()) != 2:
        failures.append("quiet fixture is not two words")

    rate = FIXTURE_RATE
    probe = np.zeros(int(rate * 1.5), dtype=np.float64)
    voiced = _synthetic_phrase(7, 0.8, rate)
    probe[int(0.3 * rate):int(0.3 * rate) + voiced.size] = voiced
    trimmed, lead, trail = trim_and_normalize(probe, rate, -38.0)
    peak = float(np.max(np.abs(trimmed)))
    if abs(20 * math.log10(peak) + 38.0) > 0.2:
        failures.append(f"trim/normalize peak wrong: {20 * math.log10(peak):.2f} dBFS")
    if trail < 0.35:
        failures.append(f"trim did not remove trailing silence (removed {trail:.3f}s)")
    checks += 1
    print(f"PASS trim/normalize: {trimmed.size / rate:.3f}s, peak "
          f"{20 * math.log10(peak):.1f} dBFS, trimmed lead {lead:.3f}s trail {trail:.3f}s")

    try:
        require_ffmpeg()
    except SetupError as exc:
        print(f"SETUP ERROR: {exc}")
        return 2

    with tempfile.TemporaryDirectory(prefix="murmur-audio-selftest-") as tmp:
        tmpdir = Path(tmp)
        source = _synthetic_phrase(11, 2.4)
        wrong = _synthetic_phrase(222, 2.4)
        src_wav = tmpdir / "source.wav"
        write_wav(src_wav, source, rate)
        n = source.size

        def check_case(name: str, cap_samples: np.ndarray | None,
                       want: int, *, freq: int = rate, caf: bool = True,
                       cap_path: Path | None = None) -> None:
            nonlocal checks
            if cap_path is None:
                cap_path = tmpdir / f"{name}.{'caf' if caf else 'wav'}"
                if caf:
                    _encode_capture(cap_samples, rate, cap_path, caf_rate=freq)
                else:
                    write_wav(cap_path, cap_samples, rate)
            try:
                code, message = check_capture(src_wav, cap_path)
            except SetupError as exc:
                code, message = 2, str(exc)
            expect(name, code, want, f"({message})")

        # Positive: exact waveform.
        check_case("positive_exact", source, 0, caf=False)

        # Positive: gain, leading/trailing delay, resampling, CAF container.
        muted = source * 0.0126  # about -38 dBFS peak, like the quiet fixture
        delayed = np.concatenate([
            np.zeros(int(0.37 * rate)),
            muted,
            np.zeros(int(0.55 * rate)),
        ])
        check_case("positive_gain_delay_resampled_caf", delayed, 0,
                   freq=44100, caf=True)

        # Positive: different device rate again, louder gain.
        louder = np.concatenate([
            np.zeros(int(0.12 * rate)),
            np.clip(source * 1.4, -1.0, 1.0),
        ])
        check_case("positive_gain_clipped_resampled_caf", louder, 0,
                   freq=48000, caf=True)

        # Negative: even a silent source must never prove speech capture.
        silent_src = tmpdir / "silent_source.wav"
        silent_cap = tmpdir / "silent_capture.caf"
        write_wav(silent_src, np.zeros(int(1.5 * rate)), rate)
        _encode_capture(np.zeros(int(1.5 * rate)), rate, silent_cap, caf_rate=44100)
        try:
            code, message = check_capture(silent_src, silent_cap)
        except SetupError as exc:
            code, message = 2, str(exc)
        expect("negative_both_silent", code, 1, f"({message})")

        # Negative: a real silent take against a spoken sentence.
        check_case("negative_silent_capture", np.zeros(n), 1)

        # Negative: wrong phrase of the same duration.
        check_case("negative_wrong_phrase", wrong, 1)

        # Negative: capture ends early (truncation).
        check_case("negative_truncated", source[: int(0.68 * n)], 1)

        # Negative: truncated speech zero-padded back to the full length.
        padded = np.zeros(n, dtype=np.float64)
        padded[: int(0.65 * n)] = source[: int(0.65 * n)]
        check_case("negative_truncated_zero_padded", padded, 1)

        # Negative: beginning cut off, same tail.
        check_case("negative_missing_beginning", source[int(0.28 * n):], 1)

        # Negative: extra speech appended (over-long active span).
        extra = np.concatenate([source, _synthetic_phrase(333, 1.0)[: int(0.9 * rate)]])
        check_case("negative_extra_trailing_speech", extra, 1)

        # Negative: wrong content inserted in the middle, start and end intact.
        edited = source.copy()
        mid = int(0.4 * n)
        edited[mid:mid + int(0.35 * n)] = source[: int(0.35 * n)]
        check_case("negative_repeated_body", edited, 1)

        # Setup errors: missing input and malformed audio.
        check_case("setup_missing_source", None, 2,
                   cap_path=tmpdir / "does-not-exist.wav")
        missing_src = tmpdir / "missing_source.wav"
        try:
            code, message = check_capture(missing_src, src_wav)
        except SetupError as exc:
            code, message = 2, str(exc)
        expect("setup_missing_source_path", code, 2, f"({message})")

        bad = tmpdir / "bad.caf"
        bad.write_bytes(b"not an audio file at all")
        try:
            code, message = check_capture(src_wav, bad)
        except SetupError as exc:
            code, message = 2, str(exc)
        expect("setup_corrupt_capture", code, 2, f"({message})")

    if failures:
        print(f"SELF-TEST FAILED ({len(failures)} of {checks} checks)")
        for item in failures:
            print(f"  - {item}")
        return 1
    print(f"SELF-TEST OK ({checks} checks; fixtures with text need macOS say)")
    return 0


def usage(prog: str) -> str:
    names = ", ".join(FIXTURES)
    return (
        f"usage:\n"
        f"  {prog} make <name> <path.wav>   (names: {names})\n"
        f"  {prog} check <source.wav> <capture.caf>\n"
        f"  {prog} self-test\n"
    )


def main(argv: list[str]) -> int:
    if len(argv) >= 2 and argv[1] in ("-h", "--help", "help"):
        print(usage(Path(argv[0]).name), end="")
        return 0
    try:
        if len(argv) == 4 and argv[1] == "make":
            make_fixture(argv[2], Path(argv[3]))
            return 0
        if len(argv) == 4 and argv[1] == "check":
            code, message = check_capture(Path(argv[2]), Path(argv[3]))
            if code == 0:
                print(message)
            else:
                print(message, file=sys.stderr if code == 2 else sys.stdout)
            return code
        if len(argv) == 2 and argv[1] == "self-test":
            return self_test()
    except SetupError as exc:
        print(f"SETUP ERROR: {exc}", file=sys.stderr)
        return 2
    except BrokenPipeError:
        return 2
    print(usage(Path(argv[0]).name), file=sys.stderr, end="")
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
