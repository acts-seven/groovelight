#!/usr/bin/env python3
"""Replay reviewed beat-grid mistakes and report the expected and measured values.

python3 scripts/replay-grid-errors.py --candidate GroovelightKit/.build/release/nu-grid-pilot \
    --baseline /path/to/previous/nu-grid-pilot --split development --report /tmp/development.json
Run the same binaries with --split sanity after making a correction. --cases accepts a
JSON array of reviewed cases; its paths are relative to the manifest. Example entry:

{"id":"reviewed-grid","split":"development","reviewed":true,"label":"Human-checked kick markers",
 "source":{"path":"track.wav","sha256":"<file SHA256>","start":10,"end":90},
 "expected":{"bpm":124,"firstKick":0.12,"beats":[[0,0.12],[62,30.12]]},
 "tolerance":{"bpm":0.1,"cueMs":10,"phaseMs":20}}

All times are seconds from the start of the playable region. Omit a label that is
unknown. An explicit null firstKick or lastKick means the source contains no kick.
A numbered beat is a measured source landmark; beat IDs need only be mutually
consistent. Optional gridPhase, beatsPerBar, barsPerPhrase and phraseStartBar labels
check a separately reviewed grid. Optional stability and verified labels check
abstention decisions. List saved manual edits with --review-corrections DATABASE.
Add --correction-id N to generate an unreviewed manifest skeleton for that source.
"""

import argparse
from array import array
from datetime import datetime, timezone
import hashlib
import json
import math
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import wave


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as stream:
        while chunk := stream.read(1024 * 1024):
            result.update(chunk)
    return result.hexdigest()


def builtins():
    # Split, voice and timing are fixed independently of the implementation under test.
    cases = []
    for key, split, rate, bpm, start, voice, count in [
        ("hat-before-delayed-kick", "development", 24000, 120, 1.13, "hat", 96),
        ("alternating-kick-strength", "development", 32000, 128, 0.37, "alternating", 128),
        ("long-first-drum-with-matching-repeats", "development", 24000, 123, 0.32, "longFirst", 96),
        ("isolated-late-final-kick", "development", 24000, 120, 0.29, "late", 96),
        ("pedal-bass-and-hat", "development", 24000, 120, 0.22, "pedal", 32),
        ("different-tempo-soft-sweep", "sanity", 44100, 117.6, 0.73, "soft", 112),
        ("different-attack-late-final", "sanity", 32000, 133.5, 0.41, "late", 104),
    ]:
        end = start + (count - 1) * 60 / bpm
        if voice == "pedal":
            expected = {"firstKick": None, "lastKick": None, "verified": False}
        else:
            expected = {"bpm": bpm, "firstKick": start, "lastKick": end + (0.012 if voice == "late" else 0),
                        "beats": [[i, start + i * 60 / bpm] for i in (0, 16, 32, 63, count - 2)]}
            if voice == "late":
                expected["verified"] = False
        cases.append({"id": key, "split": split, "label": "Scheduled, individually rendered PCM events",
                      "source": {"recipe": voice, "rate": rate, "bpm": bpm, "startTime": start, "count": count},
                      "expected": expected, "tolerance": {"bpm": 0.15, "cueMs": 8, "phaseMs": 20}})
    return cases


def render(recipe, path):
    rate, bpm = recipe["rate"], recipe["bpm"]
    first, count, voice = recipe["startTime"], recipe["count"], recipe["recipe"]
    period = 60 / bpm
    pcm = array("f", [0]) * math.ceil((first + count * period + 1) * rate)

    def synth(length, tone):
        return [tone(i / rate) for i in range(round(length * rate))]

    def add(clip, at, gain=1):
        start = round(at * rate)
        for i, sample in enumerate(clip):
            pcm[start + i] += gain * sample

    pi = math.pi
    body = synth(0.21, lambda t: math.sin(2 * pi * (56 * t + 2.6 * (1 - math.exp(-t / 0.025)))) * math.exp(-24 * t))
    click = synth(0.008, lambda t: math.cos(2 * pi * 3200 * t) * math.exp(-360 * t))
    hat = synth(0.016, lambda t: math.sin(2 * pi * 7200 * t) * math.exp(-185 * t))
    pedal = synth(0.24, lambda t: math.sin(2 * pi * 108 * t) * min(t / 0.015, 1))
    if voice in ("hat", "soft"):
        for ratio in (0.22, 0.56):
            add(hat, first * ratio, 0.48)
    def fixed_drum(t, short):
        body = (1 - math.exp(-t / 0.006)) * math.sin(2 * pi * 60 * t) * math.exp(-1.4*t)
        return body * (math.exp(-max(0, t-0.066)*45) if short else 1)

    if voice == "longFirst":
        long_drum = synth(0.22, lambda t: fixed_drum(t, False))
        short_drum = synth(0.22, lambda t: fixed_drum(t, True))
    for beat in range(count):
        t = first + beat * period
        if voice == "late" and beat == count - 1:
            t += 0.012
        if voice == "longFirst":
            add(long_drum if beat == 0 else short_drum, t, 0.63)
            add(click, t, 0.22)
        elif voice == "pedal":
            add(pedal, t, 0.45)
            add(hat, t, 0.27)
        else:
            strength = 0.32 if voice == "alternating" and beat % 2 else 0.76
            if voice == "hat":
                add(hat, t - 0.026, 0.42)
            if voice != "soft":
                add(click, t, 0.44 * strength)
            add(body, t + (0.012 if voice == "hat" else 0), (0.16 if voice == "soft" else 0.82) * strength)
            add(hat, t + 0.5 * period, 0.20)
    samples = array("h", (round(32767 * max(-1, min(1, x))) for x in pcm))
    if sys.byteorder != "little":
        samples.byteswap()
    with wave.open(str(path), "wb") as output:
        output.setparams((1, 2, rate, 0, "NONE", ""))
        output.writeframes(samples.tobytes())


