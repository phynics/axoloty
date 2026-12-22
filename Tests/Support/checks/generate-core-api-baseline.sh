#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
mode=${1:-check}
baseline="$root/docs/api/core-1.0-public-symbols.json"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

case "$mode" in
    check|update) ;;
    *) echo "usage: generate-core-api-baseline.sh [check|update]" >&2; exit 2 ;;
esac

# `swift package dump-symbol-graph` builds every root target, including the
# opt-in Zenoh C sources, which need the zenoh-c SDK. Build only the frozen
# products and let the compiler emit the same symbol graphs. AxolotyMQTT and
# AxolotyStaticRuntime together depend on the other four Core products.
#
# The scratch directory is separate because the emission flags change every
# module's compile command. Third-party objects are reused, but first-party
# modules and all graphs start fresh: a skipped module emits no graph, and a
# graph for a removed extension must not survive.
scratch="$root/.build/api-baseline"
graphs="$scratch/symbolgraph"
rm -rf "$graphs" "$scratch/out/Intermediates.noindex/Axoloty.build"
mkdir -p "$graphs"
for product in AxolotyMQTT AxolotyStaticRuntime; do
    swift build --product "$product" \
        --scratch-path "$scratch" \
        --cache-path "$root/.swiftpm-cache" \
        --disable-automatic-resolution \
        -Xswiftc -emit-symbol-graph \
        -Xswiftc -emit-symbol-graph-dir -Xswiftc "$graphs" \
        -Xswiftc -symbol-graph-minimum-access-level -Xswiftc public \
        -Xswiftc -symbol-graph-skip-inherited-docs \
        -Xswiftc -emit-extension-block-symbols
done

python3 "$root/Tests/Support/checks/normalize-core-api-baseline.py" "$graphs" "$work/baseline.json"

if [ "$mode" = update ]; then
    cp "$work/baseline.json" "$baseline"
    printf 'Updated %s\n' "${baseline#"$root/"}"
    exit 0
fi

if [ ! -f "$baseline" ]; then
    echo "Missing API baseline: $baseline" >&2
    echo "Run make api-baseline API_BASELINE_MODE=update to create it." >&2
    exit 1
fi

if ! cmp -s "$baseline" "$work/baseline.json"; then
    diff -u "$baseline" "$work/baseline.json" || true
    echo "Core public API baseline changed; review the API and regenerate deliberately." >&2
    exit 1
fi

printf 'Core public API baseline matches %s\n' "${baseline#"$root/"}"
