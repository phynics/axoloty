#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# Wire bounds benchmark for issue #301.
#
# Runs the WireBoundsTests (truncation, corruption, malformed input, nesting,
# size limits, router capacity, parser work bounds) in the container, verifying that
# every malformed input is rejected with a structured error — no trap, OOB
# access, timeout, or unbounded allocation. Release timing and size-class
# comparisons live in `make benchmark-wire`, not in ordinary Swift tests.

set -eu

fail() {
    echo "BENCHMARK WIRE BOUNDS FAIL: $1" >&2
    exit 1
}

root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
wire_reader="$root/Packages/AxolotyWire/Sources/AxolotyWire/WireReader.swift"

for forbidden_path in \
    'preflight(' \
    'scanString(' \
    'scanNumber(' \
    'literal(' \
    'hex4('
do
    if grep -Fq "$forbidden_path" "$wire_reader"; then
        fail "found unbounded tokenizer workspace: $forbidden_path"
    fi
done

scanner="$root/Packages/AxolotyWire/Sources/AxolotyWire/WireReader+Tokenizer.swift"
grep -Fq 'guard length >= 0, length <= maximumPayloadBytes else' "$wire_reader" \
    || fail "configured payload bound is missing"
grep -Fq 'guard storage.count >= required else' "$wire_reader" \
    || fail "physical caller workspace check is missing"
grep -Fq 'guard depth < WireBufferConfig.maxCBORNestingDepth else' "$scanner" \
    || fail "bounded container walk is missing"
if grep -Eq 'with(Unsafe)?TemporaryAllocation|\.allocate\(' "$wire_reader" "$scanner"; then
    fail "reader must borrow the input without temporary allocations"
fi
[ "$(grep -Fo 'JSONTokenizer(bytes:' "$scanner" | wc -l)" -eq 1 ] \
    || fail "WireReader must use one scalar tokenizer"
grep -Fq '.scanValueResult()' "$scanner" \
    || fail "WireReader must perform one scalar scan"
tokenizer_result="$root/Packages/AxolotyWire/Sources/AxolotyWire/JSONTokenizerResult.swift"
grep -Fq 'try scanValue()' "$tokenizer_result" \
    || fail "shared tokenizer result must perform one tokenizer scan"

if [ "${AXOLOTY_WIRE_BOUNDS_SOURCE_ONLY:-0}" = 1 ]; then
    echo "WIRE READER SOURCE BOUNDS OK"
    exit 0
fi

echo "== Running wire bounds tests (release mode) =="
CONTAINER_RUNTIME="${CONTAINER_RUNTIME:-podman}" \
IMAGE="${IMAGE:-axoloty-dev}" \
BUILD_DIR="${BUILD_DIR:-/tmp/coaty-swift-build/axoloty/swift-6.4-linux/debug}" \
SPM_CACHE_DIR="${SPM_CACHE_DIR:-$HOME/.cache/coaty-swift/swiftpm/swift-6.4-linux}" \
.devcontainer/run.sh swift test $(test -n "${SWIFT_LOCKED_ARGS:-}" && echo "$SWIFT_LOCKED_ARGS") \
    --filter "WireBounds|TruncationBounds|CorruptionBounds|MalformedInput|NestingDepth|SizeLimit|RouterCapacity|ParserWorkBounds" \
    2>&1 || fail "bounds tests failed"

echo "BENCHMARK WIRE BOUNDS OK"
