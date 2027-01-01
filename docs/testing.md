# Axoloty testing strategy

Axoloty uses a layered suite. Fast, deterministic tests provide the default
development signal; broker-backed and cross-language tests prove behavior that
cannot be established in-process. CoatyJS 2.4.x is the wire-compatibility
oracle. Legacy CoatySwift is useful historical evidence, but is not a required
interop target.

## Test target ownership

Ordinary Swift tests live under `Tests/AxolotyTests` and are safe for the
hardware-free verification path. Live interoperability subjects live under
`Tests/AxolotyLiveWireTests`. The live runners enable them through environment
variables. The same target holds `InProcessBrokerBindingTests`, which uses an
in-process broker and runs in the `ci` category. Shared deadline and confirmation
helpers live in the non-product `AxolotyTestSupport` target. Portable wire tests
live under `Packages/AxolotyWire/Tests/AxolotyWireTests`; both the standalone
package and root package expose that package-owned test target. `Tests/Support`
contains orchestration scripts and fixtures outside SwiftPM test discovery.
Test targets use recursive directory ownership; individual Swift test files
must not be added to a manifest source allowlist or exclusion list.

Tests can stop independent in-process brokers in parallel. `TestMQTTBroker.stop()`
waits for the listener to close on its dedicated NIO thread so a replacement can
bind the port. It schedules event loop shutdown and returns without waiting for
Dispatch to finalize the group. Observe client disconnects explicitly when they
are part of the assertion.

The versioned, typed execution manifest is the sole source of truth for
commands, filters, deadlines, expected duration, cadence, required local/CI
gates, network/broker/hardware policy, resource ownership, isolation lanes,
dependencies, and artifacts:
[`Tests/Support/test-tiers.json`](../Tests/Support/test-tiers.json). Swift
`AxolotyTooling` loads this file for every plan; the Node validator and its
self-tests validate the same document. Each maintained `Tests/**/*.test.mjs` /
`Tests/**/test-*.sh` harness self-test is mapped to exactly one owning category.
Validate the contract with:

```sh
node Tests/Support/validate-test-tiers.mjs
```

The validator checks category metadata and resolves every self-test against
the nodes of the category that owns it, failing if a maintained self-test is
unmapped, owned by more than one category, or owned by a category whose nodes
never run it. It also checks Makefile wrapper ownership when invocation data is
available. Filtered Swift nodes are checked against their owning package's
discovered test targets, files, and suites; each alternation branch must match,
and production symbols are not accepted as test selectors. It does not invoke
Swift; `make test-tier TIER=ci` is the standard Makefile path for the complete
hardware-free category. Build and test execution must always use the root
Makefile and Podman.

The required G3 object-model gates include the portable package graph and
`g3-object-boundary`. `Tests/Support/checks/check-axoloty-object-boundary.sh`
checks the production packages and their Embedded Swift source inclusion; its
paired `test-check-axoloty-object-boundary.sh` uses a synthetic fixture to prove that
Foundation, MQTT/NIO, logging, actors/controllers/lifecycle, growable
`Array`/`Dictionary`, global mutable state, forbidden manifest dependencies,
and missing source inclusion are rejected. The same boundary policy is
enforced by ordinary verification and the release checkpoint.

## Canonical `axoloty-tool` workflow

The Swift `axoloty-tool` executable is the control plane for build and test
orchestration. Invoke it through the lightweight Makefile wrapper so Linux
execution continues to use the pinned development container:

```sh
make verify
make test-one FILTER='AxolotyCheckTests'
make test-tier TIER=ci
make explain TIER=ci
```

`make verify` runs the ordinary pre-PR plan from the manifest. Commit your
changes first: the `embedded-core-consumer` node rejects a checkout with
uncommitted or untracked files. The full local
`make test-tier TIER=ci` selects the same plan; run one, not both, for a given
revision. `make verify-ci` runs the mandatory CI plan and support gates. Use
`AXOLOTY_OUTPUT=json` for parseable manifests or `AXOLOTY_OUTPUT=human` for
streaming progress and summaries. `FILTER` is passed as one argv element, never
through a shell command string. `make explain` prints the graph, durations,
deadlines, policies, locks/lanes, and artifacts without running plan nodes.
The Make wrapper can still build the pinned image and bootstrap tooling. For
read-only inspection without that setup, read the [test manifest](../Tests/Support/test-tiers.json).
`axoloty-tool wire verify` checks offline wire fixtures without a broker. Use
`make test-tier TIER=wire` for live CoatyJS interoperability. For the other
tooling plans, use
`make axoloty-tool AXOLOTY_TOOL_ARGS='test tooling'` or
`make axoloty-tool AXOLOTY_TOOL_ARGS='check'`.