def validate_labels(case):
    expected = case["expected"]
    known = {"bpm", "firstKick", "lastKick", "beats", "stability", "verified", "gridPhase",
             "beatsPerBar", "barsPerPhrase", "phraseStartBar"}
    if not case["label"] or not expected or set(expected) - known:
        raise ValueError(f"{case['id']}: missing label or unknown expected field")
    def finite(value):
        return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)
    if "bpm" in expected and (not finite(expected["bpm"]) or expected["bpm"] <= 0):
        raise ValueError(f"{case['id']}: expected bpm must be positive")
    for field in ("firstKick", "lastKick"):
        value = expected.get(field)
        if value is not None and (not finite(value) or value < 0):
            raise ValueError(f"{case['id']}: invalid {field}")
    if "beats" in expected:
        beats = expected["beats"]
        if not isinstance(beats, list) or not beats:
            raise ValueError(f"{case['id']}: beats must contain measured [beatIndex,time] pairs")
        previous = None
        for mark in beats:
            valid = isinstance(mark, list) and len(mark) == 2 and type(mark[0]) is int and finite(mark[1]) and mark[1] >= 0
            if not valid or previous and (mark[0] <= previous[0] or mark[1] <= previous[1]):
                raise ValueError(f"{case['id']}: invalid or unordered beat markers")
            previous = mark
    tolerance = case.get("tolerance", {})
    if set(tolerance) - {"bpm", "cueMs", "phaseMs"} or any(not finite(v) or v < 0 for v in tolerance.values()):
        raise ValueError(f"{case['id']}: invalid tolerance")
    if "verified" in expected and type(expected["verified"]) is not bool:
        raise ValueError(f"{case['id']}: verified must be a boolean")


