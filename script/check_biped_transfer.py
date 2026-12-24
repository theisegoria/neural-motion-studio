#!/usr/bin/env python3
"""Exercise each standalone command in an empty folder with real takes and the bundled demo."""
import argparse
import hashlib
import json
import subprocess
from pathlib import Path

BODIES = ("humanoid", "humanoid-minimal", "humanoid-heavy", "humanoid-realistic", "humanoid-fingered")


def verify(motion, biped, projects, out):
    def run(*args, code=0):
        result = subprocess.run(args, cwd=out, capture_output=True, text=True)
        if result.returncode != code:
            raise ValueError(f"{args} returned {result.returncode}. {result.stderr} {result.stdout}")
        return result.stdout

    out.mkdir(parents=True, exist_ok=False)
    example = out / "Switchback.nmotionproject"
    run(motion, "demo", "--out", example)
    results = []
    for name, source, cycle in (("Switchback", example, (24, 78)),
                                ("07_01", projects / "07_01.nmotionproject", (20, 87)),
                                ("03_01", projects / "03_01.nmotionproject", None)):
        reference = out / (name + ".nbref")
        run(motion, "biped", source, "--out", reference)
        report = json.loads(run(motion, "biped-check", reference))
        tested = report.get("cycle")
        if (report["status"] == "ready") != bool(cycle) or (cycle and (tested["first"], tested["next"]) != cycle):
            raise ValueError(f"Unexpected stride in {name}: {report}")
        source_bytes = reference.read_bytes()
        for body in BODIES:
            replay, draft = (out / f"{name}-{body}-{kind}" for kind in ("replay", "draft"))
            receipt = run(biped, "reference", reference, "--out", replay, "--character", body)
            config = json.loads((replay / "run.json").read_bytes())
            if config["character"]["builtIn"]["name"] != body or (replay/"reference.nbref").read_bytes() != source_bytes:
                raise ValueError("Incorrect replay binding")
            index = json.loads((replay / "recording.nbframes.index.json").read_bytes())
            if sum(item["packetCount"] for item in index["segments"]) != report["frames"]:
                raise ValueError("Truncated replay")
            text = run(biped, "reference", reference, "--draft", draft, "--character", body, code=0 if cycle else 1)
            if cycle:
                expected = f"frames {cycle[0]} and {cycle[1]}."
                if expected not in receipt or expected not in text:
                    raise ValueError("Biped selected a different stride")
                saved = json.loads((draft / "run.json").read_bytes())
                if (saved["character"] != config["character"] or not saved["environment"]["referenceStride"]["samples"]
                        or "referenceStride" in config["environment"] or (draft/"reference.nbref").exists()):
                    raise ValueError("Draft is missing its independent objective")
                run(biped, "inspect", draft, "--json")
            elif draft.exists() or "Stride between" in receipt:
                raise ValueError("A replay-only motion produced a draft")
            results.append(dict(name=name, character=body, cycle=cycle, frames=report["frames"],
                                sourceSHA256=hashlib.sha256(source_bytes).hexdigest(),
                                **{k: config["ppo"]["network"][k] for k in ("observationCount", "actionCount")}))
        if reference.read_bytes() != source_bytes:
            raise ValueError("Import changed the recording")
    (out / "report.json").write_text(json.dumps(results, indent=2) + "\n")
    print(f"Verified {len(results)} replays and {sum(bool(r['cycle']) for r in results)} standalone drafts.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for field in ("motion", "biped", "projects", "out"):
        parser.add_argument(field, type=Path)
    args = parser.parse_args()
    verify(*(v.resolve() for v in vars(args).values()))