### Required Linux timing and cache policy

The required Linux plan warns when its warm-cache duration reaches 20 minutes.
This warning does not fail the plan or replace a deadline. The plan has a hard
deadline of 60 minutes. The container command has an outer limit of 80 minutes,
and the GitHub Actions job has a limit of 90 minutes, so the job can restore
caches, start the container, and publish diagnostics.
The six-run investigation baseline was:

| Measurement | Median | p95 |
|---|---:|---:|
| Canonical plan | 17m21s | 17m48s |
| Required Linux job | 18m58s | 19m32s |

Each plan invocation writes command artifacts below
`.testing/runs/<run-id>/invocations/<invocation-id>/commands/`. The primary CI
invocation also writes
`.testing/runs/<run-id>/reports/<invocation-id>-verify-ci.json` and the matching
Markdown summary. CI rejects missing, incomplete, or multiple primary reports.
It uploads both reports, every command artifact, and
`.testing/required-checks.log` on success and failure.

Required Linux checks restore two independent caches. The SwiftPM download
cache uses an exact dependency key. The Swift compiler cache may restore the
most recent cache for the current image and manifest identity. Only a
successful push to `main` may save a new Swift compiler cache. Pull requests
restore caches but never publish them.

Ordinary verification, local and CI, runs the G6 inventory and
non-divergence checks without `g6-public-products-build`. The release
checkpoint keeps the public-product build, which compiles every product in
debug and release configurations.

The `examples-tests` node runs `swift test` in the `Examples` package. It builds
the published examples as a separate consumer package and runs the thermometer
example against the in-process broker.

Process-global signal, logging, environment, and fixed-port tests are declared
as separate Swift invocations/lanes. The canonical graph executor overlaps two
nodes only when both declare `"concurrency": "parallel"`, their dependencies
have passed, and their lanes and resources do not conflict. Every other node
runs alone. The number of active nodes is limited by available CPUs and memory,
with a maximum of four. Set `AXOLOTY_CHECK_CONCURRENCY=1` to force serial
execution. Ordinary Swift tests may still use their own internal parallel
execution. Ordinary verification declares hardware forbidden and never probes
or reserves a device; device qualification runs in `phynics/axoloty-embedded`.

On macOS, `axoloty-tool check` selects the same host and offline-wire checks but omits the
Linux-only Embedded Swift gate and the Core API comparison. This is an explicit
platform capability difference, not a silent skip. Ordinary verification uses
only an in-process MQTT broker, and wire parser correctness never requires a
broker. Evidence from an external broker comes only from the live-wire workflow.

The G3 object-model foundation is required coverage within the `ci` category.
The category validates the bounded model tests, schema/model packages, and
source/dependency boundary. Its host and sanitized evidence nodes are included
in required verification and release-checkpoint plans. On Linux, the separate
`embedded-core-consumer` gate compiles the object model with every portable
Core module and a real macro-expanded consumer. This proof does not use an
ESP-IDF component or firmware checkout; platform filtering omits it on macOS.
The required G3 evidence nodes additionally record measured layouts, heaptrack
allocation growth, deterministic edit/read behavior, sanitizer results, and
release size/timing under `.testing/g3-object-model/<candidate-sha>/`.

G4 runtime boundaries are required nodes in the `ci` category, not a deferred
migration tier. The manifest covers the protocol lifecycle, static runtime,
host runtime, MQTT, and IO routing. The same category also runs the
optional-product workflow tests. Use `make test-one FILTER=...` for a focused suite and
`make test-tier TIER=ci` for the complete hardware-free coverage; a filtered
process must select a real test target rather than a root-package zero-test
selection.

## The test categories

