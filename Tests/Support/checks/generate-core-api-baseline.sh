#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# Inspect the public symbols of the six frozen Core products.
#   check     compare them with the checked-in inventory
#   update    rewrite the checked-in inventory
#   released  fail if a symbol of the last release was removed or changed

set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
mode=${1:-check}
inventory=docs/api/core-1.0-public-symbols.json
baseline="$root/$inventory"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

case "$mode" in
    check|update|released) ;;
    *) echo "usage: generate-core-api-baseline.sh [check|update|released]" >&2; exit 2 ;;
esac

cd "$root"

# These are the arguments of the canonical `build` node, so this step does
# nothing when that node has already run.
swift build -Xswiftc -warnings-as-errors --cache-path .swiftpm-cache --disable-automatic-resolution

# AxolotyMQTT imports NIO, whose C modules the extractor must find.
c_modules=$(find .build/checkouts/*/Sources -path '*/include/module.modulemap' -printf '-I %h ')
target=$(swift -print-target-info | python3 -c 'import json, sys; print(json.load(sys.stdin)["target"]["triple"])')
mkdir "$work/graphs"
for module in Axoloty AxolotyWire AxolotyProtocol AxolotyObjectModel AxolotyStaticRuntime AxolotyMQTT; do
    # shellcheck disable=SC2086
    swift symbolgraph-extract -module-name "$module" -target "$target" \
        -I .build/debug $c_modules \
        -minimum-access-level public -skip-inherited-docs -emit-extension-block-symbols \
        -output-dir "$work/graphs"
done
python3 Tests/Support/checks/normalize-core-api-baseline.py "$work/graphs" "$work/baseline.json"

case "$mode" in
    update)
        cp "$work/baseline.json" "$baseline"
        printf 'Updated %s\n' "$inventory"
        ;;
    released)
        tag=$(git describe --tags --abbrev=0 --match 'v[0-9]*' --exclude '*-*') || {
            echo "No release tag found. Run: git fetch --tags https://github.com/phynics/axoloty.git" >&2
            echo "In a shallow clone, add --unshallow." >&2
            exit 1
        }
        git show "$tag:$inventory" >"$work/released.json"
        python3 Tests/Support/checks/compare-core-api-release.py "$tag" "$work/released.json" "$work/baseline.json"
        ;;
    check)
        if ! diff -u "$baseline" "$work/baseline.json"; then
            echo "The public Core API differs from $inventory." >&2
            echo "Review the change, then run make api-baseline API_BASELINE_MODE=update." >&2
            exit 1
        fi
        printf 'The public Core API matches %s\n' "$inventory"
        ;;
esac
