#!/bin/bash
# Optional argument: an already built Release neural-motion executable.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
exec 3>&1
ulimit -c 0
[[ ! -L build && ! -L build/validation ]] || exit 1
mkdir -p build/validation
available="$(df -Pk build/validation | awk 'NR==2 {print $4}')"
size="$(du -sk build/validation | cut -f1)"
# Allow 256 MiB for both model exports, samples, checkers and logs.
[[ "$available" -ge 41943040 && $((size+262144)) -lt 31457280 ]] || {
    echo "Insufficient space for the recovery survey. Available $available KiB, validation $size KiB." >&2; exit 1; }
work="$(mktemp -d "$PWD/build/validation/recovery.XXXXXXXX")"
printf 'Available %s KiB, validation %s KiB, estimated increase below 256 MiB\n' "$available" "$size" > "$work/cleanup.log"
finish() {
    local status=$? f using rc before after
    trap - EXIT
    set +e
    cat "$work/run.log" >&3
    [[ "$work" == "$PWD"/build/validation/recovery.???????? && -d "$work" && ! -L "$work" ]] || exit 1
    before="$(du -sk "$work" | cut -f1)"
    for f in "$work/recovery" "$work/survey" "$work"/*/Frames.nhof "$work"/*.raw; do
        [[ -f "$f" && ! -L "$f" && ! -L "$(dirname "$f")" ]] || continue
        using="$(lsof -t "$f" 2>&1)"
        rc=$?
        if [[ $rc == 1 && -z "$using" ]]; then
            rm -f -- "$f" && echo "Removed ${f#"$work/"}" >> "$work/cleanup.log" || status=1
        else
            echo "Preserved busy or ambiguous ${f#"$work/"}" >> "$work/cleanup.log"
        fi
    done
    after="$(du -sk "$work" | cut -f1)"
    printf 'Run folder KiB before %s after %s\n' "$before" "$after" >> "$work/cleanup.log"
    echo "Evidence: build/validation/$(basename "$work")" >&3
    exit "$status"
}
trap finish EXIT
run() {
    local cli mode suffix file pose case_dir
    if [[ $# == 1 ]]; then
        cli="$1"
    else
        swift build -c release -j 3 --product neural-motion
        cli="$(swift build -c release --show-bin-path)/neural-motion"
    fi
    clang -std=c99 -O2 -pedantic -Wall -Wextra -Werror -IRuntime Examples/recovery.c -lm -o "$work/recovery"
    clang++ -std=c++17 -x c++ -pedantic -Wall -Wextra -Werror -IRuntime -fsyntax-only Examples/recovery.c
    swiftc -swift-version 6 -O -IRuntime Runtime/MotionHandoff.swift Runtime/MotionRecovery.swift \
        Tests/Runtime/RecoverySurvey.swift -o "$work/survey"
    "$cli" getups Examples/Sample.nmotionproject --out "$work/Recovery.nmotionproject"
    cmp Examples/Recovery.nmotionproject "$work/Recovery.nmotionproject"
    "$cli" features Examples/Sample.nmotionproject --out "$work/Old.nmotiondb"
    if "$cli" recover "$work/Old.nmotiondb" --row 0 --out "$work/Legacy" > "$work/legacy.txt" 2>&1; then exit 1; fi
    grep -q 'Tag.*getup' "$work/legacy.txt"
    for mode in features train; do
        if [[ "$mode" == train ]]; then suffix=nmotion; else suffix=nmotiondb; fi
        file="$work/Recovery.$suffix"
        "$cli" "$mode" Examples/Recovery.nmotionproject --out "$file"
        for pose in prone supine left right; do
            case_dir="$work/$mode-$pose"
            "$cli" recover "$file" --pose "$pose" --out "$case_dir" >/dev/null
            "$work/recovery" "$file" "$case_dir/Input.nhof" "$work/$mode-$pose.raw"
            "$work/survey" --compare "$work/$mode-$pose.raw" "$case_dir/Frames.nhof"
            "$cli" recover "$file" --state "$case_dir/Input.nhof" --out "$case_dir-host" >/dev/null
            cmp "$case_dir-host/Frames.nhof" "$case_dir/Frames.nhof"
        done
        "$work/survey" "$file" "$work/$mode.csv"
    done
}
run "$@" > "$work/run.log" 2>&1
