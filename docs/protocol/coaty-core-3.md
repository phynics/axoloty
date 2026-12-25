# Coaty Core Profile 3

This document is the normative Axoloty authority for the sealed `coaty/3`
compatibility profile. The portable package boundary landed in [G2 issue
#638](https://github.com/phynics/axoloty/issues/638). Executable wire and
semantic behavior remains governed by production code, the compatibility
matrix, committed fixtures, and the pinned CoatyJS reference agent.

Every normative section carries an implementation-status label:

- **Complete** means current Axoloty code and compatibility evidence implement the section.
- **Inherited** means the pinned CoatyJS reference remains normative while Axoloty's current implementation and evidence are reconciled.
- **Later gate** means the requirement is accepted, but its portable implementation belongs to the named gate.

## Event families

**Status: Complete for the sealed inventory; Inherited for wire semantics.**

- Advertise / Deadvertise
- Channel
- Associate / IoValue
- Discover / Resolve
- Query / Retrieve
- Update / Complete
- Call / Return

`AxolotyProtocol` exposes the same 13-family closed inventory through
`ProtocolCapability`; `AxolotyWire` must understand every family even when a
runtime capability set exposes only a subset. Payload semantics remain
inherited from the pinned reference; the shared processor and trace replay
cover all 13 family transitions without promoting a runtime API.

Each valid peer `ADV:<coreType>` delivers one Advertise, including an unchanged
repeat or a new payload for the same `(source, objectId)`. Selectors use the
payload's `objectType` when present. A valid `ADV::<objectType>` is the
alternate publication and is ignored even if it arrives first or alone.
An echo matching a locally owned record cannot refresh it.

The object table bounds tracking. A repeat refreshes the peer's role in
place. At capacity a new peer still delivers without acquiring a slot. A
new local Advertise can replace the first tracked peer in slot order. An
all-local full table rejects another local registration with
`capacityExceeded`. No failed publication displaces a peer.
Untracked and displaced peers have no record for Deadvertise to remove,
so their association rows cannot rely on this cleanup. See the
[tracking limits and capture](../wire-compatibility.md#peer-advertise-delivery-and-tracking).

An inbound Deadvertise is delivered once when `objectIds` is an array of
non-empty strings, as in CoatyJS, even when it names no known object. On both
`coaty/3` and `axoloty/1`, the host and static runtimes remove only peer records
matching the frame source and a listed object ID. A broker echo or late last
will on a local source still reaches observers. Naming a local record cannot
withdraw it or release its IO associations. In a mixed batch, matching peer
records are still removed. A local outbound Deadvertise can withdraw the
local record.

When a local or peer endpoint is withdrawn, its Associate rows survive if
another active record still names that object ID, even under a different
source. Otherwise, after the Deadvertise publication or delivery, the
processor reports each removed row in slot order. An external route is
deactivated immediately before its removal report only if the actor was
local. Withdrawing the last local actor also drops its subscription when a
peer with the same ID keeps the row alive. Runtimes must not re-dispatch these reports as Associate events. See [wire compatibility](../wire-compatibility.md#inbound-deadvertise-delivery-matches-coatyjs).

The processor stores a pair only if the runtime advertised its `IoSource`
or `IoActor` locally. A valid Associate for two foreign endpoints reaches
observers as an event without consuming a row or changing subscriptions.
For a local pair, repeating the same route and update rate or removing an
absent row returns `.ignored` without an event or state change.

The host uses `RuntimeDefinition.sourceID` for every lifecycle Advertise and
Deadvertise, including IO sources and actors. Endpoint IDs stay in the
payload. `IoValue` still uses the IO source ID on its topic. With a
`RuntimeIdentity`, the MQTT will is a single `DAD/<sourceID>` listing the
identity first and all lifecycle IO endpoints in registration order.
Without identity metadata, the host sends no will. Static registration and
replay use `registryID` as the Advertise source. The caller owns static
withdrawals and any transport will. See
[IO lifecycle ownership and migration](../wire-compatibility.md#io-lifecycle-ownership-and-migration).

## Request delivery

An Update publishes on `UPD:<coreType>`. When the object has an explicit
noncanonical type, it also publishes on `UPD::<objectType>` with a distinct
correlation. Both filters, pending slots and actions must fit before either
publication commits. Each peer copy delivers independently. Respond to each
using the ID from its own topic.

Discover, Query, Update and Call ignore inbound frames from a local source.
Resolve, Retrieve, Complete and Return each deliver for their matching request
until cancellation, deadline or transport reset. Both Update correlations
share one deadline and cancellation. A new request that finds every pending
slot taken first expires requests past their deadline. It then frees the oldest
Calls and Updates that already have a Return or Complete. Both correlations of
an Update are freed together. An active Discover or Query, or a request without
a reply, is never freed before its deadline. See the
[wire evidence](../wire-compatibility.md#update-and-request-delivery) and
[caller migration guidance](../API.md#request-delivery-and-migration).

## Compatibility rule

The common Axoloty composition uses a 2,048-byte encoded payload limit.
The Coaty route grammar and envelope carry no capacity fields. See
[wire compatibility](../wire-compatibility.md#decision-axoloty-2-kib-payload-ceiling)
for the current bound and [ADR 0017](../adr/0017-configurable-payload-limits.md)
for the common and hosted capacity targets.

**Status: Complete.**

| JSON reader bound | Value |
|---|---|
| Nesting, including the root | 32 levels |
| Indexed root object | 24 keys |
| Comparison of root keys | 1,048,576 bytes; 24 keys of 3,700 bytes always fit |
| Nested objects | No separate key count limit within the frame |

The root object is level 1. Each object or array adds one level, even
when empty. Scalars add none. Entering level 33 fails with `invalidNesting`.
Axoloty applies the [same limits to CBOR](./axoloty-1.md#bounds).
A check for repeated keys has a [fixed work limit](../wire-compatibility.md#reader-structure-limits).
These limits [deliberately differ from CoatyJS](../wire-compatibility.md#reader-structure-limits).

Axoloty matches the pinned CoatyJS reference where possible. A captured discrepancy is a defect unless matching is impossible or more harmful than an intentional break. Any unavoidable divergence requires regression coverage, evidence, and an update to [`docs/wire-compatibility.md`](../wire-compatibility.md).

New Axoloty primitives must not add proprietary event codes to `coaty/3`; they belong to separately versioned Axoloty extension profiles.

## G2 trace contract

**Status: Complete for the package boundary, bounded state, shared processing,
and G4 runtime integration.**

The fixture-backed corpus and JSON contract owned by
`AxolotyProtocolTraceTestSupport`, with its tests in
[`Tests/AxolotyTests/ProtocolTrace/`](../../Tests/AxolotyTests/ProtocolTrace/), record deterministic prior
state, capabilities, finite limits, inputs, normalized actions, and structured
rejections for every Coaty Core family. The host and static replay adapters are
test implementations over the same contract. The host adapter drives
``AxolotyRuntime`` through a test transport with typed publish, request, and
response operations; the static adapter drives ``ProtocolProcessor`` and
``StaticRuntimeESP32C6`` directly. Both reach the shared processor and compare
normalized observations.
`AxolotyProtocol` owns the fixed-inline processor seam, caller-owned action
sinks, generation-protected subscription/handler tables, binding-supplied
route classification, and shared inbound/outbound processing.
`AxolotyWire` owns no protocol state.

## Portable package boundary

**Status: Complete for #638, #639, #640, #641, and the G4 runtime integration
in #632.**

`Packages/AxolotyProtocol` is independently host-buildable and is compiled for
Embedded Swift by the sibling `phynics/axoloty-embedded` firmware; this
repository proves that boundary with the hardware-free Core Embedded Swift
gate. The target depends only on `AxolotyWire` and `AxolotyObjectModel`; Foundation, MQTT/NIO, logging, ErrorKit,
actors, controllers, lifecycle, and host object hierarchy are prohibited.
The package remains a foundation rather than a transport API: its processor is
the single semantic engine used by both ``AxolotyRuntime`` and
``AxolotyStaticRuntime``. Actor scheduling, MQTT ownership, and stream delivery
remain in the host runtime; synchronous transport integration remains in the
static runtime.

## Object filters

**Status: Complete for the portable G3 path and the G4 runtime migration.**

Coaty `objectFilter` values decode into the bounded `ObjectPredicate` AST in
`AxolotyObjectModel`. That implementation owns all 15 Coaty operators,
canonical encode/decode, exact decimal comparison, Unicode-scalar string
ordering, LIKE matching, and local evaluation. `AxolotyProtocol` owns the
profile adapter and maps absent filters to match-all. The adapter does not
reinterpret `objectTypes` or `coreTypes` as predicates, and the new portable
path does not call the inherited host matcher. Predicate storage and failure
are bounded and atomic.

The operators differ from the CoatyJS `ObjectMatcher` in these cases:

- Axoloty does not convert types. An ordering operator, `between` or
  `notBetween` matches only if the value and the operands are all numbers or all
  strings.
- `contains` finds no match if the value is an object and the operand is `null`.
  CoatyJS throws an error.
- A path in dot notation with an empty segment is refused. Use an array.

`contains` and `notContains` otherwise give the results of CoatyJS. On an array,
each operand element must be contained in some element, on all levels. On an
object, each operand property must be contained in the same property. A string
must be equal: use `like` to look for a part of a string. An operand that is not
an array matches an array only at the top level, and only if it is a primitive
value that equals an element.

Filter evaluation has limits. It can read arrays of up to 512 elements and nested
objects of up to 24 properties. One `contains` test reads and compares at most
4,194,304 bytes, where each read of an array or object counts its length plus
256 bytes. Two flat arrays of 2,048 bytes always fit. If a limit leaves the
result open, neither the operator nor its negation matches.

## External IO routes

**Status: Complete for G2 semantics, the G4 transport/runtime boundary, and
typed IO endpoint registration.**

A valid inbound `IoValue` with no matching association returns `.ignored`
without a delivery or state change, just like an unassociated publication.
A profile `IoValue` matches the IO source ID and the binding's profile route
classification (`.coaty`). A second actor associated with that same source on
an external route receives values only on its exact external route. The
binding owns namespace and topic admission. A static binding must forward
external values through `receive(externalRoute:payload:nowMS:)`.

External IO routes are transport-binding-specific exact non-Coaty routes associated through Coaty IO semantics. Canonical outbound Associate objects omit `isExternalRoute`. Inbound processing accepts the optional field only when it agrees with the binding-supplied classification; unrelated routes are ignored without inventing a global grammar.

## Evidence

**Status: Complete for current G2 evidence; G6 extends the evidence for
non-divergence and release proof.**

- [`docs/wire-compatibility.md`](../wire-compatibility.md)
- [`Tests/Support/WireCompatibility/ReferenceAgents/`](../../Tests/Support/WireCompatibility/ReferenceAgents/)
- [`Tests/AxolotyTests/WireCompatibility/Fixtures/`](../../Tests/AxolotyTests/WireCompatibility/Fixtures/)
- [`Tests/AxolotyTests/ProtocolTrace/ProtocolTraceTests.swift`](../../Tests/AxolotyTests/ProtocolTrace/ProtocolTraceTests.swift)
- [`Packages/AxolotyProtocol/Tests/AxolotyProtocolTests/ProtocolProcessorTests.swift`](../../Packages/AxolotyProtocol/Tests/AxolotyProtocolTests/ProtocolProcessorTests.swift)
- [`Packages/AxolotyProtocolTraceTestSupport/`](../../Packages/AxolotyProtocolTraceTestSupport/)
- [`Packages/AxolotyObjectModel/Tests/AxolotyObjectModelTests/` directory](../../Packages/AxolotyObjectModel/Tests/AxolotyObjectModelTests/)
- [`Spikes/BoundedObjectModelEvidence/EVIDENCE.md`](../../Spikes/BoundedObjectModelEvidence/EVIDENCE.md)
- [`docs/module-policy.yml`](../module-policy.yml)
