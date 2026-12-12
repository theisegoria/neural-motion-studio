#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
swift test -j 3
swift build -j 3
cli="$(swift build --show-bin-path)/neural-motion"
example="$PWD/Examples/Sample.nmotionproject"
work="$(mktemp -d "$PWD/build/check.XXXXXXXX")"
"$cli" demo --out "$work/Sample.nmotionproject"
cmp "$example" "$work/Sample.nmotionproject"
"$cli" inspect "$example"
"$cli" preview "$example"
"$cli" export "$example" --out "$work/Baked.nmotion"
test -s "$work/Baked.nmotion" || test -d "$work/Baked.nmotion"
./script/build_and_run.sh --build
app="$PWD/build/Build/Products/Debug/Neural Motion Studio.app"
open -n -g --env "STUDIO_SMOKE_RESULT=$work/render.txt" "$app" "$example"
for ((i=0;i<120;i++)); do
    if test -s "$work/render.txt"; then
        cat "$work/render.txt"
        grep -q 'Sample: Metal frame completed' "$work/render.txt"
        exit 0
    fi
    sleep 0.5
done
echo 'No Metal frame received from the sample document.' >&2
exit 1
