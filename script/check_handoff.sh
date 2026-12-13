#!/bin/bash
# Optional argument: an already built Release neural-motion CLI.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
exec 3>&1
[[ ! -L build && ! -L build/validation ]] || exit 1
mkdir -p build/validation
work="$(mktemp -d "$PWD/build/validation/handoff.XXXXXXXX")"
finalize() {
    local status=$? before after file using rc
    trap - EXIT
    set +e
    cat "$work/run.log" >&3
    [[ "$work" == "$PWD"/build/validation/handoff.???????? && -d "$work" && ! -L "$work" ]] || exit 1
    before="$(du -sk "$work" | cut -f1)"
    for file in "$work/handoff" "$work/parity"; do
        [[ -f "$file" && ! -L "$file" ]] || continue
        using="$(lsof -t "$file" 2>&1)"
        rc=$?
        if [[ $rc == 1 && -z "$using" ]]; then
            rm -f -- "$file" && echo "Removed $(basename "$file")" >> "$work/cleanup.log" || status=1
        else
            echo "Preserved busy or unverified $(basename "$file")" >> "$work/cleanup.log"
        fi
    done
    after="$(du -sk "$work" | cut -f1)"
    printf 'Run folder KiB before %s after %s\n' "$before" "$after" >> "$work/cleanup.log"
    echo "Evidence: build/validation/$(basename "$work")" >&3
    exit "$status"
}
trap finalize EXIT
check_handoff() {
    local cli project name
    if [[ $# == 1 ]]; then
        cli="$1"
    else
        swift build -c release -j 3 --product neural-motion
        cli="$(swift build -c release --show-bin-path)/neural-motion"
    fi
    clang -std=c99 -O2 -pedantic -Wall -Wextra -Werror -IRuntime Examples/handoff.c -lm -o "$work/handoff"
    clang++ -std=c++17 -x c++ -pedantic -Wall -Wextra -Werror -IRuntime -fsyntax-only Examples/handoff.c
    swiftc -swift-version 6 -O -IRuntime Runtime/MotionHandoff.swift Tests/Runtime/HandoffParity.swift -o "$work/parity"
    "$cli" clean Examples/Sample.nmotionproject --out "$work/clean.nmotionproject" >/dev/null
    "$cli" retarget "$work/clean.nmotionproject" Examples/LongLegs.json --out "$work/long.nmotionproject" >/dev/null
    for project in Examples/Sample.nmotionproject "$work/long.nmotionproject"; do
        name="$(basename "$project" .nmotionproject)"
        "$cli" features "$project" --out "$work/$name.nmotiondb"
        "$cli" train "$project" --out "$work/$name.nmotion"
        "$work/handoff" "$work/$name.nmotiondb" "$work/$name-db.nhof"
        "$work/handoff" "$work/$name.nmotion" "$work/$name-net.nhof"
    done
    "$work/parity" "$work"/*.nhof
}
check_handoff "$@" > "$work/run.log" 2>&1
