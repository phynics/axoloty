# Axoloty 1.11.1 support matrix

This matrix records the support level for the current implementation, backed
by behavioral test evidence. [`VERSION`](../VERSION) is `1.11.1`. Typed IO
endpoint ergonomics and the optional SensorThings products are part of the
product surface. Support levels use a consistent vocabulary:

- **Validated** — implementation with behavioral tests, failure/boundary
  tests where applicable, and cross-implementation fixture or live-wire
  evidence where claimed.
- **Supported** — implementation with at least one behavioral test, but
  lacking cross-implementation evidence or failure/boundary coverage.
- **Best effort** means a declared platform without dedicated CI. Manual
  evidence covers only the configurations and scenarios recorded.
- **Partial** — useful subset or platform-limited; evidence is incomplete.
- **Experimental** — implemented but not tested at production quality.
- **Compatibility-unverified** — implementation exists but
  cross-implementation interoperability has not been tested.
- **Host-only** — available in the host runtime, not on embedded targets.
- **Embedded-only** — available on embedded targets, not in the host runtime.
- **Unsupported** — not implemented.
- **Planned** — tracked but not implemented.

A support level describes the implementation, not the wire format. The
`axoloty/1` wire format is frozen; a breaking change needs a new profile
identifier. The Zenoh transport and the device path around it are experimental.

## Wire profiles

The route prefix selects exactly one profile. MQTT carries the sealed
`coaty/3` JSON profile; Zenoh carries only the `axoloty/1` CBOR profile.