A category says what a run needs, and that is the only axis. Every node in the
manifest belongs to `release`. Most nodes also belong to one narrower category;
a few, such as `build`, are shared by several.

| Category | Command | Needs | Runs |
|---|---|---|---|
| `ci` | `make test-tier TIER=ci` | The pinned container | Everything that needs no broker infrastructure and no attached board. Every pull request. |
| `wire` | `make test-tier TIER=wire` | Containers, a broker, the CoatyJS image | Live CoatyJS interoperability, with the host runtime bridge. |
| `wire-cbor` | `make test-tier TIER=wire-cbor` | The pinned container; no broker or hardware | Offline `axoloty/1` CBOR coverage: the golden corpus and the host/static trace-parity replay. Every pull request. |
| `embedded` | `make test-tier TIER=embedded` | The pinned container; no firmware or hardware | Core Embedded Swift compatibility: portable-module compilation, macro expansion, and RISC-V linkage. |
| `zenoh-offline` | `make test-tier TIER=zenoh-offline` | The pinned container and network access for the pinned `zenoh-c` archive; no router | `AxolotyZenoh` package tests, the `AxolotyZenohCore` Embedded Swift compile gate, and the comparison of the public `AxolotyZenoh` symbols with the last release. |
| `zenoh-live` | `make test-tier TIER=zenoh-live` | Network access and a pinned `zenohd` router, which the tier starts | Live host integration through the router. Opt-in. |
| `release` | `make test-tier TIER=release` | Whatever the host has | The categories above except `wire` and `zenoh-live`, plus the Apple-host oracle and the release consumer checks. CI runs the two live categories, and the release checkpoint reports them as covered by CI. |

`make verify` runs the `ci` category, and is the ordinary pre-PR command.
`make test-one FILTER=...` runs one bounded suite or filter. There are no
per-subject Make targets: a single suite is reached through `test-one`, and a
group of them through its category. `make explain TIER=...` prints a
category's commands, policies, locks, and artifacts without executing its
plan nodes.

`test-one` searches the root package first, then the package alternates the
manifest declares (currently `Tools`); the root package already builds the
portable `Packages/*` test targets by path. A filter the manifest places in a
package is tried there directly, and an unlisted filter falls through until a
package runs a test. When no package selects a test, the command names every
package it searched instead of reporting an empty run.

Execution policy lives in the manifest, not in Make recipes or shell front
controllers. The tier validator enforces that `requiredGates` is exactly the
set of `ci` nodes marked required and available both locally and in CI, that
`release` contains every node, that no hardware node hides in a
hardware-forbidden category, and that every self-test is run by some node of
the category that owns it.

## Category budgets

| Category | Purpose | Dependencies | Default timeout | Required cadence |
|---|---|---|---:|---|
| `ci` | Build, unit, module, offline wire, independent golden-corpus decode, boundary, and harness self-test coverage | Container only | 60 min | Every PR |
| `wire` | Representative Axoloty/CoatyJS interoperability plus CoatyJS reference-wire protocol coverage | Containers, broker, CoatyJS image | 60 min | Protocol-facing PRs (enforced by the `Live CoatyJS compatibility gate`); full run before merge |
| `wire-cbor` | `axoloty/1` CBOR golden-corpus round trips and host/static trace parity | Container only | 30 min | Every PR |
| `embedded` | Core Embedded Swift compatibility on the pinned Linux container | Container only | 60 min | Every PR |
| `zenoh-offline` | Router-free Zenoh package tests, the portable-core compile gate and the public API comparison | Container, pinned `zenoh-c` archive | 60 min | PRs that match the `zenoh-offline.yml` path list |
| `zenoh-live` | Live host integration through a pinned `zenohd` | Container, network, pinned `zenohd` | 60 min | PRs that match the `zenoh-live-main.yml` path list |
| `release` | Everything above except `wire` and `zenoh-live`, plus the Apple-host oracle and release consumer checks | Whatever the host has | 300 min | Release candidates |

The subsections below describe the kinds of test that make up `ci`; they are
groupings of intent, not separate commands.

### Smoke

The `build` node compiles the package in the canonical development container.
It catches manifest, dependency, and compile failures. It must not start a
broker or download anything after the container image and Swift dependencies are
cached.

