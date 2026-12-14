#!/bin/bash
# Exercise a phone take from verified import through the game-facing readers.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -eq 1 ]]; then
    cli="$1"
else
    swift build -c release -j 3 --product neural-motion
    cli="$(swift build -c release --show-bin-path)/neural-motion"
fi
work="$(mktemp -d "${TMPDIR:-/tmp}/motion-capture.XXXXXXXX")"
cleanup() {
    if [[ "$work" == */motion-capture.???????? && -d "$work" ]]; then rm -rf -- "$work"; fi
}
trap cleanup EXIT
take="$PWD/iOS/Fixtures/walk.motioncapture"
project="$work/Walk.nmotionproject"
shasum -a 256 -c --quiet script/companion-link-1.0.sha256
"$cli" import-capture "$take" --project "$project" > "$work/import.json"
"$cli" history verify "$project"
cmp "$take/manifest.json" "$work/captures/walk.motioncapture/manifest.json"
"$cli" capture-report "$take" --out "$work/capture.jsonl" > "$work/quality.json"
test "$(plutil -extract trackedFrames raw "$work/quality.json")" = 120
test "$(plutil -extract contactCount raw "$work/quality.json")" = 5
test "$(wc -l < "$work/capture.jsonl")" -eq 5
"$cli" fit-mode "$project" --conditioned --out "$work/Conditioned.nmotionproject"
"$cli" export "$project" --out "$work/database.nmotion"
"$cli" train "$work/Conditioned.nmotionproject" --out "$work/conditioned.nmotion"
"$cli" networks "$work/Conditioned.nmotionproject" --out "$work/networks"
clang -std=c99 -O2 -Wall -Wextra -Werror Runtime/example.c -o "$work/reader"
"$work/reader" "$work/database.nmotion"
"$work/reader" "$work/conditioned.nmotion"
swiftc -O -I Runtime Runtime/MotionRuntime.swift Runtime/check_coreml.swift -o "$work/verify"
"$work/verify" "$work/database.nmotion" "$work/conditioned.nmotion" "$work/networks"
echo 'Verified synthetic take, capture quality, history and conditioned runtime exports.'
