#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# Inspect the public symbols of the six frozen Core products, or of AxolotyZenoh.
#   check     compare them with the checked-in inventory
#   update    rewrite the checked-in inventory
#   released  fail if a symbol of the last release was removed or changed
#
# "zenoh" needs the pinned zenoh-c archive. `axoloty-tool zenoh api-baseline`
# provides it and calls this script.

set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
mode=${1:-check}
products=${2:-core}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

usage() {
    echo "usage: generate-core-api-baseline.sh [check|update|released] [core|zenoh]" >&2
    exit 2
}

case "$mode" in
    check|update|released) ;;
    *) usage ;;
esac

cd "$root"

case "$products" in
    core)
        inventory=docs/api/core-1.0-public-symbols.json
        modules="Axoloty AxolotyWire AxolotyProtocol AxolotyObjectModel AxolotyStaticRuntime AxolotyMQTT"
        scratch=.build
        update_command="make api-baseline API_BASELINE_MODE=update"
        # These are the arguments of the canonical `build` node, so this step does
        # nothing when that node has already run.
        swift build -Xswiftc -warnings-as-errors --cache-path .swiftpm-cache --disable-automatic-resolution
        ;;
    zenoh)
        inventory=docs/api/zenoh-public-symbols.json
        modules=AxolotyZenoh
        # The build directory of the `zenoh-offline-package` node.
        scratch=.build/zenoh-offline/swift
        update_command='make axoloty-tool AXOLOTY_TOOL_ARGS="zenoh api-baseline update"'
        swift build --traits Zenoh --target AxolotyZenoh \
            --scratch-path "$scratch" --cache-path .swiftpm-cache --disable-automatic-resolution
        ;;
    *) usage ;;
esac

# The extractor must find the C modules, such as those of NIO for AxolotyMQTT.
c_modules=$(find "$scratch"/checkouts/*/Sources -path '*/include/module.modulemap' -printf '-I %h ')
if [ "$products" = zenoh ]; then
    # SwiftPM keeps the module map of the façade in its own build state.
    mkdir "$work/CAxolotyZenoh"
    cat >"$work/CAxolotyZenoh/module.modulemap" <<EOF_MAP
module CAxolotyZenoh {
    header "$root/Packages/AxolotyZenoh/Sources/CAxolotyZenoh/include/axoloty_zenoh.h"
    export *
}
EOF_MAP
    c_modules="$c_modules -I $work/CAxolotyZenoh"
fi
target=$(swift -print-target-info | python3 -c 'import json, sys; print(json.load(sys.stdin)["target"]["triple"])')
mkdir "$work/graphs"
for module in $modules; do
    # shellcheck disable=SC2086
    swift symbolgraph-extract -module-name "$module" -target "$target" \
        -I "$scratch/debug" $c_modules \
        -minimum-access-level public -skip-inherited-docs -emit-extension-block-symbols \
        -output-dir "$work/graphs"
done
python3 Tests/Support/checks/normalize-core-api-baseline.py "$products" "$work/graphs" "$work/baseline.json"

case "$mode" in
    update)
        cp "$work/baseline.json" "$inventory"
        printf 'Updated %s\n' "$inventory"
        ;;
    released)
        tag=$(git describe --tags --abbrev=0 --match 'v[0-9]*' --exclude '*-*') || {
            echo "No release tag found. Run: git fetch --tags https://github.com/phynics/axoloty.git" >&2
            echo "In a shallow clone, add --unshallow." >&2
            exit 1
        }
        # Releases before 1.8.0 have no Zenoh inventory.
        if [ "$products" = zenoh ] && ! git cat-file -e "$tag:$inventory" 2>/dev/null; then
            printf '%s has no %s, so there is nothing to compare with.\n' "$tag" "$inventory"
            exit 0
        fi
        git show "$tag:$inventory" >"$work/released.json"
        python3 Tests/Support/checks/compare-core-api-release.py "$tag" "$work/released.json" "$work/baseline.json"
        ;;
    check)
        if ! diff -u "$inventory" "$work/baseline.json"; then
            echo "The public API differs from $inventory." >&2
            echo "Review the change, then run $update_command." >&2
            exit 1
        fi
        printf 'The public API matches %s\n' "$inventory"
        ;;
esac