def evaluate(case, result):
    expected = case["expected"]
    tolerance = {"bpm": 0.15, "cueMs": 10, "phaseMs": 20, **case.get("tolerance", {})}
    grid = result.get("grid") or {}
    checks = []

    def record(field, reference, measured, failure=None, **detail):
        status = "pass" if failure is None else ("unmeasured" if failure == "audit_missing" else "fail")
        checks.append(dict(field=field, expected=reference, measured=measured, status=status, failure=failure, **detail))

    if "bpm" in expected:
        bpm, observed = expected["bpm"], grid.get("bpm")
        failure = None
        if observed is None:
            failure = "tempo_missing"
        elif abs(observed - bpm) > tolerance["bpm"]:
            if abs(observed / bpm - 0.5) <= 0.015:
                failure = "half_tempo"
            elif abs(observed / bpm - 2) <= 0.03:
                failure = "double_tempo"
            else:
                failure = "tempo_mismatch"
        record("bpm", bpm, observed, failure)
    for field in ("firstKick", "lastKick"):
        if field not in expected:
            continue
        target, got = expected[field], result.get(field)
        error_ms = None
        if target is None:
            failure = "false_kick" if got is not None else None
        elif got is None:
            failure = "kick_missing"
        else:
            error_ms = (got - target) * 1000
            failure = ("early_kick" if error_ms < 0 else "late_kick") if abs(error_ms) > tolerance["cueMs"] else None
        record(field, target, got, failure, signedErrorMs=error_ms)
    if "beats" in expected:
        marks = expected["beats"]
        if grid.get("bpm") and grid.get("firstBeat") is not None:
            period = 60 / grid["bpm"]
            index, t = marks[0]
            origin = grid["firstBeat"] + (round((t - grid["firstBeat"]) / period) - index) * period
            # Anchor the index ONCE: folding each later error modulo a beat hides octave errors.
            predictions = [origin + i * period for i, _ in marks]
            errors = [(g - t) * 1000 for g, (_, t) in zip(predictions, marks)]
            failure = "grid_phase_or_drift" if max(map(abs, errors)) > tolerance["phaseMs"] else None
        else:
            predictions, errors, failure = None, None, "grid_missing"
        record("beats", marks, predictions, failure, signedErrorsMs=errors)
    if "gridPhase" in expected:
        phase, target = grid.get("firstBeat"), expected["gridPhase"]
        if phase is None or not grid.get("bpm"):
            record("gridPhase", target, None, "grid_missing")
        else:
            period = 60 / grid["bpm"]
            measured = phase + round((target-phase)/period) * period
            error = 1000*(measured-target)
            record("gridPhase", target, measured, "grid_phase_or_drift" if abs(error) > tolerance["phaseMs"] else None,
                   signedErrorMs=error)
    for field in ("beatsPerBar", "barsPerPhrase", "phraseStartBar"):
        if field in expected:
            got = grid.get(field)
            if field == "phraseStartBar" and result.get("phraseOriginKnown") is not True:
                got = None
            record(field, expected[field], got, None if got == expected[field] else "musical_position_mismatch")
    if "stability" in expected:
        got = result.get("stability")
        record("stability", expected["stability"], got, None if got == expected["stability"] else "stability_mismatch")
    if "verified" in expected:
        # Older pilots did not implement the trust audit. Absence is missing evidence,
        # not proof that the older analyzer correctly refused synchronization.
        audits = result.get("openingVerifications")
        got = any(v["isVerified"] for v in audits) if audits is not None else None
        if audits is None and result.get("stability") == "insufficient" and not grid:
            got = False
        failure = None if got == expected["verified"] else ("false_precision" if got else "precision_unavailable")
        if got is None:
            failure = "audit_missing"
        record("verified", expected["verified"], got, failure)
    return {"passed": all(check["failure"] is None for check in checks), "checks": checks}


def review_corrections(database, correction_id):
    # Opening in read-only mode also permits a live SQLite WAL snapshot.
    with sqlite3.connect(database.resolve().as_uri() + "?mode=ro", uri=True) as connection:
        connection.row_factory = sqlite3.Row
        connection.execute("PRAGMA query_only = ON")
        rows = connection.execute("""
            SELECT c.*, (c.sourcePath IS COALESCE(t.audioPath, t.path) AND c.fileSize IS t.fileSize
                AND c.modifiedAt IS t.modifiedAt AND c.startTime IS t.startTime AND c.endTime IS t.endTime)
                AS currentSourceRevision
            FROM gridCorrection c LEFT JOIN track t ON t.id = c.trackId
            WHERE (? IS NULL OR c.id = ?) ORDER BY c.id DESC LIMIT 100
            """, (correction_id, correction_id)).fetchall()
    if correction_id is None:
        return [dict(row) for row in rows]
    if not rows:
        raise ValueError(f"unknown correction ID {correction_id}")
    saved = dict(rows[0])
    path = Path(saved["sourcePath"])
    source = {"path": str(path), "fileSize": saved["fileSize"], "modifiedAt": saved["modifiedAt"]}
    if saved["startTime"] is not None:
        source["start"] = saved["startTime"]
    if saved["endTime"] is not None:
        source["end"] = saved["endTime"]
    status = "source_revision_changed"
    if saved["currentSourceRevision"] and path.is_file():
        stat = path.stat()
        modified = datetime.fromisoformat(saved["modifiedAt"])
        if modified.tzinfo is None:
            modified = modified.replace(tzinfo=timezone.utc)
        # GRDB stores dates to milliseconds; tolerate that quantization alone.
        if stat.st_size == saved["fileSize"] and abs(stat.st_mtime - modified.timestamp()) < 0.0011:
            hash_value = digest(path)
            after = path.stat()
            if (after.st_dev, after.st_ino, after.st_mtime_ns, after.st_size) == (stat.st_dev, stat.st_ino, stat.st_mtime_ns, stat.st_size):
                source["sha256"] = hash_value
                status = "source_revision_matched"
    return [{"id": f"correction-{correction_id}", "split": "development", "reviewed": False,
             "source": source, "sourceStatus": status, "label": "", "expected": {},
             "manualEdit": saved}]


