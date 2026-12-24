# Axoloty roadmap

Axoloty is a bounded, Embedded-Swift-capable distributed object runtime with
Coaty wire semantics. `coaty/3` JSON preserves Coaty compatibility, and
`axoloty/1` CBOR is the native profile. GitHub Issues are the complete planning
record; this document summarizes the active strategy.

## Current checkpoint

[`VERSION`](../VERSION) identifies the current released version (`1.4.0`). The six Core products listed under [1.0 scope](#10-scope) are frozen and follow the [versioning and deprecation policy](./versioning.md). Everything else remains experimental and may change in any release.

Historical release outcomes are preserved in [`docs/releases/`](./releases/) and [`CHANGELOG.md`](../CHANGELOG.md). They do not define current strategy.

## Active post-1.0 direction

Keep one production protocol implementation for constrained and hosted
participants. Build on the six stable Core products. Axoloty continues to own
generic discovery, routing and observation, with application-owned authority
and explicit resource limits. The owner accepted this direction on
2026-12-19 in [#1125](https://github.com/phynics/axoloty/issues/1125).

- Resolve protocol and wire defects first. Keep `coaty/3` sealed and
  resolve parity questions against pinned CoatyJS evidence. The five decisions
  in [#1119](https://github.com/phynics/axoloty/issues/1119) ship in 1.3.0. Use
  `axoloty/1` for native evolution with host/static parity.
- Qualify bounded common and hosted compositions using
  [ADR 0017](./adr/0017-configurable-payload-limits.md),
  [ADR 0019](./adr/0019-small-payload-limit-api.md) and
  [ADR 0020](./adr/0020-hosted-frames-stay-at-8-mib.md).
  Opt-in hosted frames up to 8 MiB ship in 1.3.0, and 8 MiB stays the limit.
  Device evidence remains
  ([axoloty-embedded#154](https://github.com/phynics/axoloty-embedded/issues/154)).
  Keep frame admission and semantic value storage independent. Test
  transport deployment and device limits before claiming compatibility.
- Improve soft-state presence, recovery and operation outcome reporting.
  Keep existing authority boundaries. Reconnect does not authorize replay of
  accepted requests. Report unknown execution outcomes after transport loss. Preserve MQTT compatibility and
  qualify Zenoh on its own evidence. Both transports were tested with the load
  of a real application after 1.4.0
  ([#1260](https://github.com/phynics/axoloty/issues/1260)). The runtime now
  [reports messages that a lost connection may have lost](./API.md#messages-lost-with-the-connection).
  Zenoh remains experimental.
- The hosted application API ships in 1.3.0: scoped requests, typed contracts, and
  typed observation for host runtimes
  ([#1128](https://github.com/phynics/axoloty/issues/1128)). 1.4.0 adds a typed
  withdrawal, departure observation, typed Discover and Query responders, and a
  `Codable` JSON codec for `coaty/3`. The effect of this API in a real
  consumer is measured in
  [phynics/Gnostic#784](https://github.com/phynics/Gnostic/issues/784).
- Use [Gnostic](https://github.com/phynics/Gnostic), which makes Zenoh its main
  transport, as one source of hosted
  consumer evidence and axoloty-embedded for device evidence. Evaluate
  optional observable-object workflows through real consumers under
  [#1044](https://github.com/phynics/axoloty/issues/1044). Keep the optional
  workflow and Gnostic outside the Core dependency closure.

## Next releases

The owner accepted this plan on 2026-12-24. The versions show the order and are
not dates. The owner approves each release.

### 1.5.0: safe behavior under load

- Hosts track 256 objects and queue 256 received messages. An unread event stream
  no longer ends a hosted runtime
  ([#1273](https://github.com/phynics/axoloty/issues/1273),
  [#1274](https://github.com/phynics/axoloty/issues/1274),
  [#1275](https://github.com/phynics/axoloty/issues/1275)).
- The runtime reports messages that a lost connection may have lost
  ([#1276](https://github.com/phynics/axoloty/issues/1276)).
- A slow Zenoh router does not stop receiving
  ([#1290](https://github.com/phynics/axoloty/issues/1290)), and a burst over MQTT
  does not end the runtime
  ([#1277](https://github.com/phynics/axoloty/issues/1277)).
- Zenoh does not deliver damaged or misrouted messages
  ([#1291](https://github.com/phynics/axoloty/issues/1291)).

### 1.6.0: Zenoh without a central router

[Epic #1281](https://github.com/phynics/axoloty/issues/1281) removes the single
`zenohd` that every client needs today. Hosts on one network find each other. A
host with a fixed address can act as an entry point for the others.

- An ADR sets the topology and its limits.
- Peers on one network link within about 2 seconds
  ([#1280](https://github.com/phynics/axoloty/issues/1280)).
- The binding gets a router mode, listen endpoints and several connect endpoints
  ([#1282](https://github.com/phynics/axoloty/issues/1282)). At most two entry
  points are supported at first.
- The runtime reports its links, and announces its objects again when a link
  appears ([#1283](https://github.com/phynics/axoloty/issues/1283)).

This release has no encryption. Use entry points only on networks that you trust.

### 1.7.0: Zenoh outside one network

- The runtime reports a lost host sooner than the presence lease does
  ([#1284](https://github.com/phynics/axoloty/issues/1284)).
- Links use QUIC with encryption and certificates
  ([#1285](https://github.com/phynics/axoloty/issues/1285)).
- The layouts are qualified on two real networks
  ([#1286](https://github.com/phynics/axoloty/issues/1286)).

Gnostic needs the epic before its 1.0
([phynics/Gnostic#892](https://github.com/phynics/Gnostic/issues/892)). Open Zenoh
bugs that affect this plan are tracked in
[#1292](https://github.com/phynics/axoloty/issues/1292). Zenoh stays experimental
until the conditions in [#1278](https://github.com/phynics/axoloty/issues/1278)
hold.

## Completed: Core 1.0 and embedded v1

Axoloty 1.0.0 freezes the six Core products. It builds on 0.10.0, which shipped
the `axoloty/1` CBOR profile
([epic #977](https://github.com/phynics/axoloty/issues/977)) as the only Zenoh
encoding, and 0.9.0, which closed
[epic #845](https://github.com/phynics/axoloty/issues/845) and moved firmware
and device qualification into `phynics/axoloty-embedded`. The release records
are [`docs/releases/1.4.0.md`](./releases/1.4.0.md),
[`docs/releases/1.3.0.md`](./releases/1.3.0.md),
[`docs/releases/1.2.0.md`](./releases/1.2.0.md),
[`docs/releases/1.1.0.md`](./releases/1.1.0.md),
[`docs/releases/1.0.1.md`](./releases/1.0.1.md),
[`docs/releases/1.0.0.md`](./releases/1.0.0.md),
[`docs/releases/0.10.0.md`](./releases/0.10.0.md), and
[`docs/releases/0.9.0.md`](./releases/0.9.0.md). The approved product and
ownership contracts are in
[ADR 0012](./adr/0012-approved-product-and-ownership-contracts.md).

Device evidence follows the Core tag. `esp32c6-zenoh` and `esp32c6-mqtt` are
certified in `phynics/axoloty-embedded` at
[`1.0.1-embedded.1`](https://github.com/phynics/axoloty-embedded/releases/tag/v1.0.1-embedded.1)
on Core v1.0.1. That release closed
[phynics/axoloty-embedded#73](https://github.com/phynics/axoloty-embedded/issues/73).
Core 1.1.0 added soft-state presence. The
ESP32-C6 refresh loop, power-loss expiry, `DROP` loss, queue drops, and memory
budgets are tracked in
[phynics/axoloty-embedded#156](https://github.com/phynics/axoloty-embedded/issues/156).
The `sensor-node` reference profiles keep their evidence and budgets and are not
certified. The Embedded v1 epic,
[phynics/axoloty-embedded#61](https://github.com/phynics/axoloty-embedded/issues/61),
closed on 2026-11-02. Recovery under load
([phynics/axoloty-embedded#107](https://github.com/phynics/axoloty-embedded/issues/107))
remains open. The independence exercises
([phynics/axoloty-embedded#79](https://github.com/phynics/axoloty-embedded/issues/79))
remain open and were removed from the v1 gate.
The debug products require Core 1.0 as of `axoloty-debug` v0.1.0, which closed
[phynics/axoloty-debug#6](https://github.com/phynics/axoloty-debug/issues/6).
The item kept out of 1.0 that remains open is
[#1044](https://github.com/phynics/axoloty/issues/1044). Three items from that
list closed after 1.0.1: [#998](https://github.com/phynics/axoloty/issues/998),
merged in [#1078](https://github.com/phynics/axoloty/pull/1078);
[#1061](https://github.com/phynics/axoloty/issues/1061), merged in
[#1081](https://github.com/phynics/axoloty/pull/1081); and
[#1060](https://github.com/phynics/axoloty/issues/1060), whose
[ADR 0015](./adr/0015-axoloty-1-soft-state-presence.md) is accepted and whose
presence wire fields merged in [#1082](https://github.com/phynics/axoloty/pull/1082).

### Zenoh status

- **Host binding:** shipped experimental in 0.9.0 as the `AxolotyZenoh`
  package, in client and peer modes. It is still experimental in 1.4.0.
- **Embedded binding:** firmware and carrier work belong to
  `phynics/axoloty-embedded`. Device peer-mode qualification is deferred beyond
  embedded v1.
- **Wire encoding is `axoloty/1` CBOR.** The profile shipped in 0.10.0, and
  [ADR 0009](./adr/0009-zenoh-carries-only-axoloty-1.md) makes Zenoh carry only
  that profile. Zenoh peers built on 0.9.x do not interoperate with 0.10.0 or
  later. The C façade counts an `Encoding` label that diverges from
  `application/cbor` and reports it once; the sample is still delivered. The
  Swift binding does not expose that count
  ([#1062](https://github.com/phynics/axoloty/issues/1062)).
- **Consumption:** host consumers can enable the `Zenoh` trait on the root
  SwiftPM dependency ([ADR 0018](./adr/0018-opt-in-root-zenoh-product.md)).
  The nested package exposes the portable core for embedded builds.
  Zenoh remains outside the Core 1.0 stability contract. The graduation
  evidence issue [#1045](https://github.com/phynics/axoloty/issues/1045) is
  closed, and Zenoh stays experimental. The fault tests of
  [#1260](https://github.com/phynics/axoloty/issues/1260) show that the runtime
  recovers from a stalled or restarted router. Messages from before the loss can
  be lost, and the runtime
  [reports how many](./transports/zenoh.md#a-router-that-stalls-or-restarts).

### 1.0 scope

The 1.0 API freeze covers the following:

- **Stable Core 1.0 products:** `Axoloty`, `AxolotyWire`, `AxolotyProtocol`,
  `AxolotyObjectModel`, `AxolotyStaticRuntime`, and `AxolotyMQTT`.
- **Everything else is experimental** for Core 1.0. This includes Zenoh,
  Coaty convenience models, SensorThings and IO-routing products,
  macro-generated schema support, the `Tools/` harness, and products in the
  sibling `phynics/axoloty-debug` package.
- **`axoloty/1` CBOR is in 1.0 scope and implemented.** The bounded
  codec, `axoloty/1` routes, frozen golden corpus, host/static trace parity,
  Zenoh-only profile, and embedded consumer contract surface shipped in 0.10.0.
  The CBOR-only portable consumer surface is Advertise, Discover, Resolve,
  Deadvertise, Channel, Update, and Complete, with predicates, filters, and
  JSON-only object-model APIs as tested absences
  ([#1063](https://github.com/phynics/axoloty/issues/1063)).
  [ADR 0009](./adr/0009-zenoh-carries-only-axoloty-1.md) makes it the only
  Zenoh encoding, and `coaty/3` JSON stays sealed on MQTT for CoatyJS
  compatibility. [Epic #977](https://github.com/phynics/axoloty/issues/977)
  delivered the profile and closed. The `wire-cbor` tier
  runs the corpus and trace parity on every pull request.
- **Not frozen:** a JSON Zenoh encoding, or any JSON-only codec surface that the
  CBOR profile would replace.

The version numbers, deprecation window, and security support for these
products are recorded in [the versioning and deprecation policy](./versioning.md)
and [`SECURITY.md`](../SECURITY.md). Scoping decisions are recorded in the
closed historical review
[#978](https://github.com/phynics/axoloty/issues/978). The 1.0 acceptance
checkpoint [#1043](https://github.com/phynics/axoloty/issues/1043) and the API
audit [#1000](https://github.com/phynics/axoloty/issues/1000) are closed. The
owner decision to cut 1.0 is recorded in
[#1059](https://github.com/phynics/axoloty/issues/1059).

## Completed: 0.7 architecture stabilization and transport boundary

The 0.7 line had two accepted programs. [Epic #753](https://github.com/phynics/axoloty/issues/753)
concentrated
orchestration, runtime registration, SensorThings workflows, and typed IO
state behind deep modules with explicit ownership.

The delivered outcomes are:

- runtime composition is explicit: `RuntimeBuilder` owns a finite
  transactional registration draft and `RuntimeDefinition` is the immutable
  value produced by `finish()`;
- first-party runtime modules use stable keys, and duplicate registration is
  rejected atomically;
- SensorThings supports Thing-driven observation through a bounded registry;
- typed IO state is concentrated behind the executor that owns it;
- canonical test tiers declare their execution boundaries; live Zenoh is an
  opt-in router-backed tier, separate from ordinary verification; attested
  tier nodes run only when their owning tier is selected.

[Epic #781](https://github.com/phynics/axoloty/issues/781) then made the
transport a declared, enforced boundary: MQTT behind an adapter product, a
transport port that carries a finished route, a package-scoped runtime
extension surface, a machine-checked module policy, and a root package that
declares only libraries. It carries the v0.7.0 release, because its changes are
source-breaking and landed before 0.7.0 was tagged; releasing twice would ask
consumers to migrate twice for one architectural change.

Outcomes are recorded in [`docs/releases/0.7.0.md`](./releases/0.7.0.md) and
the removed public API is mapped in
[the migration guide](./migration/from-0.6-to-0.7.md).

### 0.7 delivery

| Issue | Outcome | Status |
|---|---|---|
| [#755](https://github.com/phynics/axoloty/issues/755) | Centralize canonical test-plan resolution. | Merged |
| [#754](https://github.com/phynics/axoloty/issues/754) | Extract release certification commands. | Merged |
| [#756](https://github.com/phynics/axoloty/issues/756) | Split remaining tooling command families. | Merged |
| [#758](https://github.com/phynics/axoloty/issues/758) | Replace runtime construction and registration. | Merged |
| [#759](https://github.com/phynics/axoloty/issues/759) | Install SensorThings sources and direct observation. | Merged |
| [#757](https://github.com/phynics/axoloty/issues/757) | Add Thing-driven bounded SensorThings registry. | Merged |
| [#760](https://github.com/phynics/axoloty/issues/760) | Concentrate executor-owned typed IO state. | Merged |

The `embedded` category is the hardware-free Core Embedded Swift gate and runs
on the pinned Linux container. Device qualification is recorded in
`phynics/axoloty-embedded`.

## Completed: 0.6 architecture alignment

[Epic #627](https://github.com/phynics/axoloty/issues/627) replaced the historical v1 direction in [#272](https://github.com/phynics/axoloty/issues/272). Axoloty 0.6 aligned host and constrained-device execution around one portable protocol critical path before any stability release.

The delivered outcomes were:

- one production wire, parser, schema, and protocol processor across host and static runtime profiles;
- explicit finite resource behavior and structured atomic saturation;
- a value-oriented typed and dynamic object model without a process-global class registry;
- structured `AxolotyRuntime` composition and lifecycle instead of Container/controller ownership;
- typed IO endpoints and binding-specific external IO routes without a general raw-MQTT runtime API;
- optional SensorThings, Coaty convenience-model, and automatic IO-routing products;
- structural, trace-equality, compatibility, resource, and documentation release gates.

The accepted boundaries and invariants are in [`ARCHITECTURE.md`](../ARCHITECTURE.md). Canonical terms are in [`CONTEXT.md`](../CONTEXT.md).

G0 through G6 are complete. G5 / #633 delivered typed IO, binding-specific
external routes, and the optional `AxolotyIoRouting` and `AxolotySensorThings`
products. G6 / #634 delivered the 0.6 release gate.

### 0.6 gates

| Gate | Outcome | Status |
|---|---|---|
| [G0 #628](https://github.com/phynics/axoloty/issues/628) | Establish direction and repository authority. | Complete |
| [G1 #629](https://github.com/phynics/axoloty/issues/629) | Prove bounded portable-toolchain assumptions. | Complete |
| [G2 #630](https://github.com/phynics/axoloty/issues/630) | Establish the portable wire/protocol foundation. | Complete |
| [G3 #631](https://github.com/phynics/axoloty/issues/631) | Ship the modern object model. | Complete |
| [G4 #632](https://github.com/phynics/axoloty/issues/632) | Replace the runtime and unify execution. | Complete |
| [G5 #633](https://github.com/phynics/axoloty/issues/633) | Modernize IO and optional product boundaries. | Complete |
| [G6 #634](https://github.com/phynics/axoloty/issues/634) | Prove non-divergence and release 0.6. | Complete |

Implementation tickets are created lazily as each gate opens. [AT Protocol research #522](https://github.com/phynics/axoloty/issues/522) is closed. Any later exploration must stay peripheral host-side work and must not reshape the portable core.

## Explicit non-goals

The Core 1.0 contract excludes the following:

- a replicated object store;
- Core consensus or Raft;
- automatic replay of accepted request commands after reconnect;
- controller restoration;
- a Core authentication or authorization contract;
- an automatic bridge between wire domains or transports;
- BLE Mesh or other BLE transports;
- device peer-mode qualification before embedded v1;
- dynamic profile registration or live runtime reconfiguration;
- a schema migration engine;
- AT Protocol production integration;
- WASM or libp2p transports;
- complete ESP32-C6 capability parity with the host profile;
- a second compatibility runtime.

The full ownership and supersession map is in
[ADR 0012](./adr/0012-approved-product-and-ownership-contracts.md).
