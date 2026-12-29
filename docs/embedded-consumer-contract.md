# Embedded consumer contract

`docs/embedded-consumer-contract.json` is the machine-readable contract for
firmware that compiles Axoloty portable source outside this repository. The
contract describes Core source and dependency identities. It does not define a
firmware build system, a board, a transport, or a target triple.

## Select the Core checkout

Set `AXOLOTY_SOURCE_DIR` to the canonical absolute path of the selected Axoloty
Git checkout. This variable is the only public local-development override.
Record the checkout's 40-character commit SHA and dirty state in downstream
build evidence.

The `repository` object identifies the expected repository and the revision
format. A downstream lock selects the exact Axoloty revision. The contract does
not contain its own commit because a file cannot name the commit that contains
it.

## Wire profiles

The `wireProfiles` array declares the wire profiles this contract can serve.
Each entry names a `protocolName`/`protocolVersion` pair, its `encoding`, whether
it needs the `_JSONCore` parser (`requiresJSONCore`), and whether it is the
`default` profile.

- `coaty3JSON` is `coaty/3` JSON, requires `_JSONCore`, and is the default. It
  keeps the sealed `coaty/3` wire bytes unchanged.
- `axoloty1CBOR` is `axoloty/1` CBOR and does not require `_JSONCore`.

`axoloty1CBOR` is mandatory. `coaty3JSON` is required only when a declared
profile needs the JSON parser, so the two profiles are not symmetric: every
contract names the CBOR profile, and a JSON-only contract is not accepted.
Exactly one declared profile is the default; `coaty3JSON` is the default when it
is declared, otherwise `axoloty1CBOR`.

`jsonCore` is present exactly when a declared profile sets
`requiresJSONCore: true`. A contract that declares only CBOR profiles omits
`jsonCore`, so a CBOR-only consumer needs no JSON parser. The
`Packages/AxolotyWire` package gates `IkigaJSONCore` behind the default-enabled
`CoatyJSON` SwiftPM trait; build the package with `--disable-default-traits` to
link a CBOR-only `AxolotyWire`.

A CBOR-only build supports Advertise, Discover, Resolve, Deadvertise, Channel,
Update, and Complete through `StaticRuntime`. `StaticRuntimeTests` sends encoded
CBOR frames through a peer runtime, checks payload preservation and lifecycle
state, and verifies Discover/Resolve and Update/Complete correlation. Both
responses leave their requests open. A noncanonical Update reserves two
correlations. Cancel either ID to release both, or drive deadline expiry.
Wrong correlations are rejected without delivery.
These claims apply to the seven families above, not every JSON object-model API.

`ObjectPredicate`, its operator, literal, and expression contracts and aliases,
`ObjectPredicateMatcher`, and `CoatyFilterAdapter` are absent without `_JSONCore`.
The Core gate independently compiles negative probes for each absence.
The JSON `WireReader` initializers are also absent. `BorrowedMessage.reader()`,
its workspace overload, `BorrowedMessage.ownedEvent()`, and
`BorrowedWireEvent.init(message:)` remain available and follow the topic's
profile. CBOR routes decode normally; JSON routes report typed decode errors.
Direct callers can use `WireCodec.reader(bytes:length:)` and
`BorrowedWireEvent.init(eventType:from:)`.

There are no CBOR equivalents for `ObjectEnvelope` decoding,
`ObjectFieldDecoder`, predicates, or filters. JSON envelope decoding throws
`ObjectError(.invalidEnvelope)` without `_JSONCore`. JSON dynamic and typed
object construction, including `BoundedObject.init(envelope:fields:)`, throws
`ObjectError(.invalidObject)` when JSON validation is reached. The four
`ObjectFieldDecoder` decode methods throw `ObjectDecodingError.invalidField`.
The Core fixture executes these failure paths. Component-based envelope
construction remains available; it does not decode JSON.

Selecting `.coaty3JSON` without `_JSONCore` creates a failed reader:
`validate()` and DTO decoding throw `WireDecodeError(.invalidValue)`, and field
accessors return `nil`. `WireCodec.isValidBareValue(_:)` keeps its `Bool`
signature and returns `false` for the unavailable JSON profile.
The JSON string-copy path also throws `invalidValue`. No CBOR implementation
or JSON fallback is provided for these entry points.

The preparation command accepts `--profile` to select a declared profile.
Without it, the report covers every declared profile. When all selected
profiles omit `requiresJSONCore: true`, the report does not require an
`_JSONCore` revision entry and omits `jsonCore` from the
schema-version-1 report. A
selection that includes a JSON profile emits `jsonCore`. The report schema
remains version 1; a CBOR-only selection simply omits `jsonCore`.

