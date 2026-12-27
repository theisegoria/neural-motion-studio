#!/usr/bin/env python3
"""Read per-mode checks from check_recorded_exports.sh and describe regressions without hiding missing contacts."""
import hashlib
import json
import math
from pathlib import Path
import re
from statistics import mean
import sys


NETWORKS = {"projector", "stepper", "decompressor"}
HORIZONS = (20, 40, 60)


def verify_files(models, manifest):
    """Check the bytes used at export, even after moving the output directory."""
    expected = {}
    for line in manifest.read_text().splitlines():
        digest, name = line.split("  ", 1)
        # Use only known relative names. Never open paths from a saved log.
        path = Path(name)
        key = ("networks/" if path.parent.name == "networks" else "") + path.name
        if key in expected:
            raise ValueError(f"Duplicate digest for {key}")
        expected[key] = digest
    required = {"database.nmotion", "learned.nmotion", "networks/motion-vectors.json"}
    required.update(f"networks/{n}.{ext}" for n in NETWORKS for ext in ("json", "mlmodel", "onnx"))
    files = [*models.glob("*.nmotion"), *(models / "networks").iterdir()]
    actual = {p.relative_to(models).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest() for p in files}
    if not required <= actual.keys() or actual != expected:
        raise ValueError(f"Missing or changed model or test vectors in {models.name}")
    return actual


def coverage(stream, frames):
    """Retain the number of scoreable predictions at every required horizon."""
    contact = stream["contact"]
    pairs, speed = contact["pairs"], contact["referenceHorizontalMPS"]
    if (type(frames) is not int or type(pairs) is not int or not 0 < pairs <= 2 * (frames - 1)
            or type(speed) not in (int, float) or not math.isfinite(speed) or speed < 0):
        raise ValueError("Invalid reference contact coverage")
    samples = {}
    for row in stream["steering"]:
        ticks, count = row["ticks"], row["samples"]
        if (type(ticks) is not int or ticks not in HORIZONS or ticks in samples
                or type(count) is not int or count <= 0 or count != frames - ticks
                or row["undefinedFacings"] != 0):
            raise ValueError("Unscored or duplicate steering samples")
        samples[ticks] = count
    if set(samples) != set(HORIZONS):
        raise ValueError("Incomplete steering horizons")
    return dict(steeringSamples=samples, pairs=pairs, referenceHorizontalMPS=speed)