| Transport | Encoding | Support level | Evidence |
|---|---|---|---|
| MQTT | `coaty/3` JSON | Validated | Sealed profile. Offline fixtures, live CoatyJS directions, and the `wire` tier. The `axoloty/1` work does not change `coaty/3` field presence or bytes. |
| Zenoh (host: client, peer and router mode) | `axoloty/1` CBOR | Experimental | `wire-cbor` golden corpus and host/static trace parity, plus the `zenoh-offline` and `zenoh-live` tiers. Zenoh carries only `axoloty/1` CBOR ([ADR 0009](./adr/0009-zenoh-carries-only-axoloty-1.md)); 0.9.x Zenoh peers do not interoperate with 0.10.0 or 1.0 Zenoh peers. |
| ESP32-C6 (Embedded Swift) | `coaty/3` JSON | Validated at 0.8 scope | Advertise/Deadvertise and Discover/Resolve only. Device qualification lives in `phynics/axoloty-embedded`. |
| ESP32-C6 (Embedded Swift) | `axoloty/1` CBOR | Experimental | Advertise, Discover, Resolve, and Channel: sensor-node evidence in [embedded #127](https://github.com/phynics/axoloty-embedded/issues/127). Deadvertise: earlier CBOR agent exchange. Update and Complete have host evidence only. See the [family evidence](./embedded-consumer-contract.md#family-evidence). |

CBOR-only consumers support seven operation families with explicit JSON-only
API absences and typed failures; see
[protocol/axoloty-1.md](./protocol/axoloty-1.md#cbor-only-consumers).

## Communication events

| Capability | Support level | Evidence |
|---|---|---|
| Advertise / Deadvertise | Validated | Offline fixtures and live CoatyJS directions; embedded physical evidence (10/10). Failure/boundary: invalid-object-type rejection and malformed-input rejection. |
| Soft-state presence (`axoloty/1`) | Validated on host and in a two-board fixture | Processor, host, static, CBOR-golden and parity tests include live expiry with pinned `zenohd`. Both ESP32-C6 roles passed [Embedded #156](https://github.com/phynics/axoloty-embedded/issues/156#issuecomment-8116624725) on Core 1.8.0 with one leased peer and an unleased control. Seven-agent capacity and leased sensor operation remain unproven. `coaty/3` is unchanged. |
| Discover / Resolve | Validated | Offline fixtures and live CoatyJS directions; embedded physical evidence. Failure/boundary: correlation matching, bounded outstanding Discover, and wrong-correlation rejection. An active Discover delivers every matching Resolve, including repeats. |
| Query / Retrieve | Validated | Offline fixtures and live CoatyJS directions with filter coverage. Failure/boundary: negative filters, unknown-operator rejection, and unknown-sorting-order rejection. |
| Update / Complete | Validated | Offline fixtures and live CoatyJS directions. Failure/boundary: omitted-optional-field decoding. |
| Call / Return | Validated | Offline fixtures and live CoatyJS directions. Failure/boundary: invalid-operation rejection, omitted-field decoding, error-path preservation, duplicate-reply, and late-reply lifecycle scenarios. |
| Channel | Validated | Offline fixtures and live CoatyJS directions. Failure/boundary: sensor-filtered channel delivery. |

## IO routing

| Capability | Support level | Evidence |
|---|---|---|
| Associate / IoValue | Supported (optional) | Shared protocol and binding support are implemented; typed endpoint and routing behavior is covered by `AxolotyIoRouting` and runtime tests. Cross-implementation evidence remains incomplete. |
| IoState | Host-only | Internal diagnostic state; not exchanged cross-implementation. |
| Rule-based IO routing | Supported (optional) | `AxolotyIoRouting` provides bounded host-side Basic IO routing with atomic registration and scoped endpoint matching. `coaty/3` JSON only: a runtime with this module refuses to start on `axoloty/1`. |

## SensorThings

| Capability | Support level | Evidence |
|---|---|---|
| SensorThings models | Supported (optional) | `AxolotySensorThingsModel` provides bounded Foundation-free schemas and JSON codecs backed by retained portable fixtures. |
| SensorThings workflows | Supported (optional) | One atomic module provides source, fixed-Sensor observation, and separate bounded Thing-driven Sensor-registry workflows over standard runtime operations; no controller hierarchy is exposed. `coaty/3` JSON only: a runtime with this module refuses to start on `axoloty/1`. |

## Object model and lifecycle

| Capability | Support level | Evidence |
|---|---|---|
| Object lifecycle | Validated | `AxolotyRuntime` owns the single-use lifecycle, bounded ingress, reconnect, cancellation, and diagnostics. G4 lifecycle tests cover startup, failure, reconnect, and shutdown ordering. |
| Object lifecycle controllers | Unsupported | The inherited controller hierarchy is not part of the current runtime; use explicit runtime modules and handlers. |
| Dynamic object-type registration | Validated | `registryUseIsIdempotentAndSaturationIsAtomic` covers idempotent repeats and atomic saturation. `manualSchemaValidationRejectsUnsafeDescriptors` covers invalid schema rejection. |
| Unknown/custom object decoding | Validated | Wire parser bounds tests cover unknown fields, malformed input, and truncated payloads. Borrowed and owned raw JSON boundary tests cover nested values, exact-number lexemes, and bounded-capacity failures. |
| Dynamic controller registration | Unsupported | Process-global controller registration was retired with the manager APIs and has no current replacement contract. |
| Runtime event and responder registration | Supported | Runtime definitions register bounded event streams and responders before startup. A host runtime can also attach a scoped `observe` while it runs. Registration belongs to one runtime, not to a process-global controller manager. |
| Scoped requests, observations, and typed contracts | Supported (host only) | `withRunning`, `first`, `collect`, `observe`, and the `Runtime*Contract` types. Since 1.4.0 also `deadvertisement(objectID:)`, `observeDepartures`, `respondToDiscovery(of:)`, `respondToQuery(of:)`, and `RuntimeValueCodec.json()`, which works on `coaty/3` only. The runtime scope, contract, contract-responder, JSON-codec, and typed-observation tests cover them; an in-process broker test covers a last will as a departure. |
| Object replacement, automatic reconnect after `start`, and JSON envelopes | Supported (host only) | Since 1.11.0: `replace(objectID:object:leaseMS:waitingAtMost:)`, `start(reconnect:)`, `states()` and `RuntimeEnvelopeCodec`. `AxolotyRuntimeReplaceTests`, `AxolotyRuntimeReconnectPolicyTests` and `RuntimeEnvelopeCodecTests` cover them, and `WireGoldenCorpusTests.envelopeCodec` compares the codec with the `axoloty/1` golden corpus. |
| Frames above 2,048 bytes | Supported (opt-in) | Host runtimes accept up to 8 MiB with `RuntimeHostedLimits` and a matching MQTT binding limit; support with the host Zenoh binding is experimental. `StaticFramedRuntime` has host tests and Embedded Swift compile evidence, but no device evidence. See the [frame capacity table](./API.md#frame-capacity-by-version). |

## Transport and connectivity

| Capability | Support level | Evidence |
|---|---|---|
| MQTT reconnect | Validated | Four live network-failure scenarios (reconnect-resubscribe, broker-restart, clean-session, and offline-queueing) via a controllable TCP proxy. Embedded broker-restart: 11/11 checks. |
| MQTT last will | Supported | Host binding installs one Deadvertise for the configured identity and its registered IO endpoints as a non-retained QoS 0 will; focused adapter/runtime tests cover its route and payload. [Live Linux hosts on Mosquitto 2.0.11](API.md#when-an-mqtt-host-disappears) observed the will after SIGKILL and silent loss. An old will can arrive after a replacement advertises. Embedded: forced-reset last-will 8/8 checks. Cross-implementation Axoloty↔CoatyJS last-will direction: Compatibility-unverified. |
| TLS | Supported | Platform-conditional implementation (NIOSSL on Linux, NIOTransportServices on Apple). Manual macOS oracle verification only — no automated TLS tests. |
| mDNS discovery | Unsupported | The G4 runtime does not publish or discover brokers through mDNS. |
| MQTT QoS configuration | Supported | The G4 MQTT binding uses QoS 0, which matches CoatyJS 2.4.0. Higher QoS is not supported by the current binding. |
| Payloads above 2,048 bytes, host MQTT | Supported | Opt-in, up to 8 MiB, with matching runtime and binding limits. In-process broker tests and the [hosted MQTT qualification](./performance-budgets.md#hosted-mqtt-qualification-1091). The broker must accept the packet size. |
| Zenoh transport, host client mode | Experimental | Root `AxolotyZenoh` product with the opt-in `Zenoh` trait over pinned `zenoh-c` 1.10.2. Evidence: the offline façade-contract and conformance tier (`zenoh-offline`) and the live pinned-`zenohd` tier (`zenoh-live`, including lease expiry after an abrupt owner close), both on Linux x86_64 in the pinned container and natively on macOS arm64, plus MQTT↔Zenoh protocol-trace parity tests. The cases with a router that stalls or restarts during a send ran on Linux x86_64 only. The product sits outside the Core 1.0 stability contract. Its wire encoding is `axoloty/1` CBOR, the only Zenoh encoding ([ADR 0009](./adr/0009-zenoh-carries-only-axoloty-1.md)), so 0.9 Zenoh peers do not interoperate with 0.10.0 or 1.0 Zenoh peers. The runtime reports how many messages can be lost with a router, and drops damaged messages if the sender is 1.5.0 or later; see [router faults](./transports/zenoh.md#a-router-that-stalls-or-restarts). |
| Zenoh transport, host peer mode | Experimental | Routerless scenario in the `zenoh-live` tier. Same limits as client mode. The tests run on one machine, not on real networks. The runtime reports its number of links. When a link is lost it stays `.running` and counts the messages that can be lost. |
| Zenoh transport, host router mode (entry point) | Experimental | Live tests on one machine in the `zenoh-live` tier: clients that move to a second entry point, two joined groups of peers, and five restarts. [One run](./transports/zenoh.md#what-happens-when-a-link-or-a-host-fails) joined two Linux machines in different networks: it recovered from every fault, but a silent link between them also delayed or lost messages of healthy hosts. Not tested with more than two entry points, or on macOS in this layout. No encryption and no check of who connects, so use it only on trusted networks. See [Join networks without a central router](./transports/zenoh.md#join-networks-without-a-central-router). |
| Zenoh Embedded-Swift core (`AxolotyZenohCore`) | Experimental | Compiled and partially linked for RISC-V by the hardware-free `zenoh-core-embedded` pull-request node, which needs no zenoh-c archive, router, or device. No firmware session or device evidence exists in this repository. |
| Zenoh transport, ESP32-C6 | Experimental | Embedded [superseded the Core 1.0.1 certificate](https://github.com/phynics/axoloty-embedded/tree/main/releases/revocations). See the [current firmware pin](https://github.com/phynics/axoloty-embedded/blob/main/axoloty-core.lock.json) and [presence qualification](https://github.com/phynics/axoloty-embedded/issues/156). The [v2 trial](./proposals/v2-sensor-trial.md) uses an unleased sensor. |
| `StaticFramedRuntime` (separate frame and IO value limits) | Experimental | Available only through `@_spi(AxolotyExperimental)`. Host trace parity, layout measurements and the Embedded Swift gate. No device evidence. |

## Platforms

| Platform | Support level | Evidence |
|---|---|---|
| Linux | Validated | Canonical platform. The [CI workflow](../.github/workflows/ci.yml) runs the required checks in the pinned Linux container, including host tests and the hardware-free Embedded Swift gate. |
| macOS | Best effort | `Package.swift` declares macOS 26.0. MQTT uses SwiftNIO sockets for plain TCP so a refused connection fails promptly. TLS uses Network.framework. Follow the [manual macOS procedure](./testing.md#manual-macos-oracle) to verify a build. 1.11.1 passed it on macOS 27.0.1 with Xcode 27.3 on arm64, except a TLS connection with a custom trusted CA, which was not tested ([#1418](https://github.com/phynics/axoloty/issues/1418)). Recorded [macOS arm64 Zenoh tier results](./dependencies/zenoh.md#host-macos-266-arm64-xcode-27-swift-64-native) cover that transport and configuration. |
| iOS | Experimental, unvalidated | `Package.swift` declares iOS 26.0. MQTT uses Network.framework with or without TLS. The [manual build and device procedure](testing.md#manual-iphone-mqtt-check) awaits results. No dedicated iOS CI. macOS results do not establish iOS validation. |
| ESP32-C6 Embedded Swift | Validated at 0.8 (embedded scope) | 313 on-device vector tests. Six physical harness scenarios: two-device exchange, host interop, CoatyJS bidirectional, last-will, broker-restart. Zero hot-path allocations. Scope: Advertise/Deadvertise, Discover/Resolve only. These counts are historical. Embedded [superseded both Core 1.0.1 certificates](https://github.com/phynics/axoloty-embedded/tree/main/releases/revocations). Verify the exact profile, pin and [release image](https://github.com/phynics/axoloty-embedded/issues/167) before claiming device support. |

Host architecture is part of the Zenoh host contract. The pinned `zenoh-c`
artifacts cover Linux x86_64 (container) and macOS arm64 (native) only. Linux
aarch64 and macOS x86_64 are unsupported Zenoh hosts, per
[ADR 0010](./adr/0010-zenoh-supported-host-matrix.md) and the
[unsupported-hosts section of the Zenoh dependency record](./dependencies/zenoh.md#unsupported-hosts-and-device-evidence).
The Linux and macOS rows above describe the portable core, not the Zenoh host
artifacts.

## Wire compatibility evidence summary

Cross-implementation evidence is recorded in
[docs/wire-compatibility.md](../docs/wire-compatibility.md).
The pinned CoatyJS 2.4.0 reference agent is the source of truth for wire
shape. Live wire captures are generated with `make test-tier TIER=wire`.
Physical device evidence is produced in
[`phynics/axoloty-embedded`](https://github.com/phynics/axoloty-embedded).

| Direction | Status |
|---|---|
| CoatyJS → Axoloty (all event families) | Validated (offline fixtures + live captures) |
| Axoloty → CoatyJS (all event families) | Validated (offline fixtures + live captures) |
| Legacy CoatySwift → Axoloty | Compatibility-unverified (historical fixtures only) |
| Axoloty → Legacy CoatySwift | Compatibility-unverified (not tested) |
| Axoloty ↔ ESP32-C6 (Advertise/Deadvertise, Discover/Resolve) | Validated (physical evidence) |
| CoatyJS ↔ ESP32-C6 (Advertise/Deadvertise, Discover/Resolve) | Validated (physical evidence) |