`AxolotyObjectModel` exposes `BoundedCBORObject<byteCapacity, fieldCapacity>`
for bounded materialization of an `axoloty/1` object map. It validates and owns
the complete deterministic CBOR bytes, enforces the caller's inline byte and
field capacities, and lends exact encoded field values only during a
synchronous callback. Unknown fields and CBOR-only values such as byte strings
remain in their original CBOR representation; this API does not convert them
to JSON. Existing `BoundedDynamicObject` and `BoundedObject` remain the JSON
object and schema APIs.

## Validate the contract

Run the Core-owned validator from the selected checkout:

```sh
swift run \
  --package-path "$AXOLOTY_SOURCE_DIR/Tools" \
  --scratch-path "$CONSUMER_TOOLING_SCRATCH" \
  axoloty-tool repository validate \
  --embedded-consumer-contract \
  --format json
```

`CONSUMER_TOOLING_SCRATCH` must name storage owned by the downstream caller.
The command reads the contract, the five standalone package manifests, the root
manifest, and the committed SwiftPM locks. It does not resolve dependencies or
use the network.

The command exits with status 1 when the contract and the selected checkout
disagree. Its JSON report contains stable rule identifiers, repository-relative
paths, and actionable messages.

## Resolve `_JSONCore` and the macro executable

Use the standalone `Packages/AxolotyStaticRuntime` package and caller-owned
scratch storage:

```sh
swift build \
  --package-path "$AXOLOTY_SOURCE_DIR/Packages/AxolotyStaticRuntime" \
  --scratch-path "$CONSUMER_CORE_TOOLS_SCRATCH" \
  --disable-automatic-resolution \
  --configuration debug \
  --target AxolotyStaticRuntime
```

The committed standalone lock selects `swift-json`. When the contract declares
a JSON profile, after the build verify that its checkout revision equals
`jsonCore.revision`. Its portable source is at:

```text
$CONSUMER_CORE_TOOLS_SCRATCH/checkouts/swift-json/Sources/_JSONCore
```

Building `AxolotyStaticRuntime` links the macro executable as a build
prerequisite. Building only the macro target compiles its objects but does not
link the executable with SwiftPM 6.4. Locate the output directory with the same
package and scratch arguments plus `swift build --show-bin-path`.

The executable name depends on the build system. SwiftPM's native build system
emits `staticRuntimeMacro.executable`, which ends in `-tool`. Swift Build, the
SwiftPM default from 6.4 across supported platforms, emits the bare target name
without that suffix. A consumer accepts either, preferring the contract
spelling; the preparation report always carries the resolved absolute path, so
a consumer that reads the report needs no name handling of its own. Load it
with:

```text
-load-plugin-executable <absolute-executable-path>#AxolotyStaticRuntimeMacrosImplementation
```

The macro executable, and the `_JSONCore` source when the contract requires
JSON, must remain inside `CONSUMER_CORE_TOOLS_SCRATCH`.

## Compile the portable modules

Compile the five entries in `portablePackages` with the ordered arguments in
`swift.requiredCompilerFlags`. Resolve every `packagePath` and `sourcePath`
relative to `AXOLOTY_SOURCE_DIR`, and reject paths that escape that checkout.

The following paths are private and unsupported:

- Axoloty's root `.build` directory.
- Parent-directory checkout discovery.
- Files under Axoloty `Tests/`.
- ESP-IDF component names and build directories.

Consumers may add platform flags, a target triple, and SDK-specific integration.
Those settings do not change the Core contract.

## Compile the Zenoh Core module

`AxolotyZenohCore` is a separate portable module. It is not a sixth entry in
`portablePackages`, which remains the same five-module sequence above. The
preparation report exposes it separately as `zenohCore` with the absolute
`sourceDir`, module name, façade module name, façade header path, header SHA-256,
and a generated module-map path.

The generated `CAxolotyZenoh/module.modulemap` lives in caller-owned scratch and
imports only the reported `axoloty_zenoh.h` header. Use it when compiling the
reported Swift source directory, after `AxolotyWire` is available. The header
digest identifies the exact C declarations used by the Swift module. The Core
commit and dirty flag continue to identify the selected checkout.

Firmware supplies the `axoloty_zenoh_*` implementations. The contract does not
export or link the host `CZenohC` system library, `zenoh-c`, the host C
implementation, or the `AxolotyZenoh` runtime adapter. The Core-side
`zenoh-core-embedded` gate compiles this module for RISC-V Embedded Swift and
checks that only façade and supported runtime symbols remain unresolved.