### Unit

Unit tests target deterministic transformations: matching, topic parsing and
generation, payload coding, identifiers, configuration defaults, and value
semantics. Prefer table-driven cases. A regression fix should receive a focused
test when its behavior can be expressed without sleeps, networking, or global
state.

Not every getter warrants a test. Unit tests are most valuable at branches,
boundary values, error paths, and protocol-significant transformations.

### Module

Module tests exercise a coherent subsystem through stable boundaries. Priority
modules are payload coding, communication topics, object registration, object
lifecycle, subscription routing, MQTT adapter state transitions, and logging.
Use deterministic fakes for clocks, ID sources, and transports where those are
not the subject under test. Broker-backed module tests are appropriate for the
MQTT adapter itself.

Wire parser robustness tests (malformed input, truncation, corruption, nesting
and size limits, parser work bounds) belong to the module tier. A regression
found by external testing becomes a committed example fixture before the bug is
closed.

### Broker-backed transport evidence

The required `g4-mqtt-binding-inprocess` node tests `MQTTBinding` against the
in-process `AxolotyTestBroker`. It needs no external broker or fixed port. No
required node uses an external broker. Use `make test-tier TIER=wire` for
fresh broker/reference-agent evidence; it owns the broker lifecycle and records
the required captures and logs. A new broker-backed product contract must add a
real test target and evidence plan before it joins a required category.

### Wire compatibility

Wire tests treat CoatyJS 2.4.x as the compatibility oracle. The required
interoperability gate uses representative coverage in both directions:

| Direction | Requirement |
|---|---|
| CoatyJS producer -> Axoloty consumer | The offline CoatyJS Advertise fixture is decoded by Axoloty |
| Axoloty producer -> CoatyJS consumer | The live Axoloty Advertise is received and decoded by CoatyJS |

The `wire-capture-core` scenarios create both endpoints in CoatyJS. They are
reference-wire coverage for exact topics, correlations, flags, and semantic
payloads. Other live nodes test Axoloty against CoatyJS:

- `wire-capture-reverse-core` sends Deadvertise, Channel, Discover/Resolve,
  Query/Retrieve, Update/Complete, and Call/Return from Axoloty.
- `wire-capture-js-to-axoloty` and `wire-capture-js-to-axoloty-core` send
  Advertise, Deadvertise, and Channel from CoatyJS.
- `wire-capture-io-js-to-modern` sends an IO association from CoatyJS.

For each supported communication pattern, tests verify exact MQTT topic,
protocol version, namespace, correlation relationships, QoS and retain flags,
plus semantic JSON. Raw JSON key order, generated UUID values, timestamps, and
client IDs may be normalized only when the scenario proves their relational
meaning. Payload field presence, `null` versus omission, numeric values, array
order, topic levels, QoS, and retain behavior must never be normalized away.

Offline fixtures make PR feedback fast and preserve protocol evidence. Live
tests are authoritative when a fixture and a pinned reference implementation
disagree. Golden data is regenerated only in a dedicated, reviewed change that
states the wire difference and the exact reference version. The
`coaty/3`/`axoloty/1` corpus under
`Tests/AxolotyTests/WireCompatibility/Golden` is regenerated with
`npm run golden:generate --prefix Tests/Support/WireCompatibility/tool`.
`make test-one FILTER='WireGoldenCorpusTests'` proves profile round-trip byte
identity, and `npm run verify:golden --prefix
Tests/Support/WireCompatibility/tool` independently decodes every CBOR golden
with `cbor-x`. A CBOR-only case, such as an Advertise carrying the presence
lease, declares `cborOnly` and an explicit JSON surrogate in the manifest. The
corpus still decodes and re-encodes its CBOR bytes, but JSON byte identity is
not claimed for a value `coaty/3` cannot express.

