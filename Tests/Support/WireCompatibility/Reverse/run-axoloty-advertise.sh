#!/usr/bin/env bash
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

set -euo pipefail

RUNTIME="${CONTAINER_RUNTIME:-podman}"
runtime() { "$RUNTIME" "$@"; }
runtime_bounded() { timeout "${WIRE_CONTAINER_WAIT_SECONDS:-120}s" "$RUNTIME" "$@"; }
# shellcheck source=../container-wait.sh
source "$(dirname "${BASH_SOURCE[0]}")/../container-wait.sh"

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)
REVERSE_DIR="$ROOT_DIR/Tests/Support/WireCompatibility/Reverse"
LIVE_DIR="$ROOT_DIR/Tests/Support/WireCompatibility/Live"
RUN_ID="${WIRE_RUN_ID:-$$}"
NETWORK="axoloty-wire-reverse-$RUN_ID"
BROKER="axoloty-wire-reverse-broker-$RUN_ID"
CONSUMER="axoloty-wire-reverse-consumer-$RUN_ID"
PROBE="axoloty-wire-reverse-probe-$RUN_ID"
DEV_IMAGE="${DEV_IMAGE:-localhost/axoloty-dev:latest}"
JS_IMAGE="${JS_IMAGE:-localhost/coatyswift-wire-coatyjs:2.4.0}"
CONSUMER_LOG=$(mktemp)
OUTPUT_DIR="${WIRE_OUTPUT_DIR:-$ROOT_DIR/.testing/wire}"
ACK_BASENAME="axoloty-advertise-$RUN_ID.peer-ack.json"
ACK_DIR="$OUTPUT_DIR/peer-acks"
ACK_FILE="$ACK_DIR/$ACK_BASENAME"
ACK_TOKEN="${RUN_ID}-axoloty-advertise"
CACHE_NAMESPACE="${CACHE_NAMESPACE:-swift-6.4-linux}"
REPOSITORY_NAME="${REPOSITORY_NAME:-$(git -C "$ROOT_DIR" rev-parse --git-common-dir | sed 's|/.git$||' | xargs basename)}"
BUILD_DIR="${BUILD_DIR:-/tmp/coaty-swift-build/$REPOSITORY_NAME/$CACHE_NAMESPACE/debug}"
SPM_CACHE_DIR="${SPM_CACHE_DIR:-$HOME/.cache/coaty-swift/swiftpm/$CACHE_NAMESPACE}"
SWIFTPM_MODULECACHE_OVERRIDE=/tmp/axoloty-wire-module-cache

cleanup() {
    runtime rm -f "$CONSUMER" "$PROBE" "$BROKER" >/dev/null 2>&1 || true
    runtime network rm "$NETWORK" >/dev/null 2>&1 || true
    rm -f "$CONSUMER_LOG"
}
trap cleanup EXIT INT TERM
mkdir -p "$OUTPUT_DIR" "$ACK_DIR" "$BUILD_DIR" "$SPM_CACHE_DIR"
chmod 0777 "$ACK_DIR"
rm -f "$OUTPUT_DIR/axoloty-advertise.jsonl" "$ACK_FILE"

runtime network create "$NETWORK" >/dev/null
runtime run -d --name "$BROKER" --network "$NETWORK" \
    -v "$LIVE_DIR/mosquitto.conf:/etc/mosquitto/wire-compat.conf:ro" \
    "$DEV_IMAGE" mosquitto -c /etc/mosquitto/wire-compat.conf >/dev/null

for _ in $(seq 1 30); do
    runtime exec "$BROKER" node -e 'const s=require("node:net").createConnection({host:"127.0.0.1",port:1883},()=>s.end()); s.on("error",()=>process.exit(1))' >/dev/null 2>&1 && break
    sleep 0.2
done

runtime run -d --name "$PROBE" --network "$NETWORK" \
    -v "$ROOT_DIR:/workspace:ro" -v "$OUTPUT_DIR:/artifacts" \
    --entrypoint node --user 0 "$JS_IMAGE" /workspace/Tests/Support/WireCompatibility/tool/dist/index.js capture '#' /artifacts/axoloty-advertise.jsonl \
    --host "$BROKER" --producer coatyswift-modern --producer-version current \
    --scenario axoloty-advertise >/dev/null
sleep 0.5

runtime run -d --name "$CONSUMER" --network "$NETWORK" --entrypoint node \
    -v "$REVERSE_DIR/coatyjs-advertise-consumer.js:/agent/reverse-consumer.js:ro,Z" \
    -v "$ACK_DIR:/peer-acks" \
    -e BROKER_URL="mqtt://$BROKER:1883" -e COATY_NAMESPACE=wire-compat-v1 \
    -e WIRE_PEER_ACK_FILE="/peer-acks/$ACK_BASENAME" -e WIRE_PEER_ACK_TOKEN="$ACK_TOKEN" \
    -e SCENARIO_TIMEOUT_MS=60000 \
    "$JS_IMAGE" /agent/reverse-consumer.js >/dev/null

for _ in $(seq 1 30); do
    runtime logs "$CONSUMER" >"$CONSUMER_LOG" 2>&1
    grep -q '"state":"ready"' "$CONSUMER_LOG" && break
    sleep 0.2
done
grep -q '"state":"ready"' "$CONSUMER_LOG" || { cat "$CONSUMER_LOG" >&2; exit 1; }

runtime run --rm --network "$NETWORK" -v "$ROOT_DIR:/workspace" -v "$OUTPUT_DIR:/artifacts" -v "$BUILD_DIR:/swift-build" -v "$SPM_CACHE_DIR:/swiftpm-cache" -w /workspace \
    -e WIRE_REVERSE_LIVE=1 -e WIRE_BROKER_HOST="$BROKER" \
    -e WIRE_BROKER_PORT=1883 -e WIRE_NAMESPACE=wire-compat-v1 \
    -e WIRE_PEER_ACK_FILE="/artifacts/peer-acks/$ACK_BASENAME" -e WIRE_PEER_ACK_TOKEN="$ACK_TOKEN" \
    -e "SWIFTPM_MODULECACHE_OVERRIDE=$SWIFTPM_MODULECACHE_OVERRIDE" \
    "$DEV_IMAGE" swift test -Xswiftc -module-cache-path -Xswiftc "$SWIFTPM_MODULECACHE_OVERRIDE" \
    --skip-build --scratch-path /swift-build --cache-path /swiftpm-cache --disable-automatic-resolution --filter AxolotyAdvertiseProducerTests

sleep 0.5
runtime stop -t 1 "$PROBE" >/dev/null || true

wait_for_success "$CONSUMER" || exit 1
runtime logs "$CONSUMER" >"$CONSUMER_LOG" 2>&1
cat "$CONSUMER_LOG"
grep -q '"state":"ack"' "$CONSUMER_LOG"
test -s "$ACK_FILE"
echo "PASS: Axoloty Advertise decoded by CoatyJS 2.4.0"

# Keep the replay separate from the live producer's passive capture.
runtime_bounded run --rm --network "$NETWORK" --entrypoint node \
    -v "$REVERSE_DIR/replay-io-will.js:/agent/replay-io-will.js:ro,Z" \
    -v "$ROOT_DIR/Tests/AxolotyTests/WireCompatibility/Fixtures/axoloty-io-lifecycle.json:/agent/axoloty-io-lifecycle.json:ro,Z" \
    -e BROKER_URL="mqtt://$BROKER:1883" "$JS_IMAGE" /agent/replay-io-will.js
