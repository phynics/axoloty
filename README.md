

<p align="center">
  <img src="docs/assets/axoloty-wordmark.svg" alt="Axoloty — IoT application framework" width="480">
</p>

[![Swift
version](https://img.shields.io/badge/swift-6.4-%23F05138?logo=swift)](https://developer.apple.com/swift/)
[![License:
MIT](https://img.shields.io/badge/License-MIT-blue.svg)](https://opensource.org/licenses/MIT)

> **Core 1.2.** [`VERSION`](./VERSION) identifies the current release
> (`1.2.0`). The six Core products `Axoloty`, `AxolotyWire`, `AxolotyProtocol`,
> `AxolotyObjectModel`, `AxolotyStaticRuntime`, and `AxolotyMQTT` follow the
> [versioning and deprecation policy](./docs/versioning.md). Everything else,
> including Zenoh, is experimental. Linux is the validated host. The
> embedded device profiles are qualified per Core release in
> `phynics/axoloty-embedded`. Their current certificates are in
> [`v1.0.1-embedded.1`](https://github.com/phynics/axoloty-embedded/releases/tag/v1.0.1-embedded.1)
> on Core v1.0.1. See the Core [1.2.0](./docs/releases/1.2.0.md) release notes.

## About Axoloty

__Axoloty__ is a Swift framework for building distributed, collaborative IoT
applications out of loosely coupled, decentralized components called *agents*.
Agents communicate with each other in (soft) real time over a publish-subscribe
messaging backbone, and can run on IoT devices, mobile devices, in
microservices, or in cloud and backend services. MQTT is the transport Axoloty
ships and validates against live CoatyJS; it reaches the runtime through a
replaceable adapter (`AxolotyMQTT`) rather than defining what Axoloty
networking is.
An experimental [Zenoh](https://zenoh.io) adapter (`AxolotyZenoh`) carries the
`axoloty/1` CBOR routes and payloads over `zenohd` or peer-to-peer; see
[docs/transports/zenoh.md](./docs/transports/zenoh.md). It is consumed from a
checkout of this repository and is outside the Core 1.0 stability contract.
Zenoh carries only the `axoloty/1` CBOR profile, so 0.9 Zenoh peers do not
interoperate with 0.10 or 1.0 peers
([ADR 0009](./docs/adr/0009-zenoh-carries-only-axoloty-1.md)).

Axoloty provides an application and communication layer foundation for
collaborative IoT prosumer scenarios where smart agents act in an autonomous,
collaborative, and ad-hoc fashion. Its key properties include:

* a lightweight, modular, object-oriented software architecture favoring a
  resource-oriented and declarative programming style,
* an immutable runtime definition and single-use `AxolotyRuntime` lifecycle,
* standardized event-based communication patterns — Advertise / Deadvertise,
  Discover / Resolve, Query / Retrieve, Update / Complete, Channel, and
  Call / Return — on top of [MQTT](https://mqtt.org),
* a sealed `coaty/3` JSON profile on MQTT and an `axoloty/1` CBOR profile for
  the Zenoh transport, both carrying the same Coaty Core Profile 3 event
  families and object semantics,
* a fixed synchronous `AxolotyStaticRuntime` profile for Embedded Swift,
* a platform-agnostic, extensible object model to discover, distribute, share,
  query, and persist hierarchically typed data,
* structured error handling through [ErrorKit](https://github.com/FlineDev/ErrorKit),
  with `AxolotyError` as the package's `Throwable` base error type,
* bounded runtime diagnostics that applications can forward to their own
  logger,
* a Foundation-free `AxolotyWire` module with a separately resolvable
  standalone package boundary for embedded targets,
* a Foundation-free `AxolotyProtocol` foundation package with the shared
  fixed-inline processor, bounded request state, and borrowed/owned actions,
* and a hardware-free Core Embedded Swift compatibility gate that compiles
  every portable module and a real macro consumer.

Concrete embedded firmware lives in
[`phynics/axoloty-embedded`](https://github.com/phynics/axoloty-embedded),
which consumes an exact Axoloty revision through the
[embedded consumer contract](./docs/embedded-consumer-contract.md). This
repository owns the portable packages and the hardware-free Core gate.

Axoloty is a modernized fork of
[coatyio/coaty-swift](https://github.com/coatyio/coaty-swift) and follows its
own direction documented in [ROADMAP.md](./docs/ROADMAP.md). The accepted
architecture boundaries and transition state are documented in
[ARCHITECTURE.md](./ARCHITECTURE.md). For support levels per
capability, see [SUPPORT_MATRIX.md](./docs/SUPPORT_MATRIX.md).

## Getting started

Axoloty is distributed via Swift Package Manager only.

| Platform | Deployment requirement | Support and evidence |
| -------- | ---------------------- | -------------------- |
| iOS | 26.0+ | Experimental, unvalidated. No dedicated device/simulator tests or CI. |
| macOS | 26.0+ | Best effort. Automated smoke suite runs in separate informational CI; full verification remains manual. |
| Linux | Pinned container | Validated in Linux CI. |
| ESP32-C6 | Embedded Swift | Advertise/Deadvertise and Discover/Resolve. See the support matrix for qualification scope. |

[`Package.swift`](./Package.swift) declares the Apple deployment minimums.
The [support matrix](./docs/SUPPORT_MATRIX.md#platforms) records platform
evidence, including the manual macOS arm64 Zenoh runs.

### Swift Package Manager

Add Axoloty to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/phynics/axoloty", from: "1.2.0"),
],
targets: [
    .executableTarget(
        name: "MyApp",
        dependencies: [
            .product(name: "Axoloty", package: "axoloty"),
        ]
    ),
]
```

For a wire target in a consumer that already resolves the root package:

```swift
dependencies: [
    .package(url: "https://github.com/phynics/axoloty", from: "1.2.0"),
],
targets: [
    .executableTarget(
        name: "WireApp",
        dependencies: [
            .product(name: "AxolotyWire", package: "axoloty"),
        ]
    ),
]
```

Selecting `AxolotyWire` narrows compilation and linking to the wire target, but
the root package still resolves its complete host dependency graph. For
independent wire-only package resolution, use the standalone package at
`Packages/AxolotyWire` as documented in
[`docs/external-consumer-validation.md`](docs/external-consumer-validation.md).

### Minimal host example

Start a local MQTT broker on port 1883 and run
`swift run --package-path Examples HostRuntimeExample` in the development
container. The [example](./Examples/Sources/HostRuntimeExample/main.swift)
starts two independent runtimes with unique source IDs. One publishes a
typed count using an explicit Coaty JSON envelope. The other checks the
sender, encoded bytes and decoded count before both runtimes close.

The sender checks its local admission receipt. The receiver supplies evidence
of delivery for this run.

With the same broker, run
`swift run --package-path Examples HostRuntimeExample --operations`.
The [thermometer example](./Examples/Sources/HostRuntimeExample/SensorExample.swift)
advertises two objects and collects one Resolve per provider under a single
five-second deadline. Both providers can handle the read-only Call. The reader
selects the inside sensor's Return by source ID, cancels response tracking
after each collection, then cancels a separate unanswered Call. Cancellation
does not withdraw a publication or stop a peer.

The example defines its own Swift values and encodes the `coaty/3` JSON
envelopes. It uses three host runtimes. Run `swift test --package-path Examples`
in the development container to exercise this workflow with an in-process
MQTT broker on an ephemeral port.

To wire a single runtime into your application, supply a deployment-specific
source identity unique within the namespace. The compiled quick-start fixture
uses this setup.

```swift
import Axoloty
import AxolotyMQTT

func runAgent(identity: RuntimeIdentity) async throws {
    var builder = try RuntimeBuilder(identity: identity, namespace: "my-app")
    _ = try builder.events(
        matching: .family(.advertise),
        buffering: .fail(capacity: 64)
    )
    let definition = try builder.finish()
    let runtime = AxolotyRuntime(
        definition: definition,
        transport: try MQTTBinding(configuration: .init(host: "localhost", port: 1883))
    )
    try await runtime.run()
}
```

### Minimal AxolotyWire example

The corresponding checked-in source is [`Examples/Sources/WireExample/main.swift`](./Examples/Sources/WireExample/main.swift); run it with
`swift run --package-path Examples WireExample`.

```swift
import AxolotyWire

let payload = #"{"object":{"objectId":"00000000-0000-4000-8000-000000000001"}}"#
let bytes = Array(payload.utf8)
let result = bytes.withUnsafeBufferPointer { buffer -> String in
    guard let base = buffer.baseAddress else { return "nil" }
    let reader = WireReader(bytes: base, length: buffer.count)
    let object = reader.readRaw("object")
    return object != nil ? "found" : "nil"
}
print("Result: \(result)")
```

### Embedded limitations

The ESP32-C6 embedded target supports only Advertise/Deadvertise and
Discover/Resolve. It uses a static composition model (no dynamic
registration) with bounded capacities:

- Axoloty max route length: 256 bytes. MQTT and Coaty do not impose this
  limit, so longer topics are an intentional compatibility divergence.
- Advertised external IO routes also reject control characters, quotation
  marks, and backslashes to keep their encoded metadata statically bounded.
- Default Core frame limit: 2,048 bytes, including the protocol envelope.
  Coaty wire syntax defines no such bound.
- Static runtimes may select a smaller compile-time frame capacity, for
  example `StaticRuntime<16, 128>`. The legacy capacity remains the default.
  [ADR 0017](docs/adr/0017-configurable-payload-limits.md) defines a
  64 MiB hosted target. The [portable codec and processor](docs/API.md#configuring-a-portable-frame-bound)
  accept an explicit bound. [Hosted runtimes](docs/API.md#hosted-frame-admission)
  can opt into frames up to 8 MiB with a compatible adapter. `MQTTBinding`
  retains the 2,048-byte default and opts into up to 8 MiB via
  `MQTTBindingConfiguration(maximumPayloadBytes:base:)`; the experimental
  Zenoh binding also defaults to 2,048 bytes and opts into up to 8 MiB via
  `ZenohBinding(connectEndpoint:maximumPayloadBytes:)`. Common 2 KiB and hosted
  8 MiB runtimes coexist by using distinct immutable namespaces (Topology A);
  exact external IO routes are not namespace-scoped and need distinct names
  for isolation. See
  [namespace isolation qualification](docs/performance-budgets.md#common-and-hosted-namespace-isolation-qualification-1124).
- Protocol state capacity is a compile-time preset of `ProtocolBufferConfig`.
  The ESP32-C6 firmware profile uses `esp32C6Static = 16` simultaneous
  objects and outstanding correlations.
- QoS: 0 only
- TLS: not supported
- No IO routing, Channel, Query/Retrieve, Update/Complete, or Call/Return

See [SUPPORT_MATRIX.md](./docs/SUPPORT_MATRIX.md) for the full capability
matrix. Firmware, board integration, and device qualification are owned by
[`phynics/axoloty-embedded`](https://github.com/phynics/axoloty-embedded);
this repository keeps the hardware-free Core Embedded Swift gate.

API documentation is built from in-source DocC comments and published to
GitHub Pages: <https://phynics.github.io/axoloty/documentation/Axoloty/>.

## Building & Testing

The Swift `axoloty-tool` executable is the orchestration control plane. On
Linux, the pinned container provides a stable launcher that builds the
mounted-worktree product in the worktree-specific cache via the lightweight
Makefile and `.devcontainer/run.sh`.
On macOS, run the host and offline-wire checks with native Swift. macOS support
is best effort; iOS is experimental and unvalidated. A separate informational CI
workflow (`.github/workflows/macos.yml`) runs a focused build and offline smoke suite
without expanding support claims beyond best effort. Comprehensive verification remains
manual: record verification with the [manual macOS procedure](./docs/testing.md#manual-macos-oracle).

```sh
make worktree-bootstrap  # resolve dependencies into the shared SwiftPM cache
make verify              # Linux: canonical ordinary verification

# local services
make serve-mqtt
make serve-mcp SERVE_MCP_ARGS='--transport http'
make serve-dev

# macOS
swift run --package-path Tools axoloty-tool check
```

See the [axoloty-debug services reference](https://github.com/phynics/axoloty-debug/blob/main/docs/services.md)
for MQTT/MCP installation and transport details.

### MQTT object inspector

`axoloty-inspect` connects to a live MQTT broker and inspects Coaty objects
without writing a custom agent — passive catalogue (`catalog`) or active
discovery (`discover`). It is a product of the sibling
[`phynics/axoloty-debug`](https://github.com/phynics/axoloty-debug) package:

```sh
swift run --package-path ../axoloty-debug axoloty-inspect catalog --duration 10s
swift run --package-path ../axoloty-debug axoloty-inspect discover --core-type Identity
```

See the [axoloty-debug inspector reference](https://github.com/phynics/axoloty-debug/blob/main/docs/inspector.md)
for the full reference.

See the [1.2.0 release notes](./docs/releases/1.2.0.md). The `axoloty/1` CBOR profile is recorded in [protocol/axoloty-1.md](./docs/protocol/axoloty-1.md). For
migrating from 0.x to the frozen 1.0 API, see
[the pre-1.0 migration note](./docs/migration/pre-1.0-to-1.0.md). For migrating from legacy
CoatySwift, see [the 0.2 migration guide](./docs/migration/from-coatyswift-to-0.2.md).
For the 0.7 runtime-registration migration, see
[the 0.6-to-0.7 guide](./docs/migration/from-0.6-to-0.7.md). For the 0.8
transport and static-runtime changes, see
[the 0.7-to-0.8 guide](./docs/migration/from-0.7-to-0.8.md).

## Contributing

For agent- and maintainer-facing conventions used in this fork (build/test
commands, workflow, coding conventions, git identity rules), see
[AGENTS.md](./AGENTS.md). For the roadmap, see
[ROADMAP.md](./docs/ROADMAP.md).

### Swift engineering conventions

- **Strict concurrency:** Axoloty builds in Swift 6 language mode. Preserve
  actor and global-actor isolation, make values and closures `Sendable` when
  they cross concurrency boundaries, and use `@unchecked Sendable` only for a
  demonstrably synchronized implementation.
- **Scoped borrowing:** Wire-codec views such as `BorrowedMessage`, `ByteSlice`,
  and `TopicView` borrow externally owned bytes for synchronous, zero-copy
  work. Keep borrowed values inside their callback or buffer lifetime; validate
  untrusted input first, and copy data before returning, awaiting, creating a
  task, or crossing an isolation boundary. Do not retain or send borrowed views.
- **Testing:** Use Swift Testing (`@Test`, `#expect`, `#require`, and
  `Issue.record`), with explicit timeouts or synchronization for asynchronous
  work; do not add XCTest.
- **Diagnostics:** Use `RuntimeDiagnostics` for bounded runtime counters and
  streams. Applications choose their own [swift-log](https://github.com/apple/swift-log)
  bootstrap and filtering policy; see [AGENTS.md](./AGENTS.md) for error
  chains and correlation IDs.

## License

Axoloty is a fork of [coatyio/coaty-swift](https://github.com/coatyio/coaty-swift),
which originated at Siemens AG and is licensed under the
[MIT License](https://opensource.org/licenses/MIT). All code and documentation
in this repository is distributed under that same MIT License.