The CI `Live CoatyJS compatibility gate` (issue #457) enforces this record:
protocol-affecting PRs must run the live suite to completion and upload the
captures, manifest, and verifier logs as artifacts. See
`docs/wire-compatibility.md` for the authoritative
protocol-affecting path list and the `live-wire-exemption` label convention
for a recorded, expiring reviewed exemption. The path list does not include every
package that can change wire behavior; run `make test-tier TIER=wire` for the
[packages it leaves out](./wire-compatibility.md#ci-enforcement-of-live-wire-evidence).

## Determinism and isolation

- Pin container images and CoatyJS dependencies. Record the exact versions in
  every live-test artifact bundle.
- Give each scenario a unique MQTT namespace, client IDs, broker network, and
  output directory. Tests must be safe to run concurrently.
- Root-level Make invocations provide a unique `AXOLOTY_RUN_ID`; wire outputs
  inherit that run namespace. Collision-prone external resources such as the
  fixed MQTT port use named cross-process leases with bounded contention
  diagnostics, while independent named resources remain concurrent.
- Inject or record clocks, UUIDs, random seeds, and retry schedules.
- Never depend on test execution order or artifacts from an earlier test.
- Poll an observable condition with a deadline instead of sleeping for an
  assumed amount of time.
- Use monotonic time for deadlines. Timeout failures must say what condition
  was awaited and include the relevant logs.
- Avoid public internet access during tests. Reference images and dependencies
  are prepared before execution.

## Compiler warning policy

The canonical Swift builds treat warnings as errors
(`swift build -Xswiftc -warnings-as-errors`). That global switch is the policy:
a new warning fails the plan rather than being suppressed.

Swift 6.4 adds `@diagnose` (SE-0522) for narrowly scoped warning control. It is
**not adopted as a general suppression mechanism**. The zero-warning build is
retained, and a diagnostic is fixed rather than silenced. If a migration makes a
suppression unavoidable for a bounded interval, it must be a temporary,
expiring entry in `docs/architecture-exceptions.yml` with an owner and a removal
deadline, and it must never mask a protocol, ownership, concurrency, or
wire-compatibility diagnostic.

Swift 6.4 module selectors (SE-0491, `Module::Name`) are adopted only where an
unqualified name is genuinely ambiguous. The current source has no such site, so
there is no module-qualified reference to convert. Trailing closures after array
or dictionary literals (SE-0508) are permitted where they read more clearly;
they are a style choice, not a requirement.

## SwiftPM build system

The repository adopts Swift Build, SwiftPM's default build system in Swift
6.4, on the canonical Linux verification path. Its artifacts live under
`out/` rather than SwiftPM's former target-triple directories, and its test
runner is built per test target. CI caches compiler intermediates, module and
compilation caches, index records, and planner metadata from that layout, but
not final products. Tooling must ask `swift build --show-bin-path` for product
locations instead of constructing a path from the scratch directory. The
`--build-system native` fallback is not enabled.

## Swift Testing 6.4

`ByteSlice` and `TopicView` provide `CustomTestReflectable` mirrors in test
targets. A failed expectation shows the byte-slice length, up to 64 bytes of
hex, and up to 96 bytes of decoded text. A topic mirror shows its level count,
full text, namespace, and source ID. Truncated fields include an ellipsis.

Use `make test-one` to repeat one test through the canonical tooling path:

```sh
make test-one FILTER='flakyTest' REPEAT=20 REPEAT_UNTIL=fail
```

`REPEAT` must be a positive integer. `REPEAT_UNTIL` accepts `pass` or `fail`
and requires `REPEAT`. Omit it to repeat the selected test unconditionally up
to the maximum. The `test-one` command maps these options to SwiftPM's
`--maximum-repetitions` and `--repeat-until` flags. Use `REPEAT_UNTIL=fail` to
reproduce intermittent failures such as #827.

Wire-compatibility tests do not attach captured frames to individual Swift
Testing issues. The wire gate already preserves `capture.jsonl`, verifier logs,
and replay commands in its failure artifact bundle. Attaching the same frames
would duplicate that data.

### Counting tests

Do not count or compare the "started" and "passed" lines of a captured run. Both
can be missing for a test that ran:

- In Swift 6.4, `swift test` reads the output of the tests in pieces of up to
  4,096 bytes. It drops a piece that is not valid UTF-8, for example because the
  piece ends inside a symbol such as `✔`
  ([swift-package-manager#10636](https://github.com/swiftlang/swift-package-manager/issues/10636)).
  The rest of the symbol makes the next piece invalid too. The
  [fix](https://github.com/swiftlang/swift-package-manager/pull/10647) is on the
  branch for Swift 6.5 and is not in 6.4.0 to 6.4.4.
- A test argument that contains a NUL byte cuts its line, and the next line
  continues on it.
  [swift-testing#1888](https://github.com/swiftlang/swift-testing/pull/1888)
  removes this fault.

Use these facts instead:

- The exit code says whether the run passed.
- The summary line "Test run with N tests" of each test product gives the number
  of tests. It includes skipped tests. If the line is missing, the number is
  unknown, not zero.
- Test arguments and the output of a test can contain lines that look like
  summary lines. The tooling tests print some. Do not add up all lines that
  match.
- For an exact list of results, open `make shell` and run `swift test` with
  `--event-stream-output-path <file> --event-stream-version 0`. The console
  output does not affect that file.

## Timeouts

The tier timeout is a hard upper bound for the complete tier. Individual
network operations should normally use 5 seconds locally and at most 15
seconds on CI. A timeout is a failure, not an automatic retry. Teardown gets a
separate short deadline and must terminate containers even after assertion
failure.

Any timeout increase requires evidence that the expected operation is
legitimately slower. It must not be used to hide missing readiness signals or
races.

## Failure artifacts

Broker-backed and live-wire runs retain an artifact directory on failure. It
must contain, where applicable:

- `manifest.json`: tier, scenario, UTC start time, git revision, reference
  versions, image identifiers, platform, and random seed;
- `capture.jsonl`: lossless MQTT publications including topic, raw payload,
  QoS, retain flag, and ordering;
- `mosquitto.log`, `axoloty.log`, and `coatyjs.log`;
- verifier output and Swift Testing/JUnit output;
- minimized generated input or a replay command.

Successful PR runs may discard bulky captures after verification. Release runs
retain a compact manifest and summary even on success. Artifacts
must not contain credentials or user data.

## Flake policy

A failing required test blocks the change. CI must not silently retry tests.
One explicit diagnostic rerun may be performed to classify a failure, and both
attempts remain visible. If the rerun passes, the test is flaky rather than
green.

Known flakes require an owner, tracking ticket, captured evidence, and removal
deadline. Quarantine moves a scenario out of the required gate but keeps it
running and reporting; it is never expressed as a skipped assertion in the
main suite. Protocol compatibility tests and repeatable regressions are not
eligible for quarantine. Fix or revert newly introduced flakes before merge.

The release gate requires no unresolved compatibility flake.

## Manual macOS oracle

Required CI runs on Linux with Podman. macOS verification is manual and
[best effort](./SUPPORT_MATRIX.md#platforms). Each recorded run covers its
tested OS, toolchain, architecture, and scenarios. iOS remains experimental
and requires [separate device validation](#manual-iphone-mqtt-check).

Before a release candidate, and after changes to TLS, networking, package
platform declarations, or Apple availability code, run on a macOS 26.0+
host:

1. Record macOS, Xcode, Swift, and architecture versions.
2. Resolve the package from a clean checkout and run the full Swift Testing suite.
3. Run the representative Axoloty/CoatyJS Advertise checks in both directions
   against a broker reachable by the Mac, plus the CoatyJS reference-wire
   scenarios for implemented core patterns.
4. Exercise TLS with a test CA and verify rejection of an untrusted endpoint.
5. Attach logs, result bundle, wire captures, and the completed version record
   to the release ticket.

On macOS, tests that keep large fixed-capacity runtime fixtures across calls use
the `LargeStack` trait. It gives their Swift jobs 4 MiB of stack in debug builds
where the compiler can materialize several copies. The host creation and session
stack measurements run separately and retain their 400 KiB and 100 KiB limits.

For the untrusted TLS check, record the broker's handshake error and verify it
received no MQTT CONNECT. On macOS, Network.framework can withhold the failure
from MQTTNIO until the connection deadline. Axoloty forwards a connection error
as soon as MQTTNIO supplies one. If the timer wins, the result is
`brokerUnavailable` after `connectionTimeoutMS` (10 seconds by default).
That timeout alone cannot distinguish a trust failure from an unreachable
broker. For 1.x we keep system trust and full certificate verification and
make no guarantee of an immediate certificate-specific error
([#1418](https://github.com/phynics/axoloty/issues/1418)).

Legacy CoatySwift 2.4.0 may be run as an informational oracle when investigating
a historical discrepancy. Its failure does not override a documented CoatyJS
contract or block Axoloty unless the release explicitly promises that legacy
behavior.

## Manual iPhone MQTT check

iOS remains experimental and unvalidated. Record the build and the device
observations separately in [#1372](https://github.com/phynics/axoloty/issues/1372).

### Build both products

1. On a Mac with Xcode and Swift 6.4, record `xcodebuild -version`,
   `xcrun swift --version` and the Axoloty commit. Create a temporary iOS
   App project named `MQTTProbe` outside this checkout. Set the app’s minimum
   deployment target to iOS 26.0.
2. [Add the package](https://developer.apple.com/documentation/xcode/adding-package-dependencies-to-your-app)
   from `https://github.com/phynics/axoloty.git` at that exact commit. Link
   both `Axoloty` and `AxolotyMQTT` to the app target. Import both modules in
   the app source. Keep the default package traits.
3. From the directory containing `MQTTProbe.xcodeproj`, build for the device
   SDK and save the build log and the app’s resolved dependency versions.

```sh
xcodebuild -project MQTTProbe.xcodeproj -scheme MQTTProbe \
  -destination 'generic/platform=iOS' -configuration Debug \
  CODE_SIGNING_ALLOWED=NO build
```

### Observe a physical iPhone

Sign the app for the phone and run it without the debugger attached. Record
the phone model, iOS version, broker version and runtime reconnect policy.
For a direct TCP connection to a broker on the local network, add
[`NSLocalNetworkUsageDescription`](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)
to the app’s Info.plist. Explain why the app connects to the broker. Request
access by connecting in the foreground and record the permission decision.
Use the broker’s LAN address on the phone.

- Use distinct identities and a fresh namespace shared with a second host.
  Configure `identity:` on the phone so the observer can see its departure.
  Check Advertise, Discover with Resolve, Call with Return, and Channel in
  the foreground. Record the IDs and values received on each side.
- Leave a request open with a delayed reply. Switch apps for 10 seconds,
  then repeat for 90 seconds. Repeat both trials by locking the screen.
  Keep the observer connected. Record the actual durations, broker disconnects,
  departures and new advertisements. On the phone capture `state()`,
  `diagnosticsSnapshot().pendingRequests`, `possiblyLostFrames` and the
  request outcome before leaving and on return.
- After each return, verify delivery with a fresh Call and Channel. Record
  whether recovery required intervention and how long it took. With
  `start()`, call `reconnect()` if the runtime stays in `.reconnecting`.
  [`withRunning` retries by default](API.md#automatic-reconnects). Create a
  new runtime after a stop.
- In a separate trial, call `stop()` on background entry. Record whether it
  completed and whether the broker saw a graceful disconnect. A Deadvertise
  alone could also be a last will. [iOS can suspend the app](https://developer.apple.com/documentation/uikit/extending-your-app-s-background-execution-time)
  before the runtime finishes, so a graceful withdrawal is never guaranteed.

## Adding tests

Place tests at the narrowest tier that proves the behavior. Name test methods
as observable contracts, keep fixtures small, and include a replay path for
generated or live failures. Update `test-tiers.json` when adding a new suite
or changing cadence, timeout, ownership, or artifact policy. The filter
contract check fails when no pull-request node selects a root-package test.
The check does not cover `AxolotyLiveWireTests`, because most tests there need a
live broker. If you add a test there that runs by default, make sure that a node
filter selects it. Protocol-facing changes should add an offline
regression fixture and, where an Axoloty endpoint exists, a live CoatyJS
interoperability scenario whenever the behavior can cross the wire.
CoatyJS-only scenarios remain useful reference-wire evidence.

## G5 optional products

The `ci` category tests the host-only SensorThings source, fixed-Sensor, and
Thing-driven registry workflows without a broker or hardware:

```sh
make test-tier TIER=ci
```

This category is also a checkpoint release gate. The `test-module` node runs
the workflow tests. The `repository-authority` node checks target imports
against [`docs/module-policy.yml`](./module-policy.yml).
