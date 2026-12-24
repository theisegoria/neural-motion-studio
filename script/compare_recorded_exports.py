#!/usr/bin/env python3
"""Read per-mode checks from check_recorded_exports.sh and describe regressions without hiding missing contacts."""
import hashlib
import json
import math
from pathlib import Path
import re
from statistics import mean
import sys


def analyze(logs, output):
    checks, rows, regressions = {}, {}, []
    playback = {}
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
            audit = json.loads((directory/"comparison.json").read_bytes())["runs"][0]["audit"]
            for kind in ("database", "learned"):
                digest = hashlib.sha256((models/(kind+".nmotion")).read_bytes()).hexdigest()
                if digest != run[kind+"SHA256"] or digest != audit[kind+"SHA256"]:
                    raise ValueError(f"Different {kind} bytes in {key}")
                if "Guided " not in (directory/(kind+".log")).read_text():
                    raise ValueError("Missing native stance test")
            core = re.findall(r"(\w+) Core ML CPU maximum absolute error ([^ ]+) on (\d+) vectors",
                              (directory/"coreml.log").read_text())
            onnx = json.loads((directory/"onnx.json").read_bytes())
            names = {"projector", "stepper", "decompressor"}
            if not onnx["passed"] or set(onnx["networks"]) != names or {n for n, _, _ in core} != names:
                raise ValueError("Incomplete network verification")
            for network, error, count in core:
                result = onnx["networks"][network]
                if (int(count) != 17 or result["vectors"] != 17 or not result["passed"]
                        or not 0 <= float(error) < 1e-4
                        or result["sha256"] != hashlib.sha256((models/"networks"/(network+".onnx")).read_bytes()).hexdigest()):
                    raise ValueError(f"Inconsistent coverage in {key} {network}")
            checks[key] = {"coreML": {n: float(e) for n, e, _ in core}, "onnx": onnx["networks"]}
            for index, take in enumerate(run["takes"]):
                label = f"{subject}_0{index+3}"
                ref = take["take"]
                group = rows.setdefault(label, {"reference": ref})
                if ref != group["reference"]:
                    raise ValueError("Different motion or contact labels between modes")
                for controller in ("Learned", "Database"):
                    stream = take["streaming"+controller]
                    direct = take[controller.lower()]
                    if stream["error"]["samples"] != ref["frames"] or direct["samples"] != ref["frames"]:
                        raise ValueError("Incomplete tracking")
                    values = dict(frameError=direct["meanJointMeters"], streamError=stream["error"]["meanJointMeters"],
                                  drift=stream["contact"]["horizontalMPS"], peakStep=stream["maxJointStepMeters"],
                                  height=stream["meanRootHeightErrorMeters"], pairs=stream["contact"]["pairs"],
                                  seconds=take[controller.lower()+"PlaybackSeconds"])
                    for horizon in stream["steering"]:
                        if horizon["undefinedFacings"] or horizon["samples"] != ref["frames"]-horizon["ticks"]:
                            raise ValueError("Unscored steering samples")
                        values["facing"+str(horizon["ticks"])] = horizon["meanFacingDegrees"]
                        values["trajectory"+str(horizon["ticks"])] = horizon["rmsPositionMeters"]
                    if not all(v is not None and math.isfinite(v) and v >= 0 for v in values.values()) or not values["pairs"]:
                        raise ValueError("Incomplete stance or error measurements")
                    group[mode if controller == "Learned" else mode+"Database"] = values
    for label, group in rows.items():
        if len({group[k]["pairs"] for k in ("original","conditioned","originalDatabase","conditionedDatabase")}) != 1:
            raise ValueError("Different support masks")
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
