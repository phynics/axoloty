# Performance and Resource Budgets

Status: defines the versioned host/device budgets and regression policy. The
Phase 4 gate split uses entry-evidence gates (prerequisites
for reclosing Phase 3 / beginning Phase 4) and completion gates (Phase 4
scope, issue #277).

> **Provisional state.** The checked-in manifest is currently
> `approvalStatus: "provisional"`. Host binary-size baselines
> are measured but their budgets still await a second clean run. The host
> latencies are historical.
> The C surrogate (`#302`) that did not exercise production AxolotyWire
> Swift interfaces is now recorded only as historical evidence. Production
> Embedded Swift measurements for the `esp32c6-mqtt` profile (JSON) are
> recorded in the manifest; the `esp32c6-zenoh` profile has no CBOR device
> numbers in the manifest yet. Issues `#322` and `#987` are closed. PR `#1036`
> closed `#987` and re-derived the `esp32c6-mqtt` budgets from production
> measurements.
> The manifest may only move to `approved` once host budgets are populated
> and every device profile satisfies each approval gate enforced by
> `Tests/Support/checks/check-budget-manifest.sh`. No host/device numbers were
> fabricated for this provisional snapshot.

## Budget manifest

The machine-readable budget manifest lives at
`Benchmarks/Baselines/budget-manifest.json`. It is keyed by environment
(host, esp32c6-mqtt, esp32c6-zenoh; each device profile is its own
environment), toolchain, compiler, optimization mode, corpus version,
and module API version. `Tests/Support/checks/check-budget-manifest.sh` validates
its structure and approval state; `Tests/Support/selftests/test-check-budget-manifest.sh`
is the negative self-test suite.

### Provisional vs approved

The manifest carries a top-level `approvalStatus` field with one of two
values:

- **`provisional`** — baselines are still being collected. Pending fields
  (`pending-baseline` status, null `p50ns`/`p95ns`, null byte counts,
  empty fingerprint strings, null `sourceRun`) are permitted. The
  validator still enforces structural rules: device latency headroom,
  resource budgets, exact-zero allocation, partition safety, kill-gate
  counts, host dependency closure, and the C-surrogate eligibility rule.
- **`approved`** — every approval gate must pass. No `pending-baseline`
  status, no null measured/budget numbers, non-empty fingerprints, a
  non-empty device `sourceRun`, all mandatory device metrics present,
  and sustained-rate capacity headroom ≥ 125 msg/s. A mismatched
  fingerprint does not fail this structural validator, and must never
  overwrite an existing matching-fingerprint baseline.

### Historical evidence (C surrogate)

The `historicalEvidence` section records non-approval-eligible prior
runs. The `esp32c6-c-surrogate` entry marks the issue #302 C surrogate
benchmark as `approvalEligible: false`, superseded by production Embedded
Swift evidence tracked in `#987`, and
retained only as historical engineering data. It preserves the C-surrogate
latency and resource readings so the prior numbers remain available for
comparison; no environment uses them as a budget source. The validator
rejects any manifest where a historical-evidence entry claims
`approvalEligible: true`, regardless of `approvalStatus`.

### Required fingerprint fields

Every environment (`host`, `esp32c6-mqtt`, `esp32c6-zenoh`) carries a
`fingerprint` object
with these keys, all of which must be non-empty strings when
`approvalStatus` is `approved` (empty strings are permitted while
`provisional`):

`boardModel`, `boardRevision`, `cpuFrequencyMhz`, `swiftCompilerVersion`,
`idfSwiftVersion`, `espIdfVersion`, `gccBinutilsVersion`,
`optimizationMode`, `compilerFlags`, `containerImageDigest`,
`corpusVersion`, `corpusHash`, `moduleApiVersion`, `gitCommit`,
`gitClean`, `benchmarkHarnessVersion`, `freeRtosTickRate`,
`taskStackSizes`.

Fingerprints identify the exact environment a baseline was recorded
against; baseline comparisons are matching-fingerprint only.

## Noise and regression policy

No script in this repository applies the first two rules to host latency. The
person who records a host baseline must check them.

- **Matching-fingerprint comparisons only.** Baselines are compared only
  when the environment fingerprint matches. Mismatched fingerprints are
  reported but do not fail or overwrite a matching baseline.
- **Noisy runs fail collection.** Relative MAD (Median Absolute
  Deviation) must be ≤ 5% for p50/p95 across 5 runs. Allocation counts
  must have exactly zero variance. A noisy run must not update a
  baseline.
- **Budget increases require evidence and approval.** A budget increase
  must cite a measured regression and be approved in a PR that updates
  the manifest. Silent regeneration is not permitted.
- **Failed budgets open a bounded finding.** When a budget fails, a
  finding issue is opened with a deadline. Optimization may proceed only
  after the finding is triaged.
- **Zero-allocation hot paths retain an exact-zero budget.** The
  borrowed decode/routing steady-state window must record zero
  allocations (`hotPathAllocations.budget == 0`; `measured == 0` when
  approved). Any non-zero count is a failure, not drift. This is verified on
  ESP32-C6 by the device `axoloty_heap_trace_*` gate owned by
  `phynics/axoloty-embedded`
  and on the host by `make benchmark-wire-allocation`, which profiles a warmed
  decode + static-route pass under `heaptrack` and asserts that total allocation
  calls do not grow with the iteration count (zero per-message allocation).

## Host wire latency budgets

These latencies are historical. They were measured on an older corpus, and no
check compares against them. Each value comes from 5 runs of 30 samples per
operation, in calibrated batches of at least 250ms. p50/p95 in nanoseconds.

| Operation | Measured p50 | Measured p95 | Budget p50 | Budget p95 | Status |
|-----------|-------------|-------------|-----------|-----------|--------|
| topicParse | 120ns | 157ns | pending | pending | historical |
| dtoDecode | 2,040ns | 2,367ns | pending | pending | historical |
| dtoEncode | 2,316ns | 2,866ns | pending | pending | historical |
| borrowedValidation | 133ns | 191ns | pending | pending | historical |
| combinedParseDecode | 2,189ns | 2,274ns | pending | pending | historical |

**Host latency budget formula:** `ceil(max(clean run 1, clean run 2) × 1.5)`
for both p50 and p95 (50% headroom over the worst clean run). Both runs must use
the same corpus.

To measure the current revision, run `swift run -c release WireBenchmark` in
`make shell`. The command prints the raw samples of every corpus case as JSON.

## ESP32-C6 device budgets

Measured on the physical ESP32-C6 (QFN40, rev v0.0, 160MHz, 4MB flash) by the
device benchmark now owned by `phynics/axoloty-embedded`. Each device profile
is its own manifest environment (`esp32c6-mqtt`, `esp32c6-zenoh`) and
declares `implementation: "embedded-swift"`; an approved manifest must
identify this implementation (the C surrogate is never approval-eligible).
p50/p95 in microseconds.

### Production Embedded Swift measurements

The `esp32c6-mqtt` (JSON, MQTT over Wi-Fi) profile carries production
Embedded Swift measurements from `embedded-swift-smoke-v2` (2026-10-10,
Core `68e46c7`, `axoloty-embedded` `49fdf44`, image `01a9145a…570b`,
661,936 B). The harness does 1,000 warm-up passes, sizes each batch to at
least 250 ms, subtracts loop overhead, and takes 30 samples over the 39-case
corpus with no serial I/O in the timed window; p50 and p95 differ by 3 ns and
repeat exactly across runs. These are measurements, not upper bounds.

The `esp32c6-zenoh` (CBOR, Zenoh) profile is `pending-baseline`: the manifest
records no CBOR device numbers. Per the 2026-10-11 decision, the Zenoh budgets
are re-derived from CBOR measurements, while the JSON numbers below remain the
`esp32c6-mqtt` baseline.

#### `esp32c6-mqtt` latency

| Operation | Measured p50 | Measured p95 | Budget p50 | Budget p95 |
|-----------|-------------|-------------|-----------|-----------|
| topicParse | 9.698µs | 9.698µs | 20µs | 20µs |
| dtoDecode | 203.786µs | 203.789µs | 408µs | 408µs |
| dtoEncode | 249.521µs | 249.551µs | 500µs | 500µs |
| borrowedValidation | 10.308µs | 10.308µs | 21µs | 21µs |
| combinedParseDecode | 235.810µs | 235.841µs | 472µs | 472µs |

**Device latency budget formula:** `ceil(max(power-cycle run 1, run 2) × 2)`
(100% headroom) to account for temperature variation, flash access
patterns, and watchdog interference. The `esp32c6-mqtt` budgets are
derived from the production smoke measurements. The JSON decode cost is
about 34× the retired C-surrogate figure; the budget records the current production
cost so it fails on further regression. The validator enforces
`budgetP50us > measuredP50us` and `budgetP95us > measuredP95us`.

#### `esp32c6-mqtt` resources

| Resource | Measured | Budget | Formula |
|----------|---------|--------|---------|
| Free heap | 228,332 bytes | ≥ 182,665 bytes | `floor(worst observed minimum × 0.8)` |
| Min free heap | 226,276 bytes | ≥ 181,020 bytes | `floor(worst observed minimum × 0.8)` |
| Stack high-water | 2,648 bytes | ≥ 2,118 bytes | `floor(worst observed minimum × 0.8)` |
| Sustained rate | pending | ≥ 90 msg/s | 100 msg/s for 10 min; approved only at ≥ 125 msg/s measured clean capacity |
| Flash image | 661,936 bytes | ≤ 794,324 bytes (< 2,097,152 partition) | `ceil(worst observed size × 1.2)` |

**Device resource minimum budget formula:** `floor(worst observed minimum ×
0.8)` (20% headroom below the worst observed minimum). **Device size-max
budget formula:** `ceil(worst observed size × 1.2)` (20% headroom above
the worst observed size). The validator enforces `budgetMin < measured`
and `budgetMax > measured`, plus `flashImage.budgetMax <
partitionLimitBytes`.

Mandatory device metrics when `approved`: `freeHeap`, `minFreeHeap`,
`largestFreeBlock`, `fragmentation`, `stackHighWater`, `data`, `bss`,
`iram`, `flashImage`. The `hotPathAllocations` metric must always be
present with `budget: 0` (exact-zero); when approved, `measured` must
also equal `0`. The production `esp32c6-mqtt` hot path measured `0`
allocations.

### Static receive-path stack

Issue [#1061](https://github.com/phynics/axoloty/issues/1061) measured about
25 KB of main-task stack below the application frame while
`StaticRuntime.receive` processed the first inbound frame. The dominant frame
was `ProtocolProcessor.processProfileInbound`, which held every family's
planning and action-emission temporaries in one stack slot. Fixed-inline
values are large: an association row is about 300 bytes (including its
256-byte route) and one borrowed action is about 400 bytes.

That function now keeps only validation, planning, and commit. Per-family
emission lives in separate helpers. In #1061 the split reduced the frame of
`processProfileInbound` from 9,208 to 1,672 bytes in a release build and from
34,968 to 5,768 bytes in a debug build. The three helpers are
`@inline(never)`; inlining them restores the merged frame. The same applies to
`advertisedObject` and `deliveryKey` of `ProtocolPayloadReader`, which
each add about 1.5 KB when they are inlined. The first one reads all that the
processor needs from an Advertise (#1315). The index of the frame and the key table
of the object are in two functions that never run at the same time. The table below
does not contain these functions.

`make measure-receive-stack` prints the current frames. Add
`STACK_CONFIGURATION=debug` for the debug build. These are the values for the
protocol sources after #1315:

| Function | Release frame | Debug frame |
|----------|--------------:|------------:|
| `processProfileInbound` | 1,416 B | 5,544 B |
| `emitDeliveryAndReleases` | 952 B | 1,280 B |
| `emitIoValueDeliveries` | 952 B | 1,432 B |
| `emitAssociationChange` | 3,032 B | 5,320 B |

The target builds `WireAllocation` and reads the first `sub $…,%rsp` of each
function with `objdump`. It does not count saved registers, stack space of
variable size, or the functions that these call. It reports only and sets no
limit. The values are for x86-64 Linux and are not device values. Measure with
the embedded toolchain before you claim a device budget.

`emitAssociationChange` has the largest frame in the release build. Frames above
`processProfileInbound` (`StaticRuntime.receive` and its callers) add to the
end-to-end peak.

The check `embedded-core-consumer` sets limits for the embedded target. It builds
`StaticRuntime<2, 512>` for RISC-V without the JSON parser and adds the fixed frames
along the deepest chain of direct calls (#1359). Indirect calls and library functions
are not included, so compare these values only with each other:

| Entry point | 1.0.1 | 1.7.0 | 1.8.0 | 1.9.0 | 1.10.0 | Limit |
|-------------|------:|------:|------:|------:|-------:|------:|
| `receive` | 28,000 B | 41,840 B | 20,816 B | 11,312 B | 11,328 B | 11,600 B |
| `send` of an Associate | 19,344 B | 42,000 B | 20,976 B | 13,392 B | 13,520 B | 13,700 B |
| `drain` | 22,160 B | 25,504 B | 16,000 B | 13,696 B | 13,696 B | 14,000 B |

These values replace the ones in the 1.8.0 release notes (25,984 bytes for `receive`).
When two objects define the same function, `ld -r` keeps one name and the code of both.
The check counted the code without a name for the function before it, so its values were
too large. It now ends each function at its size in the symbol table. All releases in the
table are measured again.

Embedded Swift copies the complete action storage to the stack when a method reads an
element of one of its inline arrays as a value. In 1.7.0 the frame of `retainRoute` had
four such copies, 17,776 bytes in total. The mutating methods of
`InlineOwnedActionStorage` now use a pointer to one field. The public `visit(at:_:)` is
borrowing and can still copy the storage, so the static runtime calls
`visitInPlace(at:_:)`.

#1367 reduced the frame of `InlineOwnedActionStorage.append` from 4,736 to 784 bytes and
the frame of `drain` from 8,896 to 6,592 bytes. `append` was on the deepest chain of
`receive` and `send`. `retainDelivery` and `finishDrain` are `@inline(never)`; inlining
them can restore the larger frames.

#1370 reduced the frame of `processOutbound` from 8,832 to 4,608 bytes and the frame of
`processProfileInbound` from 5,776 to 1,568 bytes. The compiler copied the complete
`ProtocolProcessor` for each call of a nonmutating helper. The planning and emission
helpers are now `mutating`, which gives access in place, or `static`. A planning helper
still leaves the state unchanged until the commit. `associateData(from:)` is
`@inline(never)`, so that its wire reader stays out of the frame of `processOutbound`.

The quoted 3x difference between CBOR and JSON `State` initialization is not
visible in this receive path. The processor layout is profile-independent;
`wireCodec` selects the reader and writer but adds no per-profile state.
At the time of the #1061 measurements, the sensor-node configuration
`StaticRuntime<2, 512>` occupied 6,881 bytes on x86_64.
The reported 15 KB CBOR peak is about two runtime temporaries, while the
5.2 KB JSON peak is below one runtime. That is consistent with a materialized
copy (for example a missed move elision around the
[`State.runtime` initializer](https://github.com/phynics/axoloty-embedded/blob/main/Applications/sensor-node/main/SensorNodeApplication.swift)),
but it is unconfirmed; check the embedded toolchain with a stack-painted
`State` initialization that does not call `receive`.

### Static association release storage

[Issue #1095](https://github.com/phynics/axoloty/issues/1095) covers a
withdrawal that releases every association at once. The static runtime
holds one triggering action plus a removal and a possible external route
deactivation for each row. The two actions for a row share its route.
The payload arena stays the same size.

The pinned Linux x86-64 build measured the following `MemoryLayout.size`
values in bytes. The comparison uses `e93838fb` as the starting point and
2,048-byte payloads throughout.

| Association slots | Before | After | Increase |
| ---: | ---: | ---: | ---: |
| 1 | 9,593 | 10,409 | 816 |
| 16 | 85,673 | 94,529 | 8,856 |
| 64 | 329,129 | 363,713 | 34,584 |

For 16 rows the extra 17 action slots occupy 4,760 bytes and the additional
route storage occupies 4,096 bytes. The smaller `StaticRuntime<2, 512>`
configuration now occupies 8,345 bytes. Reproduce the layouts with
`make test-one FILTER=payloadLayoutMeasurements`. These figures measure
the Linux value layout. ESP32-C6 memory use and peak stack require separate
device measurements in `axoloty-embedded`.

### Separated static frame and IO storage (#1094)

`StaticFramedRuntime<capacity, frameCapacity, ioValueCapacity>` separates
encoded frame admission and the single retained-action payload arena
(`frameCapacity`) from local IO endpoint object bytes and pending latest
slots (`ioValueCapacity`). On the pinned Linux x86-64 debug build,
configuring 8,056-byte frames with 512-byte local IO values grows by one
frame delta (`8,056 - 512 = 7,544` bytes) over `<capacity, 512>` instead of
multiplying across `1 + 2 * capacity` payload arrays (`5` arrays at
`capacity = 2`, `33` arrays at `capacity = 16`):

| Configuration | `MemoryLayout.size` | vs `<capacity, 512>` | Saved vs monolithic `<capacity, 8056>` |
| --- | ---: | ---: | ---: |
| `StaticRuntime<2, 512>` | 8,345 | — | — |
| `StaticRuntime<2, 2048>` | 16,025 | +7,680 | — |
| `StaticFramedRuntime<2, 8056, 512>` | 15,889 | +7,544 | 30,176 (vs 46,065) |
| `StaticRuntime<16, 512>` | 43,849 | — | — |
| `StaticRuntime<16, 2048>` | 94,537 | +50,688 | — |
| `StaticFramedRuntime<16, 8056, 512>` | 51,393 | +7,544 | 241,408 (vs 292,801) |

Component `MemoryLayout.size` breakdown for `8,056`-byte frames and `512`-byte IO values:

| Component | `capacity = 2` | `capacity = 16` |
| --- | ---: | ---: |
| `ProtocolProcessor<capacity>` (protocol state + routes) | 890 | 6,602 |
| `ProtocolSubscriptionRegistry<capacity>` | 368 | 2,944 |
| `InlineOwnedActionStorage<capacity, 8056, capacity, 1>` (actions + routes + 8,056 B payload arena) | 12,072 | 23,496 |
| `StaticIoEndpointRegistry<capacity, 512>` (endpoint snapshots + pending IO slots) | 2,256 | 18,048 |

JSON parsing uses 32 bytes of stack container scratch (`InlineWireParserWorkspace<32>`).
The check of a nested JSON object uses a table of 48 keys instead of a field index.
CBOR uses fixed container/key stacks independent of `frameCapacity`. Endpoint
advertisement assembly uses `2 * ioValueCapacity` stack scratch (1,024 bytes at
`512`). Reproduce these layout checks with `make test-one FILTER=storageFootprintAndDimensionAccounting`.
The test `storageSizesMatchRecordedValues` compares the `StaticRuntime`,
`ProtocolProcessor`, `ProtocolSubscriptionRegistry`, and
`StaticIoEndpointRegistry` sizes with exact values on Linux x86-64. When a size
changes, update the test and this document in the same change.
Device heap, peak stack, and carrier partial-reception behavior for 8,056-byte
frames remain part of `phynics/axoloty-embedded#154`.

### Size limits

| Input | Limit | Behavior |
|-------|-------|----------|
| Payload | The portable codec and processor default to 2,048 bytes. The common runtime accepts at most 2,048 bytes. Hosted admission checks the adapter and the configured frame and retention limits. | Accepted at the selected limit and rejected above it. Coaty imposes no such ceiling. |
| Topic | Axoloty limit: 256 bytes | Accepted at 256 bytes and rejected at 257 bytes. MQTT and Coaty do not impose this ceiling, so this is an intentional compatibility divergence. |

[ADR 0017](adr/0017-configurable-payload-limits.md) asked for separate
measurements at 8 MiB and then at a 64 MiB target.
[ADR 0020](adr/0020-hosted-frames-stay-at-8-mib.md) keeps 8 MiB as the hosted
limit. The 64 MiB results in this document are an internal reference.

The budget manifest still carries `maxSubscribers`, `maxFamilyEntries`, and
`maxFamilySubscribers`, but nothing in the code enforces them. Protocol state capacity is a `ProtocolBufferConfig` preset chosen per
runtime.

Each size limit must declare `overLimitRejected: true`; a hard-coded
over-limit "success" record is a validator failure.

### Portable frame validation measurements (#1089)

`make test-one FILTER='WireFrameCapacityTests|ProtocolFrameCapacityTests'`
reports parser storage and elapsed time. The first run covered 8 MiB before
the 64 MiB reference run. Each unaligned Advertise frame has an ASCII text
field before the object's required identity fields. The table shows one
sample per operation in milliseconds on a shared x86-64 Linux host with
the pinned Swift 6.4.3 debug build. Measurements exclude fixture construction
and output encoding. Inbound and outbound times include their own reader
construction. The values were measured again for #1315.

| Encoding | Frame | Reader | Inbound | Outbound |
|---|---:|---:|---:|---:|
| JSON | 2,048 B | 0.100 | 0.105 | 0.056 |
| JSON | 8 MiB | 10.871 | 39.228 | 39.442 |
| JSON | 64 MiB | 86.136 | 314.064 | 313.403 |
| CBOR | 2,048 B | 0.046 | 0.097 | 0.044 |
| CBOR | 8 MiB | 7.572 | 7.722 | 7.664 |
| CBOR | 64 MiB | 60.164 | 60.440 | 60.255 |

On this build, `MemoryLayout.stride` measured 1,056 bytes for the reader,
96 for the JSON scanner and 8,200 for the optional direct-array index
(512 ranges). JSON uses 32 bytes of delimiter scratch. The legacy embedded
workspace still provides 2,056 bytes. CBOR uses a 768-byte container stack
and 272 bytes of key marks, with no external scratch. None scale with frame
length. These are component sizes. Peak stack, process memory, scheduling
and binding capacity require separate measurements under ADR 0017.

Ordered CBOR keys beyond the bitmap can be checked against the greatest
prior key. An unordered key is compared with every earlier key, so the check
has a fixed work limit for each top-level field. About 1,300 unordered integer
keys fit. A map beyond the limit fails with `payloadExceedsLimit`. Prefix walks
skip already validated text by length. The samples above cover large strings
and do not bound worst-case latency.

#### Release build

The debug build above exaggerates the cost of plain Swift loops. This comparison
for #1315 uses a release build on the same kind of host, and shows the median of 15
samples (2,001 for the small frame). Each Advertise has one long text field. The
times are in microseconds.

| Encoding | Frame | Reader | Inbound, 1.6.1 | Inbound, #1315 | Outbound, 1.6.1 | Outbound, #1315 |
|---|---:|---:|---:|---:|---:|---:|
| JSON | 1,830 B | 2.0 | 22 | 4.7 | 37 | 4.8 |
| JSON | 1 MiB | 200 | 10,000 | 560 | 15,000 | 560 |
| JSON | 8 MiB | 1,700 | 80,000 | 4,800 | 118,000 | 4,700 |
| CBOR | 1,814 B | 2.3 | 6.7 | 4.7 | 7.2 | 4.7 |
| CBOR | 1 MiB | 112 | 430 | 113 | 435 | 114 |
| CBOR | 8 MiB | 970 | 4,100 | 980 | 4,100 | 960 |

An Advertise now costs one reader pass in CBOR. In JSON, the check for repeated
keys and the search for the identifying fields each read the object once more, so
it is about three passes. Both skip a text eight bytes at a time, as the reader does.

### Hosted runtime retention (#1090)

The [hosted configuration](API.md#hosted-frame-admission) opts into
per-direction accounting with an 8 MiB public frame ceiling. Internal tests
also exercise the 64 MiB reference from ADR 0017. Existing 1.x configurations
keep the 2,048-byte ceiling. These measurements use a test adapter.
They qualify no broker, platform, deployment or shipping transport.
The binding and isolation gates
in [ADR 0017](adr/0017-configurable-payload-limits.md) still apply.

The runtime counts one frame and its encoded payload length per distinct
retained allocation. Each direction has its own pool of 320 frames and
128 MiB. Unread events have a third pool of 128 MiB, whose count is limited by
the capacity of each stream. All scoped requests and observations also share
one budget of 32 values and 64 MiB; see [Scoped requests and observations](API.md#scoped-requests-and-observations).
A reservation follows the array until its final runtime owner lets
go. Duplicate references do not add charges. Route metadata, allocator
rounding, parser state, encoding scratch and external owners contribute to
RSS outside those totals. Each direction counts rejected frame sizes,
frame-count saturation and retained-byte saturation separately. An oversized
ingress route also counts as a size rejection. If both limits are exhausted
within a direction, the frame-count check takes precedence. A managed presence
object or encoded envelope over the limit counts as a size rejection. An
application declaration that would consume withdrawal space counts once
against the frame or byte limit that prevented admission.

| Owner | Hosted accounting and release |
|---|---|
| Receive callback | The binding owns the incoming array. Check limits and reserve before copying its initialized bytes. Queue only a rejection marker for oversize input. A full ingress queue or pool fails a running runtime, or the current start or reconnect attempt. |
| Local operation | The caller owns its argument through admission. Copy the initialized bytes under one outbound reservation. Protocol rejection releases it. Offline one-way records transfer it to the pending effects on recovery. |
| Actions and transport | A batch shares one array. The pump queues counts and takes each effect from the bounded FIFO. The binding owns any storage it retains after handoff. Failed requests are never replayed. Cancellation ends local response tracking and cannot retract an accepted publication. |
| Streams and handlers | All matching queue slots share one lease from the event pool. A full pool applies the policy of each stream. Delivery by iterator, eviction, abandonment, cancellation or stop ends that hold. Handlers keep their input through task completion. Application copies can outlive delivery. Handler responses reserve separately before returning to the executor. The hosted runtime omits passive conformance history. |
| Local presence | An application advertisement retains its encoded envelope through refresh and recovery, until withdrawal or teardown. Repeated declarations share the existing record. Declarations leave at least one frame and up to 128 bytes for a single withdrawal. Other live work can still exert backpressure. |
| Typed IO | Each source can keep one pending latest value independently. Its encoder enforces a 2,048-byte payload ceiling. |
| Runtime lifecycle | Identity names have a 128-byte bound and endpoint metadata uses 2,048-byte storage. At most 64 such objects feed the bounded lifecycle announcements. Their generated envelopes, last will and withdrawals have independent bounds. They can run while the data pool is full. |

The general runtime event stream has one shared queue. Cancelling a waiting
reader finishes that queue for current and future readers. Each builder event
registration has its own queue and remains independent of general readers.

After a transport reset, the old pump joins before the runtime prunes request
and external subscription effects, even if reconnect was cancelled. A retained
session releases each active route reference once. The offline queue retries
a rejected operation when pending sends can free the required action slots.
A protocol table limit cannot be resolved by draining the pump.

The host writer retries only on overflow. Scratch starts at up to 128 bytes,
grows by at most a factor of two and stops at the selected frame limit.
Compacting a successful result can briefly hold scratch plus one output.
The processor borrows the admitted frame. The host projects route metadata
and shares the admitted payload across the publication batch. The parser
sizes above apply. A Swift process allocation failure can terminate the
process. Reservations bound admitted payloads and do not provide a
recoverable system allocator.

`make test-one FILTER=retentionTargetProjection` projects a 64 MiB payload
onto 64 distinct external routes. The test checks each route and verifies
that every publication uses the original array storage. On the shared Linux
debug host, one sample took 1.88 s with the previous per-target payload copy
and another took 0.34 ms with the route-only projection. These timings cover
action materialization only. They exclude protocol processing, transport
delivery and initial frame allocation. They are diagnostic samples without
a timing threshold.

The initial trial at `30d3c43c` still copied the payload once per publication
target. On a shared x86-64 Linux host, the pinned Swift 6.4.3 debug test process
ran the 8 MiB increment first, then the reference in a fresh process.
Each round blocked a large test-transport send, submitted an equally large
inbound Channel, admitted a Discover, canceled its local tracking, and
admitted a small Return. The test checked the three outbound sizes after
release and reconnected after the first round. The reference run also
checked byte pressure and shutdown with a blocked send. Both sizes rejected
valid frames one byte over the selected limit in both directions.

| Encoded size | Profile | Rounds | Maximum control sequence | Process high-water RSS through profile |
|---|---|---:|---:|---:|
| 8 MiB | JSON | 4 | 61.7 ms | 96,616 KiB |
| 8 MiB | CBOR | 4 | 7.0 ms | 121,184 KiB |
| 64 MiB | JSON | 2 | 136.5 ms | 255,120 KiB |
| 64 MiB | CBOR | 2 | 88.7 ms | 271,648 KiB |

Reproduce with `make test-one FILTER=retentionIntermediateFrames` and
`make test-one FILTER=retentionReferenceFrames`. The control interval runs
from the receive callback through Return admission. It excludes waiting
for the blocked send to finish. Linux `VmHWM` includes fixtures, transport
captures, test harness and allocator retention. CBOR runs after JSON in
the same process. The counters returned to zero at close. These short
runs establish progress in this workload only. They give no sustained rate,
latency guarantee or bound on total memory. Synchronous validation still
occupies the executor.

#### Sustained mixed traffic

The longer run at `7debd144` measured small response handoff under load on
a shared Linux x86-64 host using the pinned Swift debug build. Each round
published a full Channel frame and injected one of the same size while
constructing the next frame concurrently. The control interval started
before the receive callback and ended when the test adapter recorded the
small Return. It included Discover admission and cancellation. Each round
consumed the inbound value and drained both pools before repeating.
The runtime reconnected after 30 seconds. Each CBOR run recorded 273
advertisements including startup, recovery and presence refresh.

| Frame | Profile | Rounds | Elapsed | Median | p95 | Maximum |
|---|---|---:|---:|---:|---:|---:|
| 8 MiB | JSON | 2,061 | 60.03 s | 12.79 ms | 16.23 ms | 36.02 ms |
| 8 MiB | CBOR | 9,590 | 60.02 s | 1.90 ms | 4.33 ms | 15.31 ms |
| 64 MiB | JSON | 229 | 60.17 s | 118.17 ms | 133.98 ms | 184.81 ms |
| 64 MiB | CBOR | 456 | 60.14 s | 33.23 ms | 75.48 ms | 126.77 ms |

Each size ran in a fresh process, JSON first. The median uses the lower
middle sample and p95 uses nearest rank. Linux RSS samples are in KiB.
The first sample precedes frame construction, the midpoint precedes
reconnect and the final sample follows close. The high-water reading
includes all earlier activity in that process.

| Frame | Profile | Start | Midpoint | End | VmHWM |
|---|---|---:|---:|---:|---:|
| 8 MiB | JSON | 40,640 | 150,268 | 150,644 | 183,252 |
| 8 MiB | CBOR | 150,832 | 217,336 | 185,016 | 217,552 |
| 64 MiB | JSON | 40,656 | 240,248 | 174,976 | 437,124 |
| 64 MiB | CBOR | 109,560 | 241,112 | 175,900 | 437,980 |

Both pools released all bytes at close. The runs recorded no pending
requests, retention rejections, queue saturation or transport failures.
At 64 MiB the process peaked near 428 MiB. Allow additional memory for
the application, binding and transient allocations when selecting limits.
Control traffic progressed in every round, though a 64 MiB JSON frame
could delay a response by nearly 185 ms. Prefer smaller frames where
control latency matters. These sequential rounds do not measure concurrent
producers, a full backlog, network delivery or worst-case latency.

A separate blocked-send test, `hostedIncrementPressure`, holds sixteen
8 MiB publications. With 128 MiB retained, a small Return must receive
a byte rejection even though 48 frame slots remain. The test resubmits
the Return after the publications drain and checks delivery and cleanup.

Reproduce each case with the pinned Linux container from the repository root.

```sh
for filter in hostedSustainedIncrement hostedIncrementPressure hostedSustainedReference; do
  AXOLOTY_HOSTED_STRESS=1 make test-one FILTER="$filter" \
    AXOLOTY_RUN_CONTAINER_ENV_VARS='AXOLOTY_HOSTED_STRESS AXOLOTY_RUN_ID AXOLOTY_RUNS_DIR WIRE_OUTPUT_DIR AXOLOTY_RESOURCE_LEASE_ROOT AXOLOTY_CHECK_CONCURRENCY'
done
```

#### Zenoh hosted sample qualification

Issue [#1093](https://github.com/phynics/axoloty/issues/1093) qualified bounded
actual-length C sample ownership and host receive-pump accounting in
`AxolotyZenoh` (experimental) against pinned `zenoh-c` 1.10.0 and `zenohd`
1.10.0 on the Linux x86-64 development container (`zenoh-offline` and
`zenoh-live` tiers). The ready-sample queue in `CAxolotyZenoh` and poll batches
in `ZenohBinding` are accounted outside `RuntimeFrameBudget`.

1. **Retained `z_owned_sample_t` handles vs. actual-length owned `malloc`
   copies** (`compareRetainedHandlesVsOwnedCopies`, 2 peer samples per strategy):
   - At **8 MiB** (`8,388,608` B): retained handles spent `6,286 ns` in callback
     and `5,797,349 ns` in read/drop (`VmRSS` `192,088 KiB`), whereas actual-length
     copies spent `5,538,443 ns` copying in callback and `1,603,445 ns` releasing
     (`VmRSS` `157,652 KiB`).
   - At **64 MiB** (`67,108,864` B): retained handles spent `3,842 ns` in
     callback and `64,728,586 ns` in read/drop (`VmRSS` `228,900 KiB`), whereas
     actual-length copies spent `71,176,029 ns` in callback and `11,299,194 ns`
     releasing (`VmRSS` `296,852 KiB`).
   - Copying into an actual-length owned allocation in the C callback trades a
     bounded callback copy for immediate release of Zenoh's RX/defragmentation
     buffers and deterministic zeroing on poll, `unsubscribe`, or `close`.
2. **Live `zenohd` 8 MiB and 64 MiB exact/over-limit, small-op progress, and
   teardown** (`ZenohLiveIntegrationTests`, exact CBOR Channel frame + concurrent
   control Channel frame + `+1` byte C peer rejection):

| Limit | Control elapsed | Total elapsed | Peak ready bytes | Peak batch bytes | Start VmRSS | Mid VmRSS | End VmRSS | Process VmHWM |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 8 MiB (`8,388,608` B) | 47.1 ms | 89.1 ms | 8,388,626 | 8,388,608 | 53,868 KiB | 119,624 KiB | 119,624 KiB | 119,624 KiB |
| 64 MiB ref (`67,108,864` B) | 291.9 ms | 623.8 ms | 67,108,882 | 67,108,864 | 103,480 KiB | 367,276 KiB | 347,504 KiB | 497,968 KiB |

Re-run offline and live Zenoh qualification with `make test-tier TIER=zenoh-offline`
and `CONTAINER_NETWORK=host make test-tier TIER=zenoh-live`. Both limits rejected
`+1`-byte outbound publishes synchronously (`capacityExceeded`) and `+1`-byte
inbound frames before C heap allocation (`oversizedSamples >= 1`), recovered
across router restart (`recovers an 8 MiB hosted runtime and binding across router kill and restart`),
and returned runtime ingress/outbound retention counters to zero at shutdown.

### Hosted MQTT qualification (#1091)

`MQTTBinding` keeps the 2,048-byte default and opts into hosted payloads up to 8 MiB through
`MQTTBindingConfiguration(maximumPayloadBytes:base:)`. Both publish and receive
enforce `maximumPayloadBytes`; oversized inbound frames on active profile or
external routes are counted in `oversizedSamples` before `Array` conversion.

- **Wire overhead (`coaty/3` over MQTT 3.1.1 QoS 0):** A 256-byte topic
  (`WireBufferConfig.maxTopicLength`) adds 263 bytes of MQTT framing overhead
  (1-byte fixed header, 4-byte Remaining Length for 8 MiB and 64 MiB frames,
  2-byte topic length prefix, 256-byte UTF-8 topic): `8,388,871` wire bytes at
  8 MiB and `67,109,127` wire bytes at 64 MiB.
- **Pre-admission packet assembly in `mqtt-nio` 2.13.0:**
  `MQTTMessageHandler` drives `NIOSingleStepByteToMessageProcessor<ByteToMQTTMessageDecoder>`,
  which calls `MQTTIncomingPacket.read(from:)` and throws `incompletePacket`
  until `byteBuffer.readSlice(length:)` receives the entire packet (up to the
  MQTT 256 MiB - 1 limit). `MQTTClient.Configuration` has no TCP packet-size
  cap, and `MQTTConnection` / `MQTTMessageHandler` are internal to `MQTTNIO`.
  Consequently, `mqtt-nio` buffers the full incoming packet in its NIO
  cumulation `ByteBuffer` (transport-owned memory outside `RuntimeFrameBudget`)
  before `RuntimeMQTTClient.handlePublish` runs. `RuntimeMQTTClient` rejects
  `info.payload.readableBytes > maximumPayloadBytes` before
  `Array(info.payload.readableBytesView)`, avoiding a Swift `[UInt8]` copy for
  oversized frames.
- **Remediation and deployment restrictions:** Upstream or adapter remediation
  requires a pre-assembly `remainingLength` cap in `mqtt-nio` (or MQTT 5.0
  `Maximum Packet Size` negotiation). Until then, hosted MQTT deployments must
  enforce broker-side `max_packet_size` / `message_size_limit` (for example,
  Mosquitto `max_packet_size` at `8 MiB + 1 KiB`) and isolate publishers per
  [ADR 0017](adr/0017-configurable-payload-limits.md).

`make test-one FILTER=InProcessBrokerBindingTests` exercises exact-limit and
one-byte-over (`8,388,609` B and `67,108,865` B) frames over TCP through pinned
`mqtt-nio` 2.13.0 and `TestMQTTBroker`, plus concurrent small control operations
(`SUBSCRIBE`/`UNSUBSCRIBE` and `Discover`/`Resolve`). `Tests/Support/WireCompatibility/Live/run-mqtt-binding-network.sh`
verifies exact 8 MiB + 256-byte topic delivery and 8 MiB + 1 rejection against
Mosquitto 2.0.11. Measurements on x86-64 Linux (Swift 6.4.3 debug build):

| Payload | Outbound `ByteBuffer` copy | Inbound `Array` copy | Direct binding transfer | Estimated assembly + wire | Runtime loopback max | Concurrent small control max | Process `VmHWM` |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 8 MiB (`8,388,608` B) | 0.69 ms | 3.18 ms | 51.36 ms | 47.49 ms | 95.42 ms | 82.51 ms | 457,628 KiB |
| 64 MiB (`67,108,864` B) | 31.08 ms | 24.81 ms | 349.35 ms | 293.45 ms | 673.60 ms | 560.13 ms | 1,047,516 KiB |

### Common and hosted namespace isolation qualification (#1124)

Issue [#1124](https://github.com/phynics/axoloty/issues/1124) qualifies
Topology A, explicit immutable namespaces, for a 2,048-byte common environment
and an 8 MiB hosted environment sharing one process and one carrier. It does
not change the route grammar, add dynamic namespace selection, require peer
negotiation, or forward traffic between namespaces.

The qualified composition runs two independently owned host runtimes with
different namespaces in one process, with no shared ledgers, subscriptions,
pending operations, presence, or transport lifecycle:

- `common` keeps the 2,048-byte default protocol and binding ceiling.
- `hosted` opts into `RuntimeHostedLimits(maximumPayloadBytes: 8 MiB)` and an
  adapter with the matching declared capacity.
- Constrained receivers hold broad, common-namespace-only interest and the
  common 2,048-byte limit where a binding is present. MQTT uses two 2,048-byte
  constrained clients with `coaty/3/common/DSC/+/+` (sensor-node interest) and
  the legacy `coaty/3/common/#` filter. Zenoh uses one raw constrained observer
  with `axoloty/1/common/DSC/*/*`, `axoloty/1/common/*/*`,
  `axoloty/1/common/*/*/*`, and `axoloty/1/common/**`; captured frames also
  feed `StaticRuntime<16, 2048>` and `StaticFramedRuntime<16, 8056, 512>`.
- Profile-wide transport subscriptions remain namespace-scoped:
  `coaty/3/<namespace>/+/+` and `coaty/3/<namespace>/+/+/+` on MQTT;
  `axoloty/1/<namespace>/*/*` and `axoloty/1/<namespace>/*/*/*` on Zenoh.

Application ceremony (Discover/Resolve, Query/Retrieve, Call/Return,
Advertise/Deadvertise, and Channel telemetry) stays complete inside each
namespace while memory budgets, carrier subscriptions, pending operations,
presence, and lifecycle stay separate. The MQTT qualification
(`mqttTopologyANamespaceIsolationBeforeAndAfterReconnect` and
`mqttFilterAndRouteBoundaryAudit` in `InProcessBrokerBindingTests`) and the
Zenoh qualification (`topologyANamespaceIsolationBeforeAndAfterRouterRestart`
in `ZenohLiveIntegrationTests` and `topologyAKeyExpressionAndRouteAudit` in
`ZenohBindingTests`) prove:

1. **Common discovery, presence, requests, and telemetry.** A common Discover
   answered by a 2 KiB responder, Query/Retrieve, Call/Return, and Channel
   telemetry cross only the common namespace. On `axoloty/1`, a leased
   `ADV:CoatyObject` admission increments the common runtime's active objects
   and expires after its lease through `presenceExpiries()` without appearing
   in the hosted runtime.
2. **Hosted large exchange.** Two hosted 8 MiB participants exchange an exact
   8 MiB encoded CBOR Channel frame while small control traffic continues.
3. **Pre-publication rejection on common.** Publishing a 2,049-byte Channel,
   Discover, or Resolve operation on the common runtime returns
   `.rejected(.capacityExceeded)` without mutating state or publishing a frame;
   the MQTT broker observes no common publication for the rejected operations.
4. **Defensive receive rejection.** The common hosted runtime rejects 2,049-byte
   and 8 MiB inbound profile frames and oversized external IO frames with
   `.rejected(.capacityExceeded)`. `StaticRuntime<16, 2048>` rejects 2,049-byte
   and 8 MiB frames with no state or action change.
   `StaticFramedRuntime<16, 8056, 512>` admits exactly 8,056 bytes and rejects
   8,057-byte and 8 MiB frames with no state or action change.
   `AxolotyRuntime.receive(.externalIo(...))` now rejects payloads above the
   configured protocol maximum with `.capacityExceeded` and a
   `capacityExceeded` diagnostic. Runtimes without hosted limits previously
   reported `.malformedPayload` with no diagnostic.
5. **Zero hosted-large match at constrained receivers before and after
   restart.** The MQTT run disconnects the hosted participants, restarts the
   broker on the same port, reconnects, and repeats the exchange. The Zenoh run
   sends `SIGKILL` to a dedicated `zenohd` on a private loopback endpoint,
   starts a replacement router on the same endpoint, waits for three runtimes
   to recover to `.running` and for common subscriptions to carry traffic
   again, then repeats the exchange. Neither MQTT constrained client observes a
   `coaty/3/hosted/` topic nor does any Zenoh constrained frame capture an
   `axoloty/1/hosted/` route or a hosted-size payload, and `oversizedSamples`
   stays unchanged on constrained receivers.
6. **External IO route boundary.** Exact external routes are outside profile
   namespace matching. Distinct names (`external/common/sensor` and
   `external/hosted/blob`) isolate: the common route receives only its small
   payload and the hosted route receives its 4,096-byte payload. Reusing one
   exact external route name (`external/shared/io`) in both namespaces bypasses
   namespace isolation at the broker or router by design. The hosted side
   receives the 4,096-byte value; the common 2 KiB runtime binding rejects it
   before Swift payload copy or C sample allocation (MQTT before `[UInt8]`
   conversion, Zenoh before C `malloc`), increments `oversizedSamples`, and
   remains `.running`. The runtime and static receive paths also reject the
   oversized frame. Applications must choose distinct external route names;
   narrower external route bounds remain owned by
   [#1114](https://github.com/phynics/axoloty/issues/1114) and the I/O routing
   seam by [#1104](https://github.com/phynics/axoloty/issues/1104).

#### Topology comparison

The owner decision on #1124 selected A as the first qualification target.

| Topology | Isolation point | Discovery | Carrier cost / limitation | Status |
|---|---|---|---|---|
| A: explicit namespaces | Namespace-scoped profile routes at carrier | Separate discovery and lifecycle per namespace | Existing route grammar; no new matching; constrained receivers cannot match foreign namespace routes | Qualified reference deployment |
| B: shared namespace with receive rejection | Application receive path after carrier delivery and assembly | Shared discovery | Carrier still assembles or defragments oversized traffic for constrained receivers before rejection | Not selected |
| C: transport-selective delivery | Carrier subscriptions selected per audience | Shared namespace possible | Requires real audience control and independent MQTT/Zenoh proof | Not qualified |
| D: common discovery, isolated hosted data | Second routing and authority contract | Common discovery preserved | Requires explicit endpoint association, lifetimes, and authority rules | Revisit only for a demonstrated workload |

Device storage and firmware compositions remain owned by
[`phynics/axoloty-embedded`](https://github.com/phynics/axoloty-embedded);
this qualification records host and portable behavior only.

Reproduce the qualification from the repository root:

```sh
make test-one FILTER='mqttFilterAndRouteBoundaryAudit'
make test-one FILTER='mqttTopologyANamespaceIsolationBeforeAndAfterReconnect'
make test-one FILTER='hostRawVsJsonAndEmptyAdmission'
make test-tier TIER=zenoh-offline
CONTAINER_NETWORK=host make test-tier TIER=zenoh-live
```

### Sustained rate

100 msg/s for 10 minutes: zero missed messages, zero allocation in the
hot path (heap stable throughout). The sustained-rate budget is
100 msg/s, but it may only be **approved** when measured clean capacity
is ≥ 125 msg/s — modeled as the `sustainedRate.capacityHeadroomMsgPerS`
field, which must be ≥ 125 when `approved`.

## Phase 4 gate split

The prior single `phase4KillGates` array is split into two arrays whose
order encodes dependency: entry-evidence gates must pass before Phase 3
is reclosed and before Phase 4 work may claim budget compliance;
completion gates belong to Phase 4 completion (#277) and are **not**
prerequisites for beginning Phase 4.

### Phase 4 entry-evidence gates (`phase4EntryEvidenceGates`)

At least 5 gates, each with `id`, `description`, `threshold`, and
`thresholdType`:

1. **`clean-cross-build-flash`** — the firmware cross-build, flash, and device
   smoke succeed from a clean checkout in `phynics/axoloty-embedded` (pass-fail).
   This repository no longer has `make embedded-swift-flash` or
   `make embedded-device-smoke`.
2. **`max-size-wire-pass`** — `make benchmark-wire-bounds` passes with
   all bounds tests green (numeric).
3. **`no-reset-watchdog-race-exhaustion`** — the device benchmark
   completes without watchdog reset, heap exhaustion, or stack overflow
   (pass-fail).
4. **`min-heap-stack-headroom`** — the production `esp32c6-mqtt`
   Embedded Swift free heap ≥ 181,020 bytes; stack high-water ≥ 2,118 bytes
   (numeric).
5. **`sustained-rate-pass`** — 100 msg/s for 10s with zero missed
   messages and zero allocation (numeric).

### Phase 4 completion gates (`phase4CompletionGates`)

At least 4 gates:

1. **`mqtt-vertical-slice-within-budgets`** — the MQTT vertical slice
   operates within the same latency, heap, and stack budgets (pass-fail).
2. **`required-broker-backed-exchanges-pass`** — all required
   broker-backed exchange integration tests pass under deadlines
   (pass-fail).
3. **`reconnect-last-will-under-deadlines`** — reconnect and last-will
   semantics meet their configured deadlines under load (numeric).
4. **`host-axoloty-coatyjs-interoperability`** — the host Axoloty ↔
   CoatyJS reference agent wire interoperability suite passes
   (pass-fail).

Each gate has a pass/fail or numeric threshold, not a "runs once"
criterion. A gate that passes once but fails on a subsequent run blocks
Phase 4 progress until the regression is resolved.

## Validation commands

```text
make test-one FILTER='AxolotyCheckTests'
make verify
make benchmark-wire-allocation
make benchmark-wire-bounds
make test-tier TIER=ci && make test-tier TIER=wire
sh Tests/Support/checks/check-budget-manifest.sh
sh Tests/Support/selftests/test-check-budget-manifest.sh
sh Tests/Support/checks/check-benchmark-wire-allocation.sh
sh Tests/Support/selftests/test-check-benchmark-wire-allocation.sh
```

The Phase 3 (#276) closure and Phase 4 entry require the
entry-evidence gates (and the manifest validator) to pass.
