#!/usr/bin/env python3
"""Capture a 16-bar mix on BlackHole. Requires numpy, sounddevice, Xcode and SwiftPM.

Example: DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer \
python3 scripts/verify-mix-clock.py --device-id 77 --report /tmp/mix-clock

The device ID is the Core Audio ID of "BlackHole 2ch" (e.g. from SwitchAudioSource -a -f json).
The Swift harness independently validates the device name before playing any audio.
"""
import argparse
import csv
import json
import os
from pathlib import Path
import subprocess
import tempfile
import wave

import numpy as np
import sounddevice as sd

SAMPLE_RATE = 48_000
ROOT = Path(__file__).resolve().parents[1]


def save_pcm(path, stereo, sample_rate=SAMPLE_RATE):
    with wave.open(str(path), "wb") as dest:
        dest.setparams((2, 2, sample_rate, 0, "NONE", ""))
        dest.writeframes((np.clip(stereo, -1, 1) * 32767).astype("<i2").tobytes())


def make_track(path, bpm, phase, channel, sample_rate=SAMPLE_RATE):
    audio = np.zeros((sample_rate * 52, 2), dtype=np.float32)
    t = np.arange(round(sample_rate * 0.045)) / sample_rate
    pulse = 0.68 * np.cos(2 * np.pi * 380 * t) * np.exp(-t * 95)
    for beat in np.arange(phase, 51.9, 60 / bpm):
        start = round(beat * sample_rate)
        audio[start:start + len(t), channel] = pulse
    save_pcm(path, audio, sample_rate)
    return dict(file=str(path), bpm=bpm, phase=phase, firstKick=phase)


def attacks(samples):
    # A 45 ms attack followed by silence. Pick the rising edge at 18% of each local
    # peak so the crossfade's changing gain does not move the threshold in time.
    active = np.flatnonzero(np.abs(samples) > 0.0008)
    if not len(active):
        return np.array([])
    groups = np.split(active, np.flatnonzero(np.diff(active) > SAMPLE_RATE // 4) + 1)
    times = []
    for group in groups:
        levels = np.abs(samples[group])
        threshold = max(0.0008, levels.max() * 0.18)
        times.append(group[np.argmax(levels >= threshold)] / SAMPLE_RATE)
    return np.array(times)


def verify_capture(capture, report, name):
    outgoing, incoming = [attacks(capture[:, ch]) for ch in range(2)]
    if not len(outgoing) or not len(incoming):
        raise RuntimeError(f"{name}: one or both channels contained no pulses")
    pairs = []
    for arrival in incoming:
        outgoing_time = outgoing[np.argmin(np.abs(outgoing - arrival))]
        delta = arrival - outgoing_time
        if abs(delta) < 0.20:
            pairs.append((outgoing_time, arrival, delta * 1000))
    with (report / f"{name}.csv").open("w", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(["outgoing_seconds", "incoming_seconds", "phase_error_ms"])
        writer.writerows(pairs)
    if len(pairs) < 62:
        raise RuntimeError(f"{name}: captured only {len(pairs)} of 64 paired beats")
    offsets = np.array(pairs)[:, 2]
    p95 = np.percentile(np.abs(offsets), 95)
    drift = abs(offsets[-1] - offsets[0])
    print(f"{name}: {len(pairs)} beats, p95 {p95:.2f} ms, first-to-last drift {drift:.2f} ms")
    if p95 > 2 or drift > 1:
        raise RuntimeError(f"{name}: rendered beat timing exceeded tolerance")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device-id", type=int, required=True)
    parser.add_argument("--report", type=Path, required=True)
    parser.add_argument("--scratch-path", type=Path)
    args = parser.parse_args()
    args.report.mkdir(parents=True, exist_ok=True)
    swift = ["swift", "test", "--package-path", str(ROOT / "GroovelightKit")]
    if args.scratch_path:
        swift.extend(["--scratch-path", str(args.scratch_path.resolve())])
    inputs = [i for i, dev in enumerate(sd.query_devices()) if dev["name"] == "BlackHole 2ch" and dev["max_input_channels"] >= 2]
    if len(inputs) != 1:
        raise RuntimeError("Expected one BlackHole 2ch stereo input")
    # Build once, before opening the recorder; compilation time otherwise becomes recorded silence.
    subprocess.run([*swift, "list"], check=True, cwd=ROOT, stdout=subprocess.DEVNULL)
    with tempfile.TemporaryDirectory(prefix="nu-music-clock-") as folder:
        temp = Path(folder)
        config = dict(outputID=args.device_id, mixAfter=1.2, seconds=32.0,
                      outgoing=make_track(temp / "out.wav", 120, 0.21, 0))
        for name, key_lock, input_rate in (("varispeed", False, SAMPLE_RATE), ("key-lock", True, SAMPLE_RATE),
                                           ("mixed-rates", False, 44_100)):
            config["keyLock"] = key_lock
            config["incoming"] = make_track(temp / "in.wav", 124, 0.37, 1, input_rate)
            manifest = temp / "capture.json"
            manifest.write_text(json.dumps(config))
            buffers, errors = [], []

            def collect(frames, count, timestamp, status):
                if status:
                    errors.append(str(status))
                buffers.append(frames.copy())

            with sd.InputStream(device=inputs[0], channels=2, samplerate=SAMPLE_RATE, callback=collect):
                result = subprocess.run(
                    [*swift, "--skip-build", "--filter", "RenderClockCaptureTests/renderSixteenBars"],
                    cwd=ROOT, env={**os.environ, "NU_MIX_CAPTURE": str(manifest)},
                )
            result.check_returncode()
            if errors:
                raise RuntimeError("Audio input callback reported: " + ", ".join(set(errors)))
            audio = np.concatenate(buffers)
            save_pcm(args.report / f"{name}.wav", audio)
            verify_capture(audio, args.report, name)


if __name__ == "__main__":
    main()