## Supported preparation hosts

Linux through the pinned container is the reference host and the one required
CI uses. macOS preparation is [best effort](./SUPPORT_MATRIX.md#platforms)
(macOS CI covers host smoke only; required CI runs in the Linux container). The portable packages declare a 26.0 Apple platform floor,
and preparation accepts the Swift Build macro executable name. The firmware
build itself needs ESP-IDF in the container.

## Supported preparation command

An external firmware checkout obtains Core paths and build-time tools from the
supported command. Set `AXOLOTY_SOURCE_DIR` to an existing canonical
Axoloty checkout, and provide absolute paths owned by the caller. The command
accepts local changes and reports them as `dirty: true`; use a clean checkout for
release evidence.

```sh
axoloty-tool embedded consumer prepare \
  --scratch /tmp/axoloty-consumer-tools \
  --output /tmp/axoloty-consumer-preparation.json
```

Pass `--profile axoloty1CBOR` to prepare a CBOR-only consumer from a contract
that declares both profiles. The report's `selectedWireProfiles` records the
selection. Preparation omits `jsonCore` for that selection. Preparing the
static-runtime target also builds its macro executable prerequisite. The
CBOR-only Core compile and link gate proves that the selected modules do not
import or link `_JSONCore`. Without `--profile`, preparation selects every
profile in the contract and includes `_JSONCore` when any selected profile
requires it.

The command validates the contract before invoking SwiftPM, builds
`AxolotyStaticRuntime` with the committed lock and
`--disable-automatic-resolution`, and emits the same versioned JSON report
that it writes to `--output`. It does not inspect `Tests/Support`, firmware
files, ESP-IDF, or hardware. Scratch and output paths must be outside Core.

The report has schema version 1 and contains the Core commit and dirty state,
the contract SHA-256, Swift 6.4 compiler flags, the five portable source
directories in dependency order, the locked `_JSONCore` revision and source
when a declared profile requires the JSON parser, the static-runtime macro
executable and scratch directory, and the separate `zenohCore` source and
façade metadata. A CBOR-only contract omits `jsonCore`; every other field is
unchanged. The `zenohCore` object contains:

- `module` and `sourceDir` for `AxolotyZenohCore`;
- `facadeModule` and `facadeHeader` for the `CAxolotyZenoh` C module;
- `facadeHeaderSHA256` for the exact header bytes; and
- `moduleMap`, a generated module map inside caller-owned scratch.

Consumers must treat paths as absolute and reject reports with an unknown
schema or a path outside the declared Core or scratch roots. Existing consumers
may continue to use the five `portablePackages` entries and ignore `zenohCore`.

## Constrained publication admission (experimental)

A binding that carries 128 route bytes and 512 encoded payload bytes can opt
in through `@_spi(AxolotyExperimental)`. Both limits are local. The binding
must use the same namespace and profile when it renders the actions it drains.

- For a static binding, import the SPI from `AxolotyProtocol` and
  `AxolotyStaticRuntime`. Construct `ProtocolRouteBudget(namespaceBytes:maximumBytes:)`
  with the namespace's UTF-8 count and 128. Pass it as `routeBudget:` alongside
  the definition and classifier to `StaticRuntime` or `StaticFramedRuntime`
  with a frame capacity of 512. Check any fixed Advertise envelopes owned by
  the application with `checkAdvertisement(_:codec:)` before connecting,
  using the same profile and 512-byte codec limit.
- For a host, import the SPI from `Axoloty`. Set `protocolMaximumTopicBytes`
  to 128 and `protocolMaximumPayloadBytes` to 512, then call
  `enforcingPublicationLimits()` on those capacities. Without this opt-in the
  topic setting continues to limit ingress only.

Declare the families the binding uses, including replies and lifecycle events.
Startup checks the minimum legal route of each family. It also checks the
host's registered Channel identifiers, Call operations and lifecycle frames.
A 40-byte namespace fits a CBOR Discover with two UUIDs exactly. At 41 bytes
a Channel-only binding can still use a one-byte identifier.

The processor checks concrete routes before committing local state. It counts
decoded filter bytes, both separators of an object-type filter and the full
correlation level. A dual Advertise must fit both routes and both action slots.
A host replay reuses the admitted publication on the same binding. Successful
admission cannot guarantee delivery. A subsequent carrier failure can occur
after the first publication has left the device.

## External firmware proof

The ESP32-C6 build, flash, and device-qualification proof that consumes this
contract lives in
[`phynics/axoloty-embedded`](https://github.com/phynics/axoloty-embedded).
That repository selects a Core checkout with `AXOLOTY_SOURCE_DIR`, runs
`axoloty-tool embedded consumer prepare`, and owns its firmware, toolchain,
device, and evidence artifacts. This repository keeps the contract, the
preparation command, and the hardware-free portability gate below.

## Verify Core portability

Run the required hardware-free consumer gate through the repository entry
point:

```sh
make check-embedded-core-consumer
```

The gate compiles `_JSONCore` and all five portable packages for the repository's
RISC-V Embedded Swift test target when the contract declares a JSON profile. It
then compiles a real `@StaticIoActor` consumer with the resolved macro
executable and performs a relocatable link of the resulting objects. A second
leg compiles and links a CBOR-only consumer that imports no `_JSONCore` and
asserts that the linked objects carry no JSON symbols. It also compiles and
links the full five-module portable graph plus a static-runtime consumer with
no `_JSONCore`, then checks that link for JSON symbols. The gate also
recompiles the full graph in Embedded Swift mode for the host
and executes `Tests/Support/fixtures/embedded-cbor-core-consumer.swift` without
`_JSONCore`. Its preconditions check bounded object materialization, all seven families
through `StaticRuntime`, and the JSON-only typed failures above. The host
executable is inspected for `_JSONCore` symbols too. Negative compilation
probes prove the predicate and filter absences, and that the JSON initializer of
`WireReader` does not compile without `_JSONCore`. Two more probes check the gate
itself: an object with an unknown symbol must be refused, and a failed
precondition must stop the host executable. The RISC-V leg
is compile and partial-link evidence only: the repository has no hardware-free
RISC-V execution runner. A CBOR-only contract therefore
omits `_JSONCore` preparation and still compiles the complete selected
profile. The gate reads
Core sources
and caller-owned scratch
storage only. It does not read the firmware project, invoke ESP-IDF, use a
broker, or probe hardware. Portable targets also enable the Swift 6.4
`EmbeddedRestrictions` warning group as an advisory host-build signal; this
RISC-V consumer build remains the enforcing gate for language and standard
library compatibility.

The target triple and linker are test-gate implementation details. They do not
extend the downstream contract described by
`docs/embedded-consumer-contract.json`.

## Family evidence

All seven claimed families have host `StaticRuntimeTests` round-trip evidence.
The hardware records live in `phynics/axoloty-embedded`; Core verification does
not reproduce them or touch devices.

Advertise, Discover, Resolve, and Channel have ESP32-C6 sensor-node evidence in
[embedded pull request #127](https://github.com/phynics/axoloty-embedded/pull/127).
The `axoloty/1` CBOR record is the
[Zenoh sensor-node runtime record](https://github.com/phynics/axoloty-embedded/blob/main/docs/evidence/esp32c6-sensor-node-zenoh-sensor-node-runtime.json):
a host peer on the Core runtime observed Advertise, Resolve, and 55 readings
over 11 metrics samples. Resolve answers a Discover from that peer, so Discover
is covered through the same exchange. This document cites only the Zenoh
record as CBOR evidence, because 1.0 Zenoh carries only `axoloty/1`.
Deadvertise has separate device evidence from the two-device
[CBOR Zenoh agent exchange](https://github.com/phynics/axoloty-embedded/blob/main/docs/evidence/esp32c6-zenoh-agent-test-a.json):
the record reports ten deterministic `axoloty/1` cases passed on ESP32-C6, and
[the exchange validator](https://github.com/phynics/axoloty-embedded/blob/main/Tests/embedded/agent-validator.mjs)
includes `exchange:deadvertise`. That record covers the agent firmware, not
sensor-node, so it does not establish a sensor-node Deadvertise check. Update and Complete have host
evidence only; neither has device evidence.

## Validate the repository cutover

The required `repository-cutover-boundary` gate verifies this contract from the
Core side: it rejects contract paths that leave the checkout or enter private
Core layout, keeps `AXOLOTY_SOURCE_DIR` the only documented local override, and
pins the required plan against firmware and hardware coupling. With
`AXOLOTY_EMBEDDED_COMPARE_DIR` it audits a firmware checkout, its lock, and its
recorded evidence against this Core checkout:

```sh
AXOLOTY_EMBEDDED_COMPARE_DIR=/absolute/path/to/axoloty-embedded \
  Tests/Support/checks/check-embedded-cutover.sh
```

Set `AXOLOTY_EXPECTED_CORE_REVISION` to also require one locked revision, for
example for a release candidate.
