#!/bin/bash
# Exercise the actual executable, including argument handling and filesystem aliases.
set -euo pipefail
cd "$(dirname "$0")/.."
cli="${1:?Pass the built neural-motion executable}"
work="$(mktemp -d "${TMPDIR:-/tmp}/motion-outputs.XXXXXXXX")"
cleanup_outputs() {
    if [[ "$work" == */motion-outputs.???????? && -d "$work" && ! -L "$work" ]]; then
        rm -rf -- "$work"
    fi
}
trap cleanup_outputs EXIT
mkdir "$work/actual"
source_file="$work/actual/Source.nmotionproject"
cp Examples/History.nmotionproject "$source_file"
ln "$source_file" "$work/hardlink"
ln -s "$source_file" "$work/symlink"
ln -s "$work/actual" "$work/alias"
for destination in "$source_file" "$work/hardlink" "$work/symlink" "$work/alias/Source.nmotionproject"; do
    if "$cli" demo --out "$destination" >"$work/result" 2>&1; then
        echo "Demo replaced an existing path: $destination" >&2
        exit 1
    fi
    if "$cli" export "$source_file" --out "$destination" >"$work/result" 2>&1; then
        echo "Export accepted its source as the output: $destination" >&2
        exit 1
    fi
    cmp Examples/History.nmotionproject "$source_file"
    [[ "$source_file" -ef "$destination" ]]
done
[[ -L "$work/symlink" && -L "$work/alias" ]]
"$cli" demo --out "$work/Example.nmotionproject" >/dev/null
cmp Examples/Sample.nmotionproject "$work/Example.nmotionproject"
"$cli" export "$work/Example.nmotionproject" --out "$work/Example.nmotion" >/dev/null
test -s "$work/Example.nmotion"
echo "Verified new demo and export files, existing projects and three kinds of linked paths."
