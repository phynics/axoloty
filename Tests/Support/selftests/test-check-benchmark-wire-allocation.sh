#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# Self-test for the host wire hot-path allocation regression check (issue #490).

set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/../../.." && pwd)"
pass=0
fail_count=0

check() {
    desc=$1
    shift
    if "$@"; then
        echo "  PASS: $desc"
        pass=$((pass + 1))
    else
        echo "  FAIL: $desc"
        fail_count=$((fail_count + 1))
    fi
}

check "check-benchmark-wire-allocation.sh passes sh -n" sh -n "$SCRIPT_DIR/../checks/check-benchmark-wire-allocation.sh"

check "WireAllocation probe source exists" test -f "$ROOT/Benchmarks/WireAllocation/main.swift"

check "WireAllocation target exists in Package.swift" \
    grep -q 'name: "WireAllocation"' "$ROOT/Package.swift"

check "probe runs a decode + dispatch hot path" \
    grep -q 'AssociateWireData(from: message.reader())' "$ROOT/Benchmarks/WireAllocation/main.swift"

check "probe dispatches through ProtocolProcessor" \
    grep -q 'processor.processInbound' "$ROOT/Benchmarks/WireAllocation/main.swift"

check "probe selects the axoloty/1 CBOR profile" \
    grep -q 'axoloty1CBOR' "$ROOT/Benchmarks/WireAllocation/main.swift"

check "check script gates both wire profiles" \
    grep -q 'check_profile cbor' "$SCRIPT_DIR/../checks/check-benchmark-wire-allocation.sh"

check "check script requires heaptrack" \
    grep -q 'command -v heaptrack' "$SCRIPT_DIR/../checks/check-benchmark-wire-allocation.sh"

# The total must come from the summary line. The per-allocator list starts with
# the largest allocator, which hides growth in every smaller one.
scratch=$(mktemp -d "${TMPDIR:-/tmp}/axoloty-allocation-total.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
allocation_total="$SCRIPT_DIR/../checks/heaptrack-allocation-total.sh"
cat >"$scratch/heaptrack_print" <<'PRINT'
#!/bin/sh
cat "$1"
PRINT
chmod +x "$scratch/heaptrack_print"
cat >"$scratch/complete.gz" <<'PROFILE'
MOST CALLS TO ALLOCATION FUNCTIONS
1000 calls to allocation functions with 16B peak consumption from
200 calls to allocation functions with 32B peak consumption from

total runtime: 0.02s.
calls to allocation functions: 1201 (46192/s)
PROFILE
grep -v '^calls to' "$scratch/complete.gz" >"$scratch/truncated.gz"

read_total() {
    PATH="$scratch:$PATH" sh "$allocation_total" "$1" 2>/dev/null
}
reads_summary_total() { [ "$(read_total "$scratch/complete.gz")" = 1201 ]; }
rejects_truncated_profile() { ! read_total "$scratch/truncated.gz" >/dev/null; }
rejects_missing_profile() { ! read_total "$scratch/missing.gz" >/dev/null; }

check "allocation total comes from the profile summary" reads_summary_total
check "a profile without a total is an error" rejects_truncated_profile
check "a missing profile is an error" rejects_missing_profile

check "Makefile has benchmark-wire-allocation target" \
    grep -q '^benchmark-wire-allocation:' "$ROOT/Makefile"

echo
echo "test-check-benchmark-wire-allocation: $pass passed, $fail_count failed"
[ "$fail_count" -eq 0 ]
