# Axoloty roadmap

Axoloty shares one bounded protocol implementation between hosts and
devices. The next goal is to let their applications recover from a lost
connection with less code. The owner adopted a v2 specification on
27 December 2026. On 1 January 2027 the owner decided that v2 is a breaking
Core 2.0, and the [v2 goals](./proposals/axoloty-v2.md) replaced that
specification. The goals are proposed and await adoption.
[Epic #1423](https://github.com/phynics/axoloty/issues/1423)
tracks progress and decisions. It replaces
[epic #1381](https://github.com/phynics/axoloty/issues/1381), which holds the
record of the 1.x trials.

## Current checkpoint

[`VERSION`](../VERSION) identifies the current released version (`1.11.1`).
[1.11.1](./releases/1.11.1.md) fixes the order of a queued refresh and an
expiry report, and makes the test suite pass on macOS again.
[1.11.0](./releases/1.11.0.md) reports the end of a peer object that has
no slot in the object table, replaces an advertised object in one step, lets a
runtime that was started with `start` reconnect by itself, and encodes JSON
envelopes for both profiles. The [six Core products](#10-scope) remain frozen.
Zenoh and the ordered reader remain experimental. Each device image needs its
own evidence.

**1.11.0 is provisionally the last feature release of 1.x.** The owner decided
this on 1 January 2027. Later 1.x releases take fixes.

**V2 is Core 2.0.** The owner decided on 1 January 2027 that v2 is a
breaking release with a redesigned host API. No date has been chosen. v2
introduces `axoloty/2`. Migration from 1.x is not a goal. On 2 January 2027
the owner decided that Core 2.0 has one carrier, Zenoh, and that MQTT and
`coaty/3` leave. The iPhone and a link for phones are later work. The
[1.x assessment](./proposals/v1-assessment.md) explains why shared protocol
tests alone cannot tell a dashboard whether a reading is fresh or a
catalogue whether a provider is still there.

## What v2 aims for

The [v2 goals](./proposals/axoloty-v2.md) give the evidence and the measures
for each goal.

| Goal | Outcome |
| --- | --- |
| 1 | An application keeps a bounded account of what its runtime observed, through an outage, a late join and overload, and learns where that account has a gap. |
| 2 | Core 2.0 has one way each to start, publish, request and observe. A command returns an outcome that says what the caller may conclude. |
| 3 | Core 2.0 speaks a native profile, `axoloty/2`, with addressed commands, and a host application runs on it with stable products, including `AxolotyZenoh`. |
| 4 | On a device, one layer owns link recovery, and a refused publish carries a reason. |
| 5 | Anyone can rerun the check behind a support claim, and the inspector works on Zenoh. |
| 6 | Links are authenticated and encrypted. This goal does not gate Core 2.0. |

## What v2 must prove

These two outcomes come from the specification of 27 December 2026. They
remain the pass conditions of the trials on 1.x, and goals 1, 2 and 5 build
on their results.

| Outcome | Pass condition |
| --- | --- |
| The original dashboard recovers and a new observer can join | Run 100 consecutive router outages on one ESP32-C6 boot with the same dashboard watch. Both observers must independently rediscover the sensor and receive three fresh readings before the same 90-second deadline. Repeat for Wi-Fi loss and a reboot. Keep the 512-byte sensor and meet the [timing and resource limits](./proposals/v2-sensor-trial.md#evidence-and-verdict). |
| Applications can remove recovery code | The dashboard uses one reader. Gnostic removes a lost provider from the active catalogue within 55 seconds of loss and keeps a healthy one visible throughout the connected trial. Demonstrate the [reduction in application code](./proposals/v2-plan.md#e2-prove-the-reduction-in-application-code) without duplicate edits, incomplete results presented as complete, or replayed commands. |

These deadlines apply to the specified trials. Neither is a general network
guarantee. A run can recover and still lose messages. Count both.

## Delivery order

Progress on 1 January 2027:

- **Step A is complete.** Core 1.10.0 shipped [#1379](https://github.com/phynics/axoloty/issues/1379)
  and [#1380](https://github.com/phynics/axoloty/issues/1380).
  [Embedded adopted the release](https://github.com/phynics/axoloty-embedded/pull/233)
  and qualified both ESP32-C6 sensor profiles. All four firmware profiles
  reproduced byte for byte. The two previous Zenoh certificates were superseded.
- **Steps B and C remain experimental.** A [tracking snapshot](./proposals/tracking-trial.md#the-deadline)
  cannot establish when a displaced peer last renewed. The [dashboard comparison](https://github.com/phynics/axoloty-embedded/issues/202)
  eliminated polling and stream merging but retained one recovery timer.
  The [reader now supports timed reads](./proposals/scoped-reader-trial.md#persistent-dashboard)
  and reports early departures for an exact source and object ([#1408](https://github.com/phynics/axoloty/issues/1408)).
  With them the [dashboard has no recovery timer of its own](https://github.com/phynics/axoloty-embedded/pull/235)
  and runs as one task. The result uses simulated time and no device.
- **Step D waits for the [silent-router fix](https://github.com/phynics/axoloty-embedded/issues/231).**
  [Embedded's work order](https://github.com/phynics/axoloty-embedded/issues/162)
  puts the direct publishing checks first, then requires hardware evidence for
  a router that keeps TCP open but stops responding. The qualification cut a
  relay 100 times with the router running and used fresh observers. The
  [physical trial](https://github.com/phynics/axoloty-embedded/issues/204)
  must restart the router 100 times while the original observer stays attached.
- **Step E2 has a first result.** The command tests ([#1383](https://github.com/phynics/axoloty/issues/1383)) are done. In the
  [catalogue comparison](https://github.com/phynics/axoloty/issues/1384#issuecomment-8244357516) Gnostic could not remove
  any code, so it keeps its fallback. A [rerun](https://github.com/phynics/axoloty/issues/1384#issuecomment-8249719198)
  confirmed two reader fixes and showed that large bursts need more than the default limits.
  The [rerun with timed reads](https://github.com/phynics/axoloty/issues/1384#issuecomment-8285542707)
  showed that the reader alone cannot replace Gnostic's adapter yet, and that the
  adapter's remaining false hides come from its full-table sample. Since 1.11.0
  the runtime reports the lease end that the sample stood in for.

A, B and E1 can start together. C can reproduce failures now. Use the
results of B and E1 to decide what C still needs. D and E2 can finish
independently. The [delivery plan](./proposals/v2-plan.md) names the
owners and stop conditions. The [40 conformance cases](./proposals/v2-conformance.md)
define the expected observations.

| Step | Work and owner | What unlocks the next step |
| --- | --- | --- |
| A | Core [#1379](https://github.com/phynics/axoloty/issues/1379) and [#1380](https://github.com/phynics/axoloty/issues/1380) with Embedded [#200](https://github.com/phynics/axoloty-embedded/issues/200) and [#201](https://github.com/phynics/axoloty-embedded/issues/201) | P1–P7 and B1–B4. Match the whole type list and validate every generated route and envelope before committing a send. Preserve raw dispatch and device budgets. |
| B | Core [#1371](https://github.com/phynics/axoloty/issues/1371) with Gnostic [#917](https://github.com/phynics/Gnostic/issues/917) | S1–S7. Replay the same inputs with 1.8.0 sampling, 1.9.0’s flag and the experimental read. Measure what each can tell the consumer. |
| E1 | Gnostic [#784](https://github.com/phynics/Gnostic/issues/784#issuecomment-7951100499) | Try scoped Discover, Query and Call on 1.8.0. Count manual correlations, waiters, cancellation and payload work before and after. Report each unported path. |
| C | Core [#1382](https://github.com/phynics/axoloty/issues/1382) with [the persistent dashboard](https://github.com/phynics/axoloty-embedded/issues/202) and Gnostic | W1–W8 and L1–L5. Test a paused reader across reconnect and a full queue followed by silence first. Reuse existing scopes. Record any fact the consumer cannot observe. |
| D | Embedded [#203](https://github.com/phynics/axoloty-embedded/issues/203) and [#204](https://github.com/phynics/axoloty-embedded/issues/204) after A, C and [#231](https://github.com/phynics/axoloty-embedded/issues/231) | Prove the verdict rejects injected faults before running the [paired observers](./proposals/v2-sensor-trial.md). Report each observer’s worst cycle. Complete loss accounting needs [#183](https://github.com/phynics/axoloty-embedded/issues/183) and queue peaks need [#186](https://github.com/phynics/axoloty-embedded/issues/186). |
| E2 | Core [#1384](https://github.com/phynics/axoloty/issues/1384) and [#1383](https://github.com/phynics/axoloty/issues/1383) with Gnostic [#917](https://github.com/phynics/Gnostic/issues/917) and [#933](https://github.com/phynics/Gnostic/issues/933) after B, C and E1 | G1–G9 and the command tests. Compare catalogue decisions and actual provider effects under identical faults. Count application code across every helper. Stop on a false eviction, hidden loss or replay. |
| F | [Product owners](https://github.com/phynics/axoloty/issues/1381) after D and E2 | Review both reports, mixed-version compatibility, migration and rollback. Publish only the claims the evidence supports. Each release still needs approval. |

### How tracking was closed

`RuntimeEventContext.isTracked` answers whether a delivered peer Advertise
had a slot. A local object can take that slot later without another
notification. In [case G8](./proposals/v2-conformance.md#a-deadline-that-snapshots-alone-cannot-guarantee),
a lost peer and a healthy one produced identical tracking reads until after
the removal deadline. Since 1.11.0 a host runtime keeps the lease of an
object without a slot, and `presenceExpiries()` reports its end
([ADR 0028](./adr/0028-host-keeps-leases-of-untracked-objects.md)). Gnostic
can remove its fallback once its own rerun confirms this. The optional
observation product
[#1044](https://github.com/phynics/axoloty/issues/1044) also waits for
[consumer evidence](https://github.com/phynics/Gnostic/issues/707).

## Next releases

Keep the [existing authority boundaries](https://github.com/phynics/axoloty/issues/1125).
Applications own durable state, identities, permissions and reconciliation.
Keep `coaty/3` sealed and test it against pinned CoatyJS. Preserve host and
static behavior on `axoloty/1`. Reconnection never gives permission to
repeat an admitted command. A missing answer can leave the outcome unknown.

A fix can ship in 1.x under the [versioning policy](./versioning.md)
when its own tests and review pass. Core 2.0 is decided and needs no further
demonstrated incompatibility. It introduces `axoloty/2` under the
[conditions of the plan](./proposals/v2-plan.md#version-and-scope-decisions).
Core 2.0 has one carrier, Zenoh. The goals list the
[platforms](./proposals/axoloty-v2.md#carrier-and-platforms).

### Work with separate acceptance criteria

- **Protocol coverage.** An independent peer, written from the documents alone, found missing
  rules in `axoloty/1`. [#1386](https://github.com/phynics/axoloty/issues/1386) added them to the specification.
- **Zenoh.** [#1281](https://github.com/phynics/axoloty/issues/1281) supports
  [Gnostic’s discovery work](https://github.com/phynics/Gnostic/issues/892).
  [#1286](https://github.com/phynics/axoloty/issues/1286) still needs macOS,
  mobility and per-fault evidence of local and remote timeliness. Account
  for [upstream bugs](https://github.com/phynics/axoloty/issues/1292).
  Promotion [#1278](https://github.com/phynics/axoloty/issues/1278) needs
  a long application run and a decision on [proposed ADR 0027](./adr/0027-stable-zenoh-host-product.md).
  [Encryption and identity](https://github.com/phynics/axoloty/issues/1285)
  wait for a design that includes devices under [ADR 0025](./adr/0025-zenoh-encryption-waits-for-devices.md).
- **Apple MQTT.** 1.11.0 reports a refused connection on macOS at once
  ([#1411](https://github.com/phynics/axoloty/issues/1411)). The iPhone trial has
  separate acceptance criteria.
- **Presence.** 1.11.1 fixes a refresh that waited behind the presence tick and
  left a live tracked peer reported as expired ([#1416](https://github.com/phynics/axoloty/issues/1416)).
- **Timeline composition.** Test [foreground use, lock and resume on an iPhone](https://github.com/phynics/axoloty/issues/1372).
  Linux trials showed that [an old MQTT will can arrive after a restart](https://github.com/phynics/axoloty/issues/1373)
  and that [two runtimes can share an identity without forwarding messages](https://github.com/phynics/axoloty/issues/1374).
- **Firmware and capacity.** Follow [Embedded’s release order](https://github.com/phynics/axoloty-embedded/issues/162).
  [Single-format builds](https://github.com/phynics/axoloty/issues/1368)
  wait for a format selection decision, a fresh live CoatyJS run and device
  measurements. Keep the [2,048-byte sensor](https://github.com/phynics/axoloty-embedded/issues/155)
  separate from the 512-byte trial. Hosted frames remain opt-in up to
  [8 MiB](./adr/0020-hosted-frames-stay-at-8-mib.md). Require the
  [binding and deployment evidence](./adr/0017-configurable-payload-limits.md)
  before claiming a particular capacity or isolation.

## Completed: Core 1.0 and embedded v1

Axoloty 1.0.0 freezes the six Core products. It builds on 0.10.0, which shipped
the `axoloty/1` CBOR profile
([epic #977](https://github.com/phynics/axoloty/issues/977)) as the only Zenoh
encoding, and 0.9.0, which closed
[epic #845](https://github.com/phynics/axoloty/issues/845) and moved firmware
and device qualification into `phynics/axoloty-embedded`. The release records
are [`docs/releases/1.11.1.md`](./releases/1.11.1.md),
[`docs/releases/1.11.0.md`](./releases/1.11.0.md),
[`docs/releases/1.10.0.md`](./releases/1.10.0.md),
[`docs/releases/1.9.0.md`](./releases/1.9.0.md),
[`docs/releases/1.8.0.md`](./releases/1.8.0.md),
[`docs/releases/1.7.0.md`](./releases/1.7.0.md),
[`docs/releases/1.6.1.md`](./releases/1.6.1.md),
[`docs/releases/1.6.0.md`](./releases/1.6.0.md),
[`docs/releases/1.5.0.md`](./releases/1.5.0.md),
[`docs/releases/1.4.0.md`](./releases/1.4.0.md),
[`docs/releases/1.3.0.md`](./releases/1.3.0.md),
[`docs/releases/1.2.0.md`](./releases/1.2.0.md),
[`docs/releases/1.1.0.md`](./releases/1.1.0.md),
[`docs/releases/1.0.1.md`](./releases/1.0.1.md),
[`docs/releases/1.0.0.md`](./releases/1.0.0.md),
[`docs/releases/0.10.0.md`](./releases/0.10.0.md), and
[`docs/releases/0.9.0.md`](./releases/0.9.0.md). The approved product and
ownership contracts are in
[ADR 0012](./adr/0012-approved-product-and-ownership-contracts.md).

Embedded [superseded the original ESP32-C6 certificates](https://github.com/phynics/axoloty-embedded/tree/main/releases/revocations)
for Core 1.0.1. They document the [earlier milestone](https://github.com/phynics/axoloty-embedded/issues/73).
For current qualification, check the [firmware lock](https://github.com/phynics/axoloty-embedded/blob/main/axoloty-core.lock.json)
and [release-image evidence](https://github.com/phynics/axoloty-embedded/issues/167).

On Core 1.8.0 and firmware `11869a8`, both ESP32-C6 roles passed the
[presence check](https://github.com/phynics/axoloty-embedded/issues/156#issuecomment-8116624725)
with one leased peer and an unleased control. Seven-agent capacity remains
unproven. Both sensor images passed the [runtime, largest-frame and recovery checks](https://github.com/phynics/axoloty-embedded/issues/167#issuecomment-8118814431).
The [firmware handoff](https://github.com/phynics/axoloty-embedded/issues/162#issuecomment-8118884512)
recorded validated certificates for the two Zenoh profiles, pending
publication. The existing recovery test starts fresh observers. Step D
also requires the original dashboard to recover.

The Embedded v1 epic,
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
  package, in client and peer modes. 1.6.0 added router mode. The host
  binding remains experimental.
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