def write_report(report, output):
    rendered = json.dumps(report, indent=2, allow_nan=False) + "\n"
    if output:
        output.write_text(rendered)
    else:
        sys.stdout.write(rendered)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--candidate", type=Path)
    mode.add_argument("--review-corrections", type=Path, metavar="DATABASE")
    parser.add_argument("--correction-id", type=int, help="Export one unreviewed correction skeleton")
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--cases", type=Path, help="Reviewed manifest; defaults to controlled source recipes")
    parser.add_argument("--split", choices=("development", "sanity"))
    parser.add_argument("--case", action="append", dest="ids", help="Select a case by ID (repeatable)")
    parser.add_argument("--report", type=Path, help="Write the complete JSON report here")
    args = parser.parse_args()
    if args.report:
        inputs = (args.cases, args.candidate, args.baseline, args.review_corrections)
        if args.report.suffix.lower() != ".json" or any(p and args.report.resolve() == p.resolve() for p in inputs):
            parser.error("--report must be a separate .json output")
    if args.review_corrections:
        if args.baseline or args.ids or args.split or args.cases:
            parser.error("review mode accepts --correction-id and --report")
        try:
            report = review_corrections(args.review_corrections, args.correction_id)
        except (sqlite3.Error, ValueError, OSError) as error:
            parser.error(str(error))
        write_report(report, args.report)
        return 0
    if not args.split or args.correction_id is not None:
        parser.error("replay mode requires --split development or --split sanity")
    cases = json.loads(args.cases.read_text()) if args.cases else builtins()
    if not isinstance(cases, list) or len({c["id"] for c in cases}) != len(cases):
        parser.error("expected a list with unique case IDs")
    selected = [c for c in cases if c["split"] == args.split and (not args.ids or c["id"] in args.ids)]
    if not selected or args.ids and set(args.ids) != {c["id"] for c in selected}:
        parser.error("requested cases must exist in the selected split")
    binaries = {"candidate": args.candidate.resolve()}
    if args.baseline:
        binaries["baseline"] = args.baseline.resolve()
    report = {"split": args.split, "binaries": {key: digest(path) for key, path in binaries.items()}, "cases": []}
    with tempfile.TemporaryDirectory(prefix="nu-grid-replay-") as scratch:
        for index, case in enumerate(selected):
            src = case["source"]
            validate_labels(case)
            if args.cases:
                if case.get("reviewed") is not True:
                    parser.error(f"{case['id']}: external labels need explicit review")
                path = (args.cases.resolve().parent / src["path"]).resolve()
            else:
                path = Path(scratch) / f"{index}.wav"
                render(src, path)
            if args.report and args.report.resolve() == path.resolve():
                parser.error("--report collides with a labelled source")
            initial_stat = path.stat()
            source_hash = digest(path)
            if args.cases and source_hash != src["sha256"]:
                parser.error(f"{case['id']}: source SHA256 differs from the labelled file")
            region = []
            if "start" in src or "end" in src:
                region.append(str(src.get("start", 0)))
            if "end" in src:
                region.append(str(src["end"]))
            row = {"id": case["id"], "label": case["label"], "sourceSHA256": source_hash,
                   "region": region, "tolerance": case.get("tolerance", {})}
            for key, binary in binaries.items():
                raw = subprocess.run([str(binary), str(path), *region], check=True, capture_output=True, timeout=300)
                row[key] = evaluate(case, json.loads(raw.stdout))
            final_stat = path.stat()
            if (initial_stat.st_size, initial_stat.st_mtime_ns, initial_stat.st_ino) != (final_stat.st_size, final_stat.st_mtime_ns, final_stat.st_ino):
                parser.error(f"{case['id']}: source changed during replay")
            passing = row["candidate"]["passed"]
            if "baseline" in row:
                previous = row["baseline"]["passed"]
                deltas = {}
                for before, after in zip(row["baseline"]["checks"], row["candidate"]["checks"]):
                    old, new = before["status"], after["status"]
                    if new == old and before["failure"] == after["failure"]:
                        continue
                    if new == "pass":
                        change = "newly_measured" if old == "unmeasured" else "corrected"
                    elif old == "pass":
                        change = "regressed"
                    else:
                        change = "changed_failure"
                    deltas[after["field"]] = change
                row["fieldChanges"] = deltas
                if passing:
                    row["change"] = "still_passes" if previous else ("corrected" if "corrected" in deltas.values() else "newly_measured")
                else:
                    row["change"] = "regressed" if previous else "still_fails"
            report["cases"].append(row)
    write_report(report, args.report)
    return 0 if all(row["candidate"]["passed"] for row in report["cases"]) else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except subprocess.CalledProcessError as error:
        sys.exit(f"Pilot failed ({error.returncode}): {error.stderr.decode(errors='replace').strip()}")
    except (OSError, ValueError, KeyError, subprocess.TimeoutExpired) as error:
        sys.exit(f"Replay error: {error}")
