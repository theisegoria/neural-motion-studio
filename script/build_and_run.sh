#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scheme='NeuralMotionStudio'
name='Neural Motion Studio'
mode=${1:-run}
case "$mode" in
  run|--verify|--debug|--logs|--telemetry|--build) ;;
  *) echo "usage: $0 [--build|--verify|--debug|--logs|--telemetry]" >&2; exit 2 ;;
esac
xcodebuild -project "$scheme.xcodeproj" -scheme "$scheme" -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath "$PWD/build" -quiet build
app="$PWD/build/Build/Products/Debug/$name.app"
case "$mode" in
  --build) echo "$app" ;;
  --debug) exec lldb "$app/Contents/MacOS/$name" ;;
  --verify)
    open -n -g "$app" "$PWD/Examples/Sample.nmotionproject"
    for ((i=0;i<20;i++)); do
      if pgrep -f -q "$app/Contents/MacOS/$name"; then echo "$name is running"; exit 0; fi
      sleep 0.5
    done
    echo "Could not confirm launch" >&2; exit 1 ;;
  --logs|--telemetry)
    open "$app"
    exec /usr/bin/log stream --level info --predicate "process == '$name'" ;;
  *) open "$app" ;;
esac
