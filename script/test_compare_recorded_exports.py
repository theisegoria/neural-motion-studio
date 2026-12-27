"""Regression checks for the recorded export comparison. No recordings required."""
import hashlib
from pathlib import Path
import tempfile
import unittest

from compare_recorded_exports import NETWORKS, coverage, verify_files


def stream():
    return {"contact": {"pairs": 14, "referenceHorizontalMPS": 0.42},
            "steering": [{"ticks": t, "samples": 64 - t, "undefinedFacings": 0}
                         for t in (20, 40, 60)]}


class ComparisonTests(unittest.TestCase):
    def test_short_take_keeps_actual_denominators(self):
        result = coverage(stream(), 64)
        self.assertEqual(result["steeringSamples"], {20: 44, 40: 24, 60: 4})
        self.assertEqual(result["pairs"], 14)

    def test_missing_duplicate_and_unscored_horizons_are_rejected(self):
        rows = stream()["steering"]
        for changed in [[], rows[:-1], [*rows, rows[-1]], rows[:2] + [rows[0]],
                        rows[:2] + [dict(rows[2], samples=0)],
                        rows[:2] + [dict(rows[2], undefinedFacings=1)]]:
            with self.subTest(rows=changed), self.assertRaises(ValueError):
                coverage(dict(stream(), steering=changed), 64)

    def test_invalid_support_is_rejected(self):
        for field, value in [("pairs", 0), ("pairs", True), ("pairs", 127),
                             ("referenceHorizontalMPS", float("nan"))]:
            case = stream()
            case["contact"][field] = value
            with self.subTest(field=field, value=value), self.assertRaises(ValueError):
                coverage(case, 64)

    def test_relocated_exports_still_require_the_exact_model_and_vectors(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            models = root / "export copy"
            (models / "networks").mkdir(parents=True)
            files = ["database.nmotion", "learned.nmotion", "networks/motion-vectors.json"]
            files.extend(f"networks/{name}.{ext}" for name in NETWORKS for ext in ("json", "mlmodel", "onnx"))
            manifest = root / "digests.txt"
            with manifest.open("w") as log:
                for name in files:
                    data = name.encode()
                    (models / name).write_bytes(data)
                    print(f"{hashlib.sha256(data).hexdigest()}  /old location/{name}", file=log)
            self.assertEqual(set(verify_files(models, manifest)), set(files))
            for name in files:
                (models / name).write_bytes(b"edited")
                with self.subTest(name=name), self.assertRaises(ValueError):
                    verify_files(models, manifest)
                (models / name).write_bytes(name.encode())
            with manifest.open("a") as log:
                print("a" * 64 + "  /unrelated/learned.nmotion", file=log)
            with self.assertRaisesRegex(ValueError, "Duplicate"):
                verify_files(models, manifest)


if __name__ == "__main__":
    unittest.main()
