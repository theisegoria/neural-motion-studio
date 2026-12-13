#!/bin/bash
# Optional argument: an already-built Release neural-motion executable.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
[[ ! -L build && ! -L build/validation ]] || exit 1
mkdir -p build/validation
available="$(df -Pk build/validation | awk 'NR==2 {print $4}')"
size="$(du -sk build/validation | cut -f1)"
if [[ "$available" -lt 41943040 || $((size+65536)) -ge 31457280 ]]; then
    echo "Insufficient space. Available $available KiB, validation $size KiB." >&2
    exit 1
fi
if [[ $# == 1 ]]; then
    cli="$1"
else
    swift build -c release -j 3 --product neural-motion
    cli="$(swift build -c release --show-bin-path)/neural-motion"
fi
out="$(mktemp -d "$PWD/build/validation/plants.XXXXXXXX")"
printf 'Available %s KiB, validation %s KiB, estimated increase below 64 MiB\n' "$available" "$size" > "$out/disk.log"
echo "Evidence in build/validation/$(basename "$out")"
finish() {
    local status=$?
    trap - EXIT
    du -sk "$out" >> "$out/disk.log"
    echo "Retained projects, model exports, reports and checksums. No executable or frame dumps created." >> "$out/disk.log"
    exit "$status"
}
trap finish EXIT
sample=Examples/Sample.nmotionproject
rig=Examples/LongLegs.json
"$cli" clean "$sample" --out "$out/Clean.nmotionproject" > "$out/Clean.json"
"$cli" retarget "$sample" "$rig" --out "$out/Direct.nmotionproject" > "$out/Direct.json"
"$cli" retarget "$out/Clean.nmotionproject" "$rig" --out "$out/LongLegs.nmotionproject" > "$out/LongLegs.json"
field() { plutil -extract "$1" raw "$2"; }
for name in Clean Direct; do
    prefix=""
    if [[ "$name" == Direct ]]; then prefix=plants.; fi
    report="$out/$name.json"
    [[ "$(field "${prefix}contactPairs" "$report")" == 140 && "$(field "${prefix}unreachableFrames" "$report")" == 0 ]]
    field "${prefix}afterSpatialMetersPerSecond" "$report" | awk '{exit !($1>=0 && $1<0.005)}'
done
printf 'fixture\tcontroller\traw_m_s\tlocked_m_s\tspatial_m_s\tpeak_step_m\tlocked_peak_step_m\tmax_drop_m\tknee_deg\tlocked_knee_deg\tlimited\n' > "$out/summary.tsv"
for name in Switchback LongLegs; do
    project="$out/$name.nmotionproject"
    if [[ "$name" == Switchback ]]; then project="$sample"; fi
    locked="$out/$name-locked.nmotionproject"
    report="$out/$name-evaluation.json"
    "$cli" lock-feet "$project" --out "$locked"
    "$cli" evaluate "$locked" > "$report"
    [[ "$(field contactPairs "$report")" == 140 ]]
    for path in database learned runtimeDatabase runtimeLearned; do
        printf '%s\t%s' "$name" "$path" >> "$out/summary.tsv"
        for key in PlantSlipMetersPerSecond LockedSlipMetersPerSecond LockedSpatialSlipMetersPerSecond \
                   MaxStepMeters LockedMaxStepMeters LockedRootDropMeters MaxKneeChangeDegrees LockedMaxKneeChangeDegrees LimitedFootFrames; do
            printf '\t%s' "$(field "$path$key" "$report")" >> "$out/summary.tsv"
        done
        printf '\n' >> "$out/summary.tsv"
    done
    for mode in features train; do
        a="$out/$name-$mode.nmotion"
        b="$out/$name-$mode-locked.nmotion"
        "$cli" "$mode" "$project" --out "$a"
        "$cli" "$mode" "$locked" --out "$b"
        cmp "$a" "$b"
        (cd "$out" && shasum -a 256 "$(basename "$a")" "$(basename "$b")") >> "$out/exports.sha256"
    done
done
cat "$out/summary.tsv"
awk -F'\t' 'NR>1 && !($3>0 && $4>=0 && $4<0.005 && $5>=0 && $5<0.005 && $7<$6+0.02 && $11==0) {bad=1}
           END {exit bad || NR!=9}' "$out/summary.tsv"
