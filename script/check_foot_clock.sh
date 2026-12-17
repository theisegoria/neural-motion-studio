#!/bin/bash
# End-to-end seek test for database and learned models, using only released host APIs.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$root"
cli="${1:-$root/.build/release/neural-motion}"
runtime="${2:-$root/Runtime}"
[[ -x "$cli" ]] || { echo "Build the Release CLI first, or pass its path." >&2; exit 2; }
work="$(mktemp -d "${TMPDIR:-/tmp}/motion-foot-clock.XXXXXXXX")"
cleanup_clock() {
    if [[ "$work" == */motion-foot-clock.???????? && -d "$work" && ! -L "$work" ]]; then
        rm -rf -- "$work"
    fi
}
trap cleanup_clock EXIT
"$cli" demo --out "$work/whole.nmotionproject" > /dev/null
"$cli" features "$work/whole.nmotionproject" --out "$work/whole.nmotiondb"
from="$work/whole.nmotionproject"
for interval in 26:84 111:149 180:209 265:302 327:357; do
    to="$work/mark-${interval%:*}.nmotionproject"
    "$cli" tags "$from" --mark step "${interval%:*}" "${interval#*:}" --out "$to" > /dev/null
    from="$to"
done
source="$work/steps.nmotionproject"
clock="$work/steps.nmclock"
guide="$work/steps.nmguide"
"$cli" tags "$from" --only step --out "$source" > /dev/null
"$cli" features "$source" --out "$work/database.nmotion"
"$cli" train "$source" --out "$work/learned.nmotion"
"$cli" train "$source" --out "$work/conditioned.nmotion" --conditioned
"$cli" foot-clock "$source" --out "$clock"
"$cli" stance-guide "$source" --out "$guide"
cc -O2 -Wall -Wextra -Werror -std=c99 "$runtime/example.c" -lm -o "$work/host"
swiftc -O -I "$runtime" "$runtime/MotionRuntime.swift" Tests/Runtime/FootClock.swift -o "$work/swift-host"
for model in database learned conditioned; do
    echo "$model"
    "$work/host" "$work/$model.nmotion" "$guide" "$clock"
    "$work/swift-host" "$work/whole.nmotiondb" "$work/$model.nmotion" "$clock" "$guide"
done
