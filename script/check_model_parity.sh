#!/bin/bash
# Compare two already built neural-motion binaries on the same machine.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
if [[ $# -ne 2 || ! -x "$1" || ! -x "$2" ]]; then
    echo "Usage: $0 <first-neural-motion> <second-neural-motion>" >&2
    exit 2
fi
first="$1"
second="$2"
work="$(mktemp -d "${TMPDIR:-/tmp}/motion-parity.XXXXXXXX")"
cleanup_motion_parity() {
    if [[ "$work" == */motion-parity.???????? && -d "$work" && ! -L "$work" ]]; then
        rm -rf -- "$work"
    fi
}
trap cleanup_motion_parity EXIT
"$first" demo --out "$work/Switchback.nmotionproject"
"$first" tags "$work/Switchback.nmotionproject" --mark turn 40 99 --out "$work/A.nmotionproject"
"$first" tags "$work/A.nmotionproject" --mark turn 180 239 --out "$work/B.nmotionproject"
"$first" tags "$work/B.nmotionproject" --only turn --out "$work/Turns.nmotionproject"
clip="$root/Examples/Blender/Walk.glb"
"$first" import "$clip" "$clip" --out "$work/Blender.nmotionproject"
"$first" tags "$work/Blender.nmotionproject" --mark walk 20 159 --out "$work/Marked.nmotionproject"
"$first" tags "$work/Marked.nmotionproject" --only walk --out "$work/Walking.nmotionproject"
for name in Switchback Turns Walking; do
    project="$work/$name.nmotionproject"
    for mode in database original conditioned; do
        echo "Checking $name ($mode)"
        index=0
        for cli in "$first" "$second"; do
            file="$work/$index.nmotion"
            case "$mode" in
                database) "$cli" features "$project" --out "$file" ;;
                original) "$cli" train "$project" --out "$file" ;;
                conditioned) "$cli" train "$project" --out "$file" --conditioned ;;
            esac
            index=$((index+1))
        done
        cmp "$work/0.nmotion" "$work/1.nmotion"
    done
done
echo "All nine exports match byte for byte."
