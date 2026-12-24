#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
# The shared companion link must match the suite's pinned copy byte for byte.
shasum -a 256 -c script/companion-link-1.0.sha256
swift test -j 3
swift build -j 3
cli="$(swift build --show-bin-path)/neural-motion"
version="$(awk -F '"' '/public static let version = /{print $2}' Sources/Kit/Studio.swift)"
test "$("$cli" --version)" = "neural-motion $version"
example="$PWD/Examples/Sample.nmotionproject"
work="$(mktemp -d "$PWD/build/check.XXXXXXXX")"
"$cli" demo --out "$work/Sample.nmotionproject"
cmp "$example" "$work/Sample.nmotionproject"
./script/test_output_paths.sh "$cli"
"$cli" inspect "$example"
./script/test_history.sh "$cli"
"$cli" preview "$example"
"$cli" export "$example" --out "$work/Baked.nmotion"
test -s "$work/Baked.nmotion" || test -d "$work/Baked.nmotion"
./script/build_and_run.sh --build
app="$PWD/build/Build/Products/Debug/Neural Motion Studio.app"
# Compare the independent SwiftPM and Xcode products before launching the app.
"$cli" inspect "$example" > "$work/swiftpm.json"
"$app/Contents/MacOS/neural-motion" inspect "$example" > "$work/xcode.json"
cmp "$work/swiftpm.json" "$work/xcode.json"
open -n -g -a "$app" --env "STUDIO_SMOKE_RESULT=$work/render.txt" "$work/Sample.nmotionproject"
for ((i=0;i<180;i++)); do
    if test -s "$work/render.txt" && test -s "$work/render.txt.pid"; then
        pid="$(cat "$work/render.txt.pid")"
        if ! kill -0 "$pid" 2>/dev/null; then
            cat "$work/render.txt"
            grep -q 'Sample: Metal frame completed' "$work/render.txt"
            echo 'Verified test application exit.'
            exit 0
        fi
    fi
    sleep 0.5
done
echo 'Sample rendering or application shutdown timed out.' >&2
exit 1
