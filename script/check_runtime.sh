#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
work="$(mktemp -d "$PWD/build/parity.XXXXXXXX")"
swift build -c release --product neural-motion
cli="$(swift build -c release --show-bin-path)/neural-motion"
"$cli" demo --out "$work/walk.nmotionproject"
"$cli" train "$work/walk.nmotionproject" --out "$work/learned.nmotion"
"$cli" export "$work/walk.nmotionproject" --out "$work/database.nmotion"
clang -std=c99 -O2 -Wall -Wextra -Werror Runtime/example.c -o "$work/example"
"$work/example" "$work/database.nmotion"
"$work/example" "$work/learned.nmotion"
"$cli" evaluate "$work/walk.nmotionproject"
"$cli" networks "$work/walk.nmotionproject" --out "$work/networks"
swiftc -O -I Runtime Runtime/MotionRuntime.swift Runtime/check_coreml.swift -o "$work/verify"
"$work/verify" "$work/database.nmotion" "$work/learned.nmotion" "$work/networks"
