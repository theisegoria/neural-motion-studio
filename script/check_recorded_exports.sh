#!/bin/bash
# Verify both fit modes against the local CMU project split. Output folders must be new.
set -euo pipefail
if [[ $# != 5 ]]; then
    echo 'Usage: check_recorded_exports.sh RELEASE_CLI ONNX_PYTHON PROJECTS MODEL_FOLDER REPORT_FOLDER' >&2
    exit 2
fi
cli=$1
py=$2
takes=$3
out=$4
report=$5
mkdir "$out" "$report"
root="$(cd "$(dirname "$0")/.." && pwd -P)"
tools="$out/verification-tools"
mkdir "$tools"
clang -std=c99 -O2 -Wall -Wextra -Werror "$root/Runtime/example.c" -o "$tools/example"
swiftc -O -I "$root/Runtime" "$root/Runtime/MotionRuntime.swift" "$root/Runtime/check_coreml.swift" -o "$tools/verify"
for body in 07 08 09; do
  for mode in original conditioned; do
    dir="$out/$body-$mode"
    logs="$report/$body-$mode"
    mkdir "$dir" "$logs"
    fit="$takes/$body-fit.nmotionproject"
    if [[ "$mode" = conditioned ]]; then
        "$cli" fit-mode "$fit" --conditioned --out "$dir/fit.nmotionproject"
        fit="$dir/fit.nmotionproject"
    fi
    "$cli" features "$fit" --out "$dir/database.nmotion"
    "$cli" train "$fit" --out "$dir/learned.nmotion"
    "$cli" networks "$fit" --out "$dir/networks"
    "$cli" foot-clock "$fit" --out "$dir/steps.nmclock"
    "$cli" stance-guide "$fit" --out "$dir/stance.nmguide"
    shasum -a 256 "$dir"/*.nmotion "$dir"/networks/* > "$logs/digests.txt"
    "$cli" holdout --exports "$dir/database.nmotion" "$dir/learned.nmotion" "$fit" "$takes/${body}_03.nmotionproject" "$takes/${body}_04.nmotionproject" > "$logs/streamed.json"
    "$cli" holdout "$fit" "$takes/${body}_03.nmotionproject" "$takes/${body}_04.nmotionproject" > "$logs/comparison.json"
    for kind in database learned; do
        "$tools/example" "$dir/$kind.nmotion" "$dir/stance.nmguide" "$dir/steps.nmclock" > "$logs/$kind.log"
    done
    "$tools/verify" "$dir/database.nmotion" "$dir/learned.nmotion" "$dir/networks" > "$logs/coreml.log"
    "$py" "$root/script/check_onnx.py" "$dir/networks" > "$logs/onnx.json"
    echo "Verified $body $mode"
  done
done
"$py" "$root/script/compare_recorded_exports.py" "$report" "$out" > "$report/summary.json"
echo "Comparison saved to $report/summary.json"