def analyze(logs, output):
    checks, rows, regressions = {}, {}, []
    playback, databases, controls = {}, {}, {}
    for subject in ("07", "08", "09"):
        for mode in ("original", "conditioned"):
            key = f"{subject}-{mode}"
            directory, models = logs/key, output/key
            run = json.loads((directory/"streamed.json").read_bytes())
            if run["format"] != "nmotion.export-holdout/1" or len(run["takes"]) != 2:
                raise ValueError("Expected two reserved takes")
            settings = run["playback"]
            if (settings != playback.setdefault(subject, settings)
                    or not 1 <= settings["interval"] <= 30 or not 0.1 <= settings["halfLife"] <= 10
                    or len(settings["weights"]) != 27 or any(not 0 <= value <= 4 for value in settings["weights"])):
                raise ValueError("Invalid or unmatched playback settings")
            comparison = json.loads((directory/"comparison.json").read_bytes())
            if (comparison["format"] != "nmotion.holdout" or comparison["playbackComplete"] is not True
                    or len(comparison["runs"]) != 1):
                raise ValueError("Missing or incomplete playback")
            fit = comparison["runs"][0]
            if [t["take"] for t in fit["takes"]] != [t["take"] for t in run["takes"]]:
                raise ValueError("Different evaluation takes in fit and export")
            audit = fit["audit"]
            files = verify_files(models, directory/"digests.txt")
            if run["databaseSHA256"] != databases.setdefault(subject, run["databaseSHA256"]):
                raise ValueError("Changed database between fit modes")
            for kind in ("database", "learned"):
                digest = files[kind+".nmotion"]
                if digest != run[kind+"SHA256"] or digest != audit[kind+"SHA256"]:
                    raise ValueError(f"Different {kind} bytes in {key}")
                if "Guided " not in (directory/(kind+".log")).read_text():
                    raise ValueError("Missing native stance test")
            core = re.findall(r"(\w+) Core ML CPU maximum absolute error ([^ ]+) on (\d+) vectors",
                              (directory/"coreml.log").read_text())
            onnx = json.loads((directory/"onnx.json").read_bytes())
            if (onnx["passed"] is not True or set(onnx["networks"]) != NETWORKS
                    or len(core) != len(NETWORKS) or {n for n, _, _ in core} != NETWORKS):
                raise ValueError("Incomplete network verification")
            for network, error, count in core:
                result = onnx["networks"][network]
                if (int(count) != 17 or result["vectors"] != 17 or result["passed"] is not True
                        or not 0 <= result["maxAbsoluteError"] < 1e-4
                        or not 0 <= float(error) < 1e-4
                        or result["sha256"] != files["networks/"+network+".onnx"]):
                    raise ValueError(f"Inconsistent coverage in {key} {network}")
            checks[key] = {"coreML": {n: float(e) for n, e, _ in core}, "onnx": onnx["networks"], "files": files}
            for index, take in enumerate(run["takes"]):
                label = f"{subject}_0{index+3}"
                ref = take["take"]
                group = rows.setdefault(label, {"reference": ref})
                if ref != group["reference"]:
                    raise ValueError("Different motion or contact labels between modes")
                control = take["database"], take["streamingDatabase"]
                if control != controls.setdefault(label, control):
                    raise ValueError("Changed database playback between fit modes")
                for controller in ("Learned", "Database"):
                    stream = take["streaming"+controller]
                    direct = take[controller.lower()]
                    counts = coverage(stream, ref["frames"])
                    if counts != group.setdefault("coverage", counts):
                        raise ValueError("Different steering or support coverage")
                    if stream["error"]["samples"] != ref["frames"] or direct["samples"] != ref["frames"]:
                        raise ValueError("Incomplete tracking")
                    values = dict(frameError=direct["meanJointMeters"], streamError=stream["error"]["meanJointMeters"],
                                  drift=stream["contact"]["horizontalMPS"], peakStep=stream["maxJointStepMeters"],
                                  height=stream["meanRootHeightErrorMeters"], pairs=stream["contact"]["pairs"],
                                  seconds=take[controller.lower()+"PlaybackSeconds"])
                    for horizon in stream["steering"]:
                        values["facing"+str(horizon["ticks"])] = horizon["meanFacingDegrees"]
                        values["trajectory"+str(horizon["ticks"])] = horizon["rmsPositionMeters"]
                    if not all(type(v) in (int, float) and math.isfinite(v) and v >= 0 for v in values.values()):
                        raise ValueError("Incomplete stance or error measurements")
                    group[mode if controller == "Learned" else mode+"Database"] = values
    for label, group in rows.items():
        for name, baseline in group["original"].items():
            candidate = group["conditioned"][name]
            if name not in ("pairs", "seconds") and candidate > baseline + 1e-6:
                regressions.append(dict(take=label, metric=name, original=baseline, conditioned=candidate))
    means = {mode: {k: mean(row[mode][k] for row in rows.values()) for k in rows["07_03"][mode]}
             for mode in ("original","conditioned","originalDatabase","conditionedDatabase")}
    return dict(frameCount=sum(row["reference"]["frames"] for row in rows.values()), checks=checks,
                takes=rows, playback=playback, perTakeMean=means, regressions=regressions, improvedWithoutRegression=not regressions
                and means["conditioned"]["streamError"] < means["original"]["streamError"])


if __name__ == "__main__":
    print(json.dumps(analyze(*map(Path,sys.argv[1:])), indent=2, allow_nan=False))
