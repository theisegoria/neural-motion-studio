#!/usr/bin/env python3
"""Check all three exported networks against Swift outputs using the CPU provider."""
import argparse
import hashlib
import json
from pathlib import Path

import numpy as np
import onnx
import onnxruntime as ort


def verify(directory):
    samples = json.loads((directory / "motion-vectors.json").read_text())
    results = {}
    options = ort.SessionOptions()
    options.intra_op_num_threads = 1
    for name in ("projector", "stepper", "decompressor"):
        path = directory / (name + ".onnx")
        payload = path.read_bytes()
        onnx.checker.check_model(onnx.load_model_from_string(payload), full_check=True)
        session = ort.InferenceSession(payload, options, providers=["CPUExecutionProvider"])
        rows = [json.loads((directory / (name + ".json")).read_text()), *samples[name]]
        if len(rows) < 2:
            raise ValueError("Missing motion samples for " + name)
        worst = 0.0
        for row in rows:
            x = np.asarray([row["x"]], dtype=np.float32)
            expected = np.asarray([row["y"]], dtype=np.float32)
            output = session.run(["y"], {"x": x})[0]
            if output.shape != expected.shape or not all(np.isfinite(a).all() for a in (x, expected, output)):
                raise ValueError("Invalid shape or nonfinite output for " + name)
            worst = max(worst, float(np.max(np.abs(expected - output))))
        results[name] = dict(maxAbsoluteError=worst, vectors=len(rows), passed=worst < 1e-4,
                             sha256=hashlib.sha256(payload).hexdigest())
    return dict(backend="CPUExecutionProvider", runtime=ort.__version__, networks=results,
                passed=all(item["passed"] for item in results.values()))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    report = verify(parser.parse_args().directory)
    print(json.dumps(report, indent=2, sort_keys=True, allow_nan=False))
    raise SystemExit(0 if report["passed"] else 1)
