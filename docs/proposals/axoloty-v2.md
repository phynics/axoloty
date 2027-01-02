# Axoloty v2 design goals

**Proposed on 2 January 2027. Not yet adopted.** This page replaces the v2
specification of 27 December 2026 and the six goals of 1 January 2027. The
owner's [decisions of 1 and 2 January](#decisions-in-force) are in force. The
seven goals and their measures await adoption.
The [v2 specification](./v2-spec.md) says how v2 reaches the goals.
[Epic #1423](https://github.com/phynics/axoloty/issues/1423) tracks the work,
and [#1424](https://github.com/phynics/axoloty/issues/1424) tracks the prototype.

Axoloty 1.x shares one bounded protocol implementation between hosts and
small devices. That part works. The [1.x assessment](./v1-assessment.md)
found that applications still have to work out what they can trust after a
failure. A dashboard cannot tell whether a reading is fresh. A catalogue
cannot tell whether a provider is still there. A caller cannot tell how many
providers ran its command.

v2 makes those answers the library's job. Core 2.0 is a breaking release, so
it also removes what 1.x collected on the way: four ways to start a runtime,
six ways to read events and 2,381 frozen public symbols.

v2 is for Gnostic first. It is also for developers who build cooperative
applications on a local network: programs that find each other without
configuration and send each other requests. Core supplies the discovery and
request primitives for them.

A developer leaves a dashboard running while a sensor goes away and comes
back. The dashboard shows when the last reading arrived, whether the sensor
answered a new search, and where the dashboard's own view has a gap. If a
command reply goes missing, the application learns that the outcome is
unknown, and nothing submits the command again.

## Decisions in force

The owner made these decisions on 1 and 2 January 2027.

| Decision | Consequence |
| --- | --- |
| v2 is a breaking Core 2.0 with a redesigned host API. | 1.11.x takes fixes until Gnostic and Yakamoz run on Core 2.0. Then it ends. |
| v2 introduces `axoloty/2`. | [Goal 3](#3-a-native-protocol-axoloty2-and-a-stable-host-stack-on-it) defines the profile. Core 2.0 does not read `axoloty/1`. |
| Migration is not a goal. | Every participant of a deployment moves together. |
| Core 2.0 has one carrier, Zenoh. | MQTT, `coaty/3` and the Coaty object model leave. 1.11.x is the last line that talks to CoatyJS. |
| The iPhone, the access link, forwarding between transports and Bluetooth are later work. | `axoloty/2` keeps what an access link needs. This replaces the decision of 2 January that v2 supports heterogeneous transports. |
| A participant is full or embedded. | A device sends and receives a fixed subset of the event families, and each of its frames is valid. |
| A host joins a local network without configuration. | [Goal 4](#4-joining-without-configuration). The mesh has no protection in Core 2.0, and the documentation says so. |
| Authenticated, encrypted links are a later goal. | [Goal 7](#7-authenticated-encrypted-links). An accepted ADR fixes the identity model before the profile freezes. |
| `AxolotyIoRouting` and `AxolotySensorThings` are dropped at first. | They return when a consumer needs them. |
| Core 2.0 takes an exception to the deprecation policy. | No 1.12.0 release comes first. |
| v2 has no date. | A release ships when its [gates](#what-gates-the-core-20-tag) pass. |

## Goals

The goals are ranked. Design an earlier goal before a later one where they
meet. Each goal lists what "done" means, so that a release can claim the goal
or say plainly that it cannot.

### 1. Trustworthy local evidence through disruption

An application keeps a bounded account of what its runtime observed about
each peer, through an outage, a late join and overload. The account never
claims more than the evidence supports. Unknown, stale and incomplete are
explicit states. The runtime reports a gap even when no further message
arrives.

The protocol cannot tell a dead provider from a missed renewal until a lease
ends. So this goal promises agreement with what the runtime observed. It does
not promise knowledge of the peer.

1.11.0 closed most of the distance. In the last
[catalogue rerun](https://github.com/phynics/axoloty/issues/1384), Gnostic's
adapter no longer needs its full-table sample, because the runtime reports
the lease end of an object without a slot
([ADR 0028](../adr/0028-host-keeps-leases-of-untracked-objects.md)). One
runtime failure remains. A catalogue that attaches late never sees a healthy
provider whose renewals are silent, because the runtime tracked the provider
before the catalogue attached. The experimental ordered reader also has one
open defect, and 1.11.1 fixed a second one:

- When a peer withdraws its own ID, the
  [reader](../../Source/Runtime/Executor/ProtocolExecutor+OrderedEvents.swift#L127-L165)
  removes the other objects of that peer. The processor keeps them.
- Fixed in 1.11.1: a refresh that waited behind the presence tick left a live
  tracked peer reported as expired
  ([#1416](https://github.com/phynics/axoloty/issues/1416)). Core 2.0 keeps the
  trace as a test.

Core supplies one ordered feed whose events agree with the processor. The
four ideas of the [watch rules](./scoped-reader-trial.md#watch-rules-that-the-cases-expect)
carry over: separate facts for each key, local commit order, a terminal gap,
and no healing from old results. Catalogue and discovery policy stay with the
application until two consumers need the same mechanics
([#1044](https://github.com/phynics/axoloty/issues/1044)).

The design must answer these questions first:

- **What the initial state holds.** A processor row keeps the object ID, the
  source, the lease and the owner epoch. It keeps no Advertise payload. The
  initial state is either keys and leases, or it needs payload storage with
  its own budget.
- **Where the initial state ends.** A change must fall either inside the
  initial state or after it, never in both and never in neither.
- **What a device gets.** Decided: nothing. The feed is a host feature. An
  embedded participant keeps the earlier lease behavior.

Done when:

- Every catalogue case of #1384 passes without an application fallback. The
  cases include late attachment to a healthy provider that renews silently.
- A peer withdraws its own ID, and its still-leased sibling stays visible in
  the feed.
- The trace of #1416 reports the peer as live.
- A reader that overflows during silence gets one terminal gap on its next
  read ([L1–L5](./v2-conformance.md#saturation-and-teardown)).
- A test fills the 4,096-lease table of ADR 0028. Each affected reader learns
  that expiry reports have stopped for those keys.
- A host test records the longest time for which a vanished peer stays
  reported as present. It reports the token path and the lease path apart, and
  the release notes state both numbers.

### 2. One small Core 2.0 API with explicit command outcomes

A host application has one way to start a runtime, one way to publish, one
way to request and one way to observe. Every command returns an outcome that
says what the caller may conclude.

Today a host runtime starts through `start()`, `start(reconnect:)`, `run()`
or `withRunning`. It reads events through `events()`, `observe`,
`observeDepartures`, `presenceExpiries()`, `states()` or the experimental
`withOrderedReader`. These streams share no commit order, which is why
Gnostic waits 500 ms and compares timestamps. The six frozen products hold
[2,381 public symbols](../api/core-1.0-public-symbols.json), 776 of them in
`Axoloty`.

The [command trial](./command-recovery-trial.md) shows what the API must say.
Choosing the reply of provider B did not stop provider A. A dual-route Update
made two edits at each provider. A reconnect added none. The
[four outcomes](./command-recovery-trial.md#what-a-caller-may-conclude) hold
on any profile:

- A refusal before admission means that nothing was submitted.
- After admission, a missing reply, a cancellation or a loss means that
  execution is unknown.
- A reply means that this responder reported this result.
- Choosing among replies does not restrict who executed.

The API names a broadcast Call or Update as broadcast. An addressed command,
which only its target may execute, comes with `axoloty/2` in goal 3. The
application keeps durable admission and reconciliation.

The design must answer these questions:

- **Host capacity.** Decided. A host runtime holds a `ProtocolProcessor<256>`
  inline today, and creating one needs about 350 KB of stack in a debug build.
  The host processor moves to bounded heap storage behind the same processor.
  Devices keep fixed inline storage. This revises
  [ADR 0004](../adr/0004-literal-inline-bounded-runtime-state.md) for hosts.
- **Credential settings.** Reserve them in the transport configuration now,
  so that goal 7 can ship in a 2.x minor release.
- **The deprecation window.** Decided. 1.11.0 deprecated seven symbols, and the
  [versioning policy](../versioning.md#deprecation-policy) keeps a deprecated
  symbol for at least one minor release. Core 2.0 takes a recorded exception
  that names the seven symbols. No 1.12.0 comes first.

Done when:

- The Core 2.0 symbol inventory lists one lifecycle entry, one publish path,
  one request path and one observation feed for each runtime role.
- The dashboard and Gnostic's Discover, Query and Call paths run on Core 2.0
  with zero application correlations, reply waiters, recovery timers, polling
  loops and manual stream merges. Count every helper, as
  [step E2](./v2-plan.md#e2-prove-the-reduction-in-application-code) requires.
- The two-provider fixture passes on Core 2.0. A refusal causes zero
  invocations. A reconnect adds zero invocations.
- No consumer imports `@_spi(AxolotyExperimental)`.
- An addressed Call that stays open for 3,600 seconds with a payload of
  524,288 bytes gives the stated outcome in three cases: completed, cancelled
  and cut off. These are the sizes of a Gnostic Turn.

### 3. A native protocol, `axoloty/2`, and a stable host stack on it

Core 2.0 speaks a native profile that was designed for Axoloty, and a host
application runs on it with stable products.

`axoloty/1` is `coaty/3` encoded as CBOR
([ADR 0008](../adr/0008-axoloty-1-cbor-extension-profile.md)). It inherited
rules that 1.x has worked around ever since:

- **A command has no target.** A Call reaches every matching provider.
  Choosing one reply does not stop the others
  ([command trial](./command-recovery-trial.md#observed-effects)).
- **Some messages travel twice.** An Advertise or Update of a non-standard
  object type goes out on two routes. A receiver ignores the second Advertise,
  and the second Update invokes a handler again.
- **A withdrawal names no owner epoch.** A `deadvertise` carries only
  `objectIds`, so a late withdrawal from an earlier start can remove the
  objects of a peer that has restarted.
- **An object cannot change in place.** `replace`, added in 1.11.0, queues a
  Deadvertise and a new Advertise together.

`axoloty/2` fixes these four. The host stack is also unfinished today.
`AxolotyZenoh` is experimental. `RuntimeValueCodec.json()` works on `coaty/3`
only. A typed value holds 24 top-level fields on `axoloty/1` and 256 on
`coaty/3` ([ADR 0023](../adr/0023-field-limits-by-role.md)). Two of the five
[promotion conditions](https://github.com/phynics/axoloty/issues/1278) for
`AxolotyZenoh` are open: a long Gnostic run, and the decision on proposed
[ADR 0027](../adr/0027-stable-zenoh-host-product.md).

The profile keeps what works. Hosts and devices still share one processor.
State stays finite. A reading that must survive a restart of its sensor
carries a boot counter in the application payload, which needs no wire change
([#1388](https://github.com/phynics/axoloty/issues/1388)).

The profile follows these decisions:

- **One carrier.** Zenoh carries `axoloty/2`. The transport interface stays, so
  that a later release can add a carrier.
- **A native object.** An object has one type. The Coaty fields `coreType` and
  `objectType` leave. Whether Update merges into Call waits for measured use
  in Gnostic.
- **Two classes.** A participant is full or embedded. An embedded participant
  sends Advertise, Deadvertise, Channel, Resolve and Return. It receives
  Discover and an addressed Call. Each participant states the request families
  that it receives, so that a caller refuses an unsupported request before it
  sends.
- **Mixed limits.** A sensor with 512-byte payloads and a host with large
  payloads share one namespace. A sender respects the limits that a target
  declared.
- **One lease for each object.** An object that its owner abandoned expires,
  also when the owner stays.
- **The door for the access link.** The profile keeps a target in the route, a
  session number in the header and declared receive limits. A later access
  link for phones and Bluetooth then needs no new profile.

The design must answer these questions:

- **The identity model.** An accepted ADR states who may use a source ID and
  what a node verifies. It comes before the freeze, because a later answer
  could change a frame.
- **What a device pays.** The sensor works in 512 envelope bytes and 128 route
  bytes. Measure each new field and rule on the ESP32-C6 before it is fixed.
- **The Zenoh pin.** The pinned `zenoh-c` 1.10.2 has open upstream bugs
  ([#1292](https://github.com/phynics/axoloty/issues/1292)). Promote
  `AxolotyZenoh` on the Core 2.0 transport interface, with an upgrade plan.

Done when:

- `docs/protocol/axoloty-2.md` and a golden corpus define the profile, and
  host and static runtimes replay the same traces with the same results.
- In the two-provider fixture, an addressed Call runs zero handlers at the
  provider that is not its target, also across a restart of either provider.
- A native Update invokes each handler once.
- A withdrawal from an earlier owner epoch leaves the objects of the restarted
  peer in place.
- The bytes of an advertised object change in one frame, and no observer sees
  a removal between the old and the new object.
- The sensor runs `axoloty/2` within 512 envelope bytes, 128 route bytes and
  its four size budgets.
- A typed contract with a `Codable` value works in a typed observer, a
  responder and a request. The 24-field limit is either lifted or stated as
  the Core 2.0 contract.
- All five conditions of #1278 hold on the Core 2.0 transport interface, and
  an accepted ADR lists `AxolotyZenoh` as a stable product.
- The class vectors pass for a full and an embedded participant. A Call to a
  sensor gets a refusal before admission.
- A sensor and a host with large payloads share one namespace, and no frame
  above a declared limit reaches the sensor.
- An accepted ADR fixes the identity model before the profile freezes.
- A review shows that the [access link design](./v2-access-link.md) fits the
  frozen profile without a change of a frame.

### 4. Joining without configuration

Two programs on two computers on one local network find each other without an
address, and a new developer gets there from written steps.

Today a Zenoh host is by default a client of `tcp/127.0.0.1:7447` with
scouting off. Peer mode with multicast scouting exists, and its tests run on
one machine only ([support matrix](../SUPPORT_MATRIX.md)). Gnostic runs a
router with multicast off and one configured address. Setup needs six manual
steps ([Zenoh dependency](../dependencies/zenoh.md)), and no guide covers two
computers.

A host that gets only a namespace joins as a peer with scouting. A
configuration can still name endpoints for a network that multicast does not
reach. The manual install of the `zenoh-c` archive stays. This goal covers
hosts. A network with a device still needs one host in router mode or a
`zenohd` router, because a peer accepts no Zenoh client. A device gets the address of its node from its configuration, and a
device that finds its node by itself is later work.

The quickstart is one example with three nodes. One node offers an operation
and advertises its load. A requester discovers the providers, selects one and
calls it by address. The provider stops during the Call. The requester gets an
unknown outcome and selects another provider. The example proves discovery,
cooperation and requests together. Core does not select a worker, and it keeps
no queue and no durable job. Those stay with the application until one needs
them in Core.

The mesh has no protection in Core 2.0. Each program on the network that knows
the namespace can read, publish and use the source ID of another participant.
The quickstart says so, and the runtime reports its links as unprotected.

Done when:

- Two hosts with the same namespace and no address, on two computers on one
  local network, find each other and complete every event family.
- The written quickstart with two computers passes on a clean machine.
- The example with three nodes runs from the quickstart, with the provider
  that stops during a Call.

### 5. One owner for device recovery

On a device, one layer owns link recovery, the carrier reports what it can
do, and a refused publish carries a reason.

[Embedded #239](https://github.com/phynics/axoloty-embedded/issues/239) found
seven layers that recover the link. The shipped sensor uses only the
outermost one. It ends its session on the first failed publish, so each of
the 100 outages in [Embedded #204](https://github.com/phynics/axoloty-embedded/issues/204)
cost a session end and a new announcement. Both carriers advertise the same
capability mask and behave differently. A refusal reason becomes a `Bool` in
`ZenohCarrier.swift` before it reaches the application
([Embedded #220](https://github.com/phynics/axoloty-embedded/issues/220)).
[Embedded #238](https://github.com/phynics/axoloty-embedded/issues/238)
records two hazards in the Zenoh carrier that the recovery work builds on.

Embedded owns this goal. Core supplies static runtime results that can carry
a reason. Core 2.0 has no MQTT. The MQTT sensor image stays on Core 1.x as a
pinned regression fixture, and the carrier contract describes Zenoh.

Done when:

- Embedded #238, #239 and #220 are closed.
- The Zenoh sensor keeps Wi-Fi through a router outage on the tracked trial.
- Every refusal reaches the application with a reason. The reason is
  `unknown` only when the carrier cannot tell the causes apart.
- The Zenoh sensor image stays within its four size budgets.

### 6. Standing qualification and tooling

Anyone can rerun the check behind a support claim, and an operator can see
why an observation is present or missing.

The 100 router outages of Embedded #204 passed once, on Core 1.10.0. The
result rests on a scratch folder until
[Embedded #237](https://github.com/phynics/axoloty-embedded/issues/237) moves
the rig into the repository. The series measured the session teardown that
goal 5 removes, and the power case has not run. An independent peer written
from the documents alone found missing `axoloty/1` rules
([#1386](https://github.com/phynics/axoloty/issues/1386)). The evidence stays
on an unmerged branch. `axoloty-inspect` advertises Zenoh inspection and
links only `AxolotyMQTT`. It keys a discovered object by object ID alone and
reports an exhausted reply stream as a timeout. `axoloty-debug` resolves
Core 1.0.0 and allows no 2.x release, so the tools do not follow to Core 2.0
without a change.

Done when:

- From a clean clone, the tracked rig passes 100 router outages with the
  original observer and a late one, then the Wi-Fi case and the power case.
  The run uses Core 2.0 and the carrier of goal 5.
- A peer written from `docs/protocol/axoloty-2.md` alone runs in CI against
  each release candidate, for every event family of the profile.
- `axoloty-inspect` runs on Core 2.0 and inspects Zenoh
  ([Debug #3](https://github.com/phynics/axoloty-debug/issues/3)). It keys
  objects by source and object ID, and it separates a timeout from an
  exhausted reply stream.
- One failure fixture, replayed through an application and through the
  inspector, gives the same conclusion
  ([Debug #5](https://github.com/phynics/axoloty-debug/issues/5)).

### 7. Authenticated, encrypted links

A host or a device without a valid credential cannot join, and traffic
between participants is encrypted. This is a later goal. It ships in a 2.x
release after Core 2.0.

Zenoh links are unencrypted today, and an entry point accepts any peer.
[Gnostic #895](https://github.com/phynics/Gnostic/issues/895) needs
certificate admission at entry nodes. Two tickets hold the groundwork:

- [#1285](https://github.com/phynics/axoloty/issues/1285): mutual
  certificates over QUIC worked between hosts in a C program. TLS on `zenoh-c`
  1.10.0 to 1.10.2 can crash and must not be offered.
- [#1388](https://github.com/phynics/axoloty/issues/1388): a prototype of
  signed device messages costs 77 bytes for each message and about 20 KB of
  flash. Signing gives no confidentiality.

[ADR 0025](../adr/0025-zenoh-encryption-waits-for-devices.md) forbids
encrypted Zenoh links until devices have a solution. Shipping hosts first
needs an ADR that supersedes it. Link admission also becomes part of the Core
contract, which the Core 1.0 non-goals exclude. Application authorization
stays outside Core.

Done when:

- An accepted ADR supersedes ADR 0025 and records the host design and the
  device design.
- A host without a valid certificate cannot publish, receive or query, and
  both sides report why. The tests run on Linux and macOS.
- A certificate can be replaced, and the recovery after replacement is
  measured.
- Flash, heap and latency of the device path are measured on an ESP32-C6.

## Carrier and platforms

The owner decided these on 2 January 2027.

| Host | Support in Core 2.0 |
| --- | --- |
| Linux x86_64 | Validated, as today |
| macOS arm64 | Validated, with its own CI run |
| Linux arm64 | Best effort, with a pinned archive checksum and one recorded run of the Zenoh tiers |
| Intel Mac, iOS | None |

- Core 2.0 has one carrier, Zenoh. `AxolotyMQTT`, the JSON codec and the
  CoatyJS wire tier leave with `coaty/3`.
- Upstream publishes a `zenoh-c` 1.10.2 archive for Linux arm64 and for Intel
  Macs. [ADR 0010](../adr/0010-zenoh-supported-host-matrix.md) excludes both
  today, because they have no pinned checksum and no tier run.
- Yakamoz keeps MQTT for Intel Macs today
  ([Yakamoz #56](https://github.com/phynics/Yakamoz/issues/56)). Those users
  stay on 1.11.x.
- Gnostic builds MQTT only on Linux arm64 today. It moves to Zenoh there.
- A Zenoh device needs a router until device peer mode exists
  ([Embedded #60](https://github.com/phynics/axoloty-embedded/issues/60)).
- The tests without a router need an in-memory transport, because the
  in-process MQTT broker leaves.

### Why the iPhone waits

The owner wanted an iPhone as a limited participant and dropped it from v2 on
2 January 2027, after these checks.

- An iPhone app can serve requests only in the foreground. About 30 seconds
  after a lock or an app switch, iOS suspends the app and ends its
  connections. The other side hears nothing unless it sends.
- Upstream Zenoh publishes no iOS build and tests none. A `zenoh-pico` client
  runs in one App Store app over plain TCP. Nobody has shown an encrypted
  link, multicast scouting or a suspended app.
- The iPhone path of 1.x is MQTT, and its test
  ([#1372](https://github.com/phynics/axoloty/issues/1372)) has not run.

The [access link design](./v2-access-link.md) keeps the council's work for a
later release. That release can also carry the link over Bluetooth, for
devices and phones that Wi-Fi does not reach.

## Order of work

1. Settle the feed of goal 1 and the storage behind it. The API depends on
   its shape.
2. Design `axoloty/2` and the Core 2.0 API together, with the identity ADR.
   Reserve the credential settings of goal 7.
3. Build a prototype of the profile on Zenoh between two hosts and the sensor.
   It tests the [specification](./v2-spec.md) before the freeze.
4. Freeze the profile and the API.
5. Complete the host stack of goal 3 and the joining of goal 4.
6. Move the inspector and write the independent peer.
7. Run goal 5 in Embedded alongside steps 1 to 6.

## What gates the Core 2.0 tag

The Core 2.0 tag needs these:

- Goals 1 to 4.
- The sensor on `axoloty/2` within its budgets, which is a measure of goal 3.
- The independent peer of goal 6.
- `axoloty-inspect` on Core 2.0 with Zenoh, which is a measure of goal 6.

Device recovery, the hardware rig and protected links follow in 2.x releases.
v2 has no date.

## What v2 does not do

- No replicated object store, no consensus, and no automatic choice of an
  authority.
- No replay of an admitted Call or Update after a reconnect.
- No iPhone, no access link, no forwarding between transports and no
  Bluetooth in v2. They are later work.
- No MQTT, no `coaty/3` and no CoatyJS interoperability in Core 2.0.
- No protected link in Core 2.0.
- No worker selection, job queue or durable job in Core.
- No Intel Mac.
- No change to `coaty/3`. It stays sealed in 1.11.x.
- No application authorization in Core.
- No exactly-once effects, and no general timing guarantee. The deadlines of
  a trial apply to that trial.
- No mixed-version operation. Core 2.0 does not have to exchange messages
  with a 1.x peer, and no rollback path to 1.x is promised.

## What stays from 1.x

- Hosts and devices share one protocol processor
  ([ADR 0001](../adr/0001-shared-protocol-critical-path.md)).
- Portable state is finite. Saturation is structured and atomic.
- Applications own durable data, identities, permissions and reconciliation
  ([ADR 0012](../adr/0012-approved-product-and-ownership-contracts.md)).
- The three repositories keep their owners.

## Records that v2 changes

| Record | Change |
| --- | --- |
| [ADR 0004](../adr/0004-literal-inline-bounded-runtime-state.md) | Host storage is bounded heap storage. Devices stay inline. |
| [ADR 0008](../adr/0008-axoloty-1-cbor-extension-profile.md) | `axoloty/2` needs its own profile ADR. It drops the Coaty object fields. |
| [ADR 0009](../adr/0009-zenoh-carries-only-axoloty-1.md) | Superseded. Zenoh carries `axoloty/2` in Core 2.0. |
| [ADR 0010](../adr/0010-zenoh-supported-host-matrix.md) | macOS arm64 becomes validated. Linux arm64 joins with best effort. |
| [ADR 0012](../adr/0012-approved-product-and-ownership-contracts.md) | The list of six stable products changes with Core 2.0. MQTT and the Coaty models leave. |
| [ADR 0017](../adr/0017-configurable-payload-limits.md) | One namespace can hold participants with different limits. |
| [ADR 0018](../adr/0018-opt-in-root-zenoh-product.md) | `AxolotyZenoh` carries the profile of its release line. |
| [ADR 0022](../adr/0022-zenoh-without-a-central-router.md) | A host without configuration is a peer with scouting. |
| [ADR 0023](../adr/0023-field-limits-by-role.md) | The field limit of a typed value is lifted or stated. |
| [ADR 0025](../adr/0025-zenoh-encryption-waits-for-devices.md) | Stays until goal 7 supersedes it. |
| [ADR 0027](../adr/0027-stable-zenoh-host-product.md) | Still proposed. Decide it on the Core 2.0 transport interface. |
| [Versioning policy](../versioning.md) | A recorded exception for the seven symbols that 1.11.0 deprecated. |
| [Roadmap non-goals](../ROADMAP.md#explicit-non-goals) | Link admission enters the Core contract under goal 7. |
| `AGENTS.md` | The module list loses MQTT. The namespace rule for payload limits changes. |

The [specification](./v2-spec.md#19-changes-that-other-records-need) has the
complete list. One new ADR records the Core 2.0 scope after the owner approves
it.

## Where the earlier specification went

The specification of 27 December 2026 mixed goals with the rules that the 1.x
trials test. The rules moved to the documents that test them.

| Earlier section | Now in |
| --- | --- |
| Shared protocol requirements | [Conformance cases](./v2-conformance.md#shared-protocol-rules) |
| What a tracking read can establish | [Tracking trial](./tracking-trial.md#the-read-that-the-trial-tested) |
| What the application owns, and the proposed host watch | [Reader trial](./scoped-reader-trial.md#watch-rules-that-the-cases-expect) |
| Commands and other side effects | [Command trial](./command-recovery-trial.md#what-a-caller-may-conclude) |

The [delivery plan](./v2-plan.md) and the [sensor trial](./v2-sensor-trial.md)
keep the record of the 1.x trials.
