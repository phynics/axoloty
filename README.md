

<p align="center">
  <img src="docs/assets/axoloty-wordmark.svg" alt="Axoloty — IoT application framework" width="480">
</p>

[![Swift
version](https://img.shields.io/badge/swift-6.4-%23F05138?logo=swift)](https://developer.apple.com/swift/)
[![License:
MIT](https://img.shields.io/badge/License-MIT-blue.svg)](https://opensource.org/licenses/MIT)

> **Core 1.9.** [`VERSION`](./VERSION) identifies the current release
> (`1.9.0`). The six Core products `Axoloty`, `AxolotyWire`, `AxolotyProtocol`,
> `AxolotyObjectModel`, `AxolotyStaticRuntime`, and `AxolotyMQTT` follow the
> [versioning and deprecation policy](./docs/versioning.md). Everything else,
> including Zenoh, is experimental. Linux is the validated host. The
> [firmware repository](https://github.com/phynics/axoloty-embedded#readme)
> qualifies each device image against its Core pin. It
> [superseded both Core 1.0.1 certificates](https://github.com/phynics/axoloty-embedded/tree/main/releases/revocations).
> See the [1.9.0 release notes](./docs/releases/1.9.0.md) and the
> [v2 recovery goals](./docs/ROADMAP.md#what-v2-must-prove).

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
`axoloty/1` CBOR routes and payloads over `zenohd` or without a central router; see
[docs/transports/zenoh.md](./docs/transports/zenoh.md). Add the `AxolotyZenoh`
product with the `Zenoh` package trait and install the pinned `zenoh-c` SDK. The
adapter is outside the Core 1.0 stability contract.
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
| ESP32-C6 | Embedded Swift | Validated for Advertise/Deadvertise and Discover/Resolve on `coaty/3`. See the support matrix for `axoloty/1`. |

[`Package.swift`](./Package.swift) declares the Apple deployment minimums.
The [support matrix](./docs/SUPPORT_MATRIX.md#platforms) records platform
evidence, including the manual macOS arm64 Zenoh runs.

### Quick start

This agent connects to an MQTT broker and prints every other agent that joins
the namespace. Create a package with this `Package.swift`:

```swift
// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "MyAgent",
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(url: "https://github.com/phynics/axoloty", from: "1.9.0"),
    ],
    targets: [
        .executableTarget(
            name: "MyAgent",
            dependencies: [
                .product(name: "Axoloty", package: "axoloty"),
                // The MQTT transport.
                .product(name: "AxolotyMQTT", package: "axoloty"),
                // UUID16 and the wire readers and writers.
                .product(name: "AxolotyWire", package: "axoloty"),
            ]
        ),
    ]
)
```

Put this in `Sources/MyAgent/main.swift`:

```swift
import Axoloty
import AxolotyMQTT
import AxolotyWire
import Foundation

let identity = try RuntimeIdentity(id: UUID16(bytes: UUID().uuid), name: "my-agent")
let runtime = AxolotyRuntime(
    definition: try RuntimeBuilder(identity: identity, namespace: "my-app").finish(),
    transport: try MQTTBinding(configuration: .init(host: "127.0.0.1", port: 1883))
)

try await runtime.withRunning { runtime in
    print("Connected. Waiting for other agents.")
    try await runtime.observe(.family(.advertise), from: .peers, overflow: .lossy(capacity: 64)) { events in
        for await event in events {
            print("New agent:", String(decoding: event.value, as: UTF8.self))
        }
    }
}
```

Start a broker on port 1883, for example with `mosquitto -p 1883`. Then run
`swift run` in two terminals. The first agent prints the Advertise event of the
second one:

```text
Connected. Waiting for other agents.
New agent: {"object":{"coreType":"Identity","name":"my-agent","objectId":"0affa11f-...","objectType":"coaty.Identity"}}
```

- Every agent needs its own ID. An agent that must keep its identity after a
  restart stores the ID.
- `withRunning` reconnects after a lost connection. If the broker is down at the
  start, it throws.
- At most 256 received messages can wait. If more arrive, the runtime stops for
  good. See [queue limits](./docs/API.md#queue-limits).

The [API guide](./docs/API.md) shows how to publish, send requests and answer
them with typed values.

### Examples

The host examples need a broker at `127.0.0.1:1883`. The development container has
one, but it does not share the network of the host. Build the image with
`make image`. Then start the broker and an example in the same container:

```sh
.devcontainer/run.sh sh -c 'mosquitto -d -p 1883 && swift run --package-path Examples HostRuntimeExample'
```

- [`HostRuntimeExample`](./Examples/Sources/HostRuntimeExample/main.swift)
  publishes a thermometer and a private count on a typed Channel. A second
  runtime reads both as Swift values.
- [`HostRuntimeExample --operations`](./Examples/Sources/HostRuntimeExample/SensorExample.swift)
  uses [typed contracts](./docs/API.md#typed-contracts) with two providers and a
  reader. It advertises, discovers, calls one provider and cancels a Call that
  nobody answers.
- [`QuickStart`](./Examples/Sources/QuickStart/main.swift) is the agent above.

`swift test --package-path Examples` runs the second example with an in-process
broker, so it needs no other service.

### Use only the wire package

Depend on the `AxolotyWire` product to compile and link only the wire target.
The root package still resolves its complete host dependency graph. To resolve
only the wire package, use the standalone package at `Packages/AxolotyWire`; see
[external consumer validation](docs/external-consumer-validation.md).

### Minimal AxolotyWire example

This is [`Examples/Sources/WireExample/main.swift`](./Examples/Sources/WireExample/main.swift). Run
it with `swift run --package-path Examples WireExample`. It needs no broker.

```swift
import AxolotyWire

let payload = #"{"object":{"objectId":"00000000-0000-4000-8000-000000000001"}}"#
let bytes = Array(payload.utf8)
let result = bytes.withUnsafeBufferPointer { buffer -> String in
    guard let baseAddress = buffer.baseAddress else { return "empty" }
    let reader = WireReader(bytes: baseAddress, length: buffer.count)
    return reader.readField("object") == nil ? "missing" : "found"
}
print("Result: \(result)")
```

### Embedded limitations

On `coaty/3`, the ESP32-C6 target supports only Advertise/Deadvertise and
Discover/Resolve. On the experimental `axoloty/1` profile it also has Channel
evidence; see the [support matrix](./docs/SUPPORT_MATRIX.md). The target uses a
static composition model (no dynamic registration) with bounded capacities:

- Axoloty max route length: 256 bytes. MQTT and Coaty do not impose this
  limit, so longer topics are an intentional compatibility divergence.
- Advertised external IO routes also reject control characters, quotation
  marks, and backslashes to keep their encoded metadata statically bounded.
- Default Core frame limit: 2,048 bytes, including the protocol envelope.
  Coaty wire syntax defines no such bound.
- `StaticRuntime` can select a smaller compile-time frame capacity, for example
  `StaticRuntime<16, 128>`. Host runtimes can opt in to larger frames. See the
  [frame capacity table](docs/API.md#frame-capacity-by-version) for versioned
  limits, including the experimental Zenoh binding. Common and hosted runtimes
  coexist by using distinct namespaces. Exact external IO routes are not
  namespace-scoped and need distinct names. See the
  [isolation qualification](docs/performance-budgets.md#common-and-hosted-namespace-isolation-qualification-1124).
- Protocol state capacity is a compile-time preset of `ProtocolBufferConfig`.
  The ESP32-C6 firmware profile uses `esp32C6Static = 16` simultaneous
  objects and outstanding correlations.
- QoS: 0 only
- TLS: not supported
- On `coaty/3`, no IO routing, Channel, Query/Retrieve, Update/Complete, or Call/Return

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

# local services; these need a checkout of phynics/axoloty-debug next to this one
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

Before you upgrade from 1.5, read
[what changes in 1.6.0](./docs/releases/1.6.0.md#before-you-upgrade). If you
come from an earlier version, first read what changes in
[1.3.0](./docs/releases/1.3.0.md#before-you-upgrade),
[1.4.0](./docs/releases/1.4.0.md#before-you-upgrade) and
[1.5.0](./docs/releases/1.5.0.md#before-you-upgrade). If your peers use `coaty/3`, also read the
[CoatyJS parity migration guide](./docs/migration/coaty-parity.md): delivery
counts and IO endpoint ownership changed in 1.3.0. The `axoloty/1` CBOR profile is recorded in [protocol/axoloty-1.md](./docs/protocol/axoloty-1.md). For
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
