#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# Prints the fixed stack frames of the protocol receive path, as listed in
# docs/performance-budgets.md. It reports sizes and sets no limit.
#
# A frame is the first `sub $n,%rsp` of the function. Saved registers and
# stack space of variable size are not included. The values are for x86-64
# and say nothing about a device.
#
# Usage: measure-receive-stack.sh [release|debug]

set -eu

root_dir=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
configuration=${1:-release}
cache_path=${SPM_CACHE_DIR:-"$HOME/.cache/coaty-swift/swiftpm/swift-6.4-linux"}
functions="processProfileInbound emitDeliveryAndReleases emitIoValueDeliveries emitAssociationChange"

fail() {
    echo "MEASURE RECEIVE STACK FAIL: $1" >&2
    exit 1
}

[ "$(uname -m)" = x86_64 ] || fail "only x86-64 is supported, this machine is $(uname -m)"
command -v objdump >/dev/null 2>&1 || fail "objdump not found (binutils in the axoloty-dev container)"

set -- -c "$configuration" --product WireAllocation \
    --cache-path "$cache_path" --disable-automatic-resolution
case "$configuration" in
    release) ;;
    # The flags of the test nodes, so that both can use one debug build.
    debug) set -- "$@" -Xswiftc -warnings-as-errors ;;
    *) fail "configuration must be release or debug, not '$configuration'" ;;
esac

cd "$root_dir"
swift build "$@" >&2
binary="$(swift build "$@" --show-bin-path)/WireAllocation"
[ -x "$binary" ] || fail "WireAllocation product not found at $binary"

# A mangled name that ends in F is the function itself, not one of its closures.
frames=$(objdump -d --no-show-raw-insn "$binary" | awk -v functions="$functions" '
    BEGIN { gsub(" ", "|", functions) }
    /^[0-9a-f]+ </ {
        name = ""
        if ($0 ~ /F>:$/ && match($0, "ProcessorV[0-9]+(" functions ")")) {
            name = substr($0, RSTART, RLENGTH)
            sub(/^ProcessorV[0-9]+/, "", name)
        }
    }
    name != "" && match($0, /sub +\$0x[0-9a-f]+,%rsp/) {
        size = substr($0, RSTART, RLENGTH)
        gsub(/^sub +\$|,%rsp$/, "", size)
        print name, size
        name = ""
    }
')

echo "Stack frames of ProtocolProcessor in the x86-64 $configuration build of WireAllocation:"
for function in $functions; do
    size=$(printf '%s\n' "$frames" | awk -v name="$function" '$1 == name { print $2; exit }')
    [ -n "$size" ] || fail "no stack frame found for ProtocolProcessor.$function"
    printf '%-24s %6d B\n' "$function" "$size"
done
