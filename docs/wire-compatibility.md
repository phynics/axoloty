# Wire compatibility matrix

Reference versions must be pinned before captured fixtures become normative:

- Modern Swift: current `main`
- Legacy Swift: `coatyio/coaty-swift` tag `2.4.0` at `20a97b29832758fb771ac79fd5f7ae36cff69403`
- CoatyJS: `@coaty/core@2.4.0` from tag `v2.4.0` at `4a7716815f9f775db812e7a079146e56e08570d1`
- Broker: Mosquitto from the repository's pinned Linux test image

| Capability | JS → modern | Modern → JS | Legacy → modern | Modern → legacy | Gate |
|---|---|---|---|---|---|
| Advertise | Compatible | Compatible with normalization | Compatible | Not tested (no recorded macOS run) | PR |
| Deadvertise | Compatible | Compatible with normalization | Compatible | Not tested (no recorded macOS run) | PR |
| Discover / Resolve | Compatible | Compatible with normalization | Compatible | Not tested (no recorded macOS run) | PR |
| Query / Retrieve | Compatible | Compatible with normalization (filters exercised) | Not tested | Not tested (no recorded macOS run) | PR |
| Update / Complete | Compatible | Compatible with normalization | Not tested | Not tested (no consumer scenario) | PR |
| Call / Return | Compatible | Compatible with normalization | Not tested | Not tested (no recorded macOS run) | PR |
| Channel | Compatible | Compatible with normalization | Not tested | Not tested (no recorded macOS run) | PR |
| Identity lifecycle / last will | Not tested | [IO will replay](#io-lifecycle-ownership-and-migration) | Not tested | Not tested | Live CoatyJS gate (`wire` tier) |
| Associate / IoState / IoValue | Partial | Partial | Not tested | Not tested | Live CoatyJS gate (`wire` tier) |
| Decentralized logging | Not tested | Not tested | Not tested | Not tested | No gate (not implemented) |
| SensorThings | Fixture-backed | Fixture-backed | Not tested | Not tested | G5 |
| Topics above 256 bytes | Intentional divergence: rejected by Axoloty | Intentional divergence: Axoloty does not emit | Intentional divergence: rejected by Axoloty | Intentional divergence: Axoloty does not emit | Boundary fixtures and ESP32 vectors |
| Common runtime payloads above 2,048 bytes | Intentional divergence: rejected by Axoloty | Intentional divergence: Axoloty does not emit | Intentional divergence: rejected by Axoloty | Intentional divergence: Axoloty does not emit | Boundary fixtures and ESP32 vectors |

See [migration after 1.2.0](migration/coaty-parity.md) for the five
[CoatyJS parity decisions](https://github.com/phynics/axoloty/issues/1119),
their release classification and the consumer changes to make together.

### `axoloty/1` CBOR profile

`axoloty/1` is a separate route prefix and payload encoding for the same
Coaty Core Profile 3 event families. It is not a change to `coaty/3`.
`coaty/3` remains JSON-only and byte-identical. The profile's route layout,
deterministic-encoding rules, map-key decision (text keys), field-presence
rules, and UUID representation (tag 37 byte string) are recorded in
[protocol/axoloty-1.md](./protocol/axoloty-1.md).

Every wire-format and field-presence change in epic #977 carries a regression
test and a row here:

| Change | Regression test | `coaty/3` effect |
|---|---|---|
| Bounded deterministic CBOR codec, route support, DTO seam | `WireGoldenCorpusTests`, RFC 8949 Appendix A conformance vectors, `OwnedRawCBORBoundaryTests`, `WireCodecParityTests`, `WireCodecTests` | None; the seam is format-neutral and `coaty/3` bytes are unchanged. |
| Frozen golden corpus with independent `cbor-x` decode and re-encode | `npm run verify:golden --prefix Tests/Support/WireCompatibility/tool` (`wire-golden-independent`, a required `ci` gate); `g2-wire-golden-corpus` | None; the golden `coaty/3` JSON files are fixtures, not a new shape. |
| Host/static trace parity | `WireCBORTraceParityTests` and `PresenceTraceParityTests` (`wire-cbor` tier) with per-step state, action, expiry, and rejection oracles | None; the host and static legs reach the same operations, state, expiry reports, and structured rejections for wire and presence traces. |
| CBOR map keys and semantic tags | `WireCodecTests` exercises literal backslashes, tags 1 and 37, and writer rejection outside the profile allow-list. The CBOR-only Embedded consumer checks the shared implementation. | [#1108](https://github.com/phynics/axoloty/issues/1108) makes CBOR text-key comparison bytewise and rejects unsupported tags before writing. The owned tagged value also validates the complete encoded item. |
| Zenoh carries only `axoloty/1` | `ZenohBindingTests`, `ProtocolTraceParityTests`, the `zenoh-offline`/`zenoh-live` tiers | None; MQTT keeps the sealed `coaty/3` JSON profile. |
| CBOR inspection tooling | `InspectorCBORCodecTests`, `InspectorDecodeTests`, and `AxolotyMCPDecodeTests` in `phynics/axoloty-debug` | None; the inspector and MCP decode CBOR payloads read-only and change no wire bytes. |
| Host-generated envelopes through the profile-aware writer | `RuntimeWirePayloadTests` | None; the `coaty/3` Identity Advertise, Deadvertise, and conformance bytes are unchanged, and the previous JSON-to-CBOR transcode is removed. The IO endpoint metadata re-encoder rejects an unknown field, a fractional number, and an integer that does not fit `Int` exactly with `ProtocolError.malformedPayload`. |
| Optional Advertise presence fields (`leaseMs`, `ownerEpoch`) | `WireCodecParityTests` covers decoding in both profiles and byte-identical encoding through the owned CBOR event. `WireGoldenCorpusTests` freezes `advertise-lease` and `advertise-refresh` as CBOR-only goldens with explicit JSON surrogates. `AxolotyRuntimePresenceTests` covers host refresh and expiry. | The owned JSON encoder preserves the `coaty/3` field set. The host emits these fields only for leased `axoloty/1` advertisements ([ADR 0015](./adr/0015-axoloty-1-soft-state-presence.md)). |
| Present-but-wrong-kind event fields | `WireDTOFieldKindTests`, `ProtocolProcessorFieldKindTests`, and `PresenceTraceParityTests` cover both profiles, unchanged state, borrowed/owned parity, and tag-37 shape checks. | No bytes change. Borrowed DTOs now reject wrong-kind fields instead of treating them as absent; malformed Advertise identity is rejected before state mutation. |
| Object-type Advertise filter (`ADV::<objectType>`) | `ProtocolProcessorObjectLifecycleTests`, `StaticRuntimeTests`, `PresenceTraceParityTests`, `AxolotyRuntimeEventsTests`, and `run-axoloty-advertise.sh` | [#1097](https://github.com/phynics/axoloty/issues/1097) aligns emitted Advertise topics with CoatyJS across all twelve core types and unknown core types: `ADV::<objectType>` is emitted whenever `objectType` differs from `coaty.<coreType>`, and canonical objects (including `coaty.CoatyObject`) no longer emit `ADV::`. |
| Peer Advertise delivery on `coaty/3` | `ProtocolTraceTests.capturedPeerAdvertise`, `peerAdvertiseAtCapacity`, and `WireCBORTraceParityTests` | [Decision 1A](https://github.com/phynics/axoloty/issues/1119) changes [delivery cardinality and tracking](#peer-advertise-delivery-and-tracking) without changing wire bytes. |
| Peer Advertise on two routes of `axoloty/1` | `ProtocolProcessorTests.bothAdvertiseRoutes`, `bothAdvertiseRoutesWithFullTable`, `bothAdvertiseRoutesRenewLease`, and `PresenceTraceParityTests.objectTypeObserverGetsAdvertiseOnce` | None. [#1311](https://github.com/phynics/axoloty/issues/1311) makes an `axoloty/1` receiver ignore a valid `ADV::<objectType>` copy, as on `coaty/3`. No bytes change. See [delivery and tracking](#peer-advertise-delivery-and-tracking). |

Owned raw fields retain the exact bytes of the profile that produced them and
are tagged with that profile; a cross-profile re-encode is rejected as
`WireEncodeError.profileMismatch` rather than transcoded. The value classes
and the lossy cases are recorded in
[wire-value-mapping.md](./wire-value-mapping.md). The Zenoh binding carries
only `axoloty/1` CBOR key expressions and payloads. The host/static trace-parity
gate replays one corpus through the host `coaty/3` leg and the static
`axoloty/1` leg; the Zenoh suite replays the same corpus through the MQTT
`coaty/3` binding and the Zenoh `axoloty/1` binding. Both gates are part of epic
#977. No `coaty/3` field presence or wire bytes change in this corpus.

### Reader structure limits

CoatyJS imposes neither Axoloty's 32-level nesting limit nor its 24-key
root index limit. Axoloty deliberately bounds both to keep parser storage
finite ([decision #1106](https://github.com/phynics/axoloty/issues/1106)).
Both profiles count the root as level 1, include empty containers and
exclude scalars. Each CBOR tag adds one level. Nested maps and objects
have no separate key count limit within the frame. This includes the
advertised object, the fields of an owned event and a raw field of the
writer ([#1307](https://github.com/phynics/axoloty/issues/1307)). The
roles that read the fields of an object have the limits below.

#### Limits of fields by role

The numbers are top-level fields of one object
([ADR 0023](adr/0023-field-limits-by-role.md)).

| Role | `coaty/3` | `axoloty/1` |
|---|---:|---:|
| Outer object of a message | 24 | 24 |
| Object inside a message, delivered as bytes | no limit | no limit |
| Typed value of a host, with `json()`, `encoded` or `init(encode:decode:)` | 256 | 24, no `json()` |
| Typed value of a host, with `object` | 24 | 24 |
| Object model, macros, filters, SensorThings and IO routing | 24 | 24 |
| Devices (static runtime), reading fields | 24 | 24 |

CoatyJS has no limit. A host reports a typed value above its limit as
`undecodable`, and the reason names the limit. The raw events still deliver it.

In `coaty/3`, Axoloty refuses a repeated key in the object of an Advertise, in
an object-valued field of an owned event and in a raw field of the writer. It
checks the direct keys of that object only. In `axoloty/1`, the frame reader
checks every map.

With fixed storage, this check takes time that grows with the square of the key
count, so both profiles limit its work to 16,777,216 units. For JSON, a unit is
one byte that is read again. An object of up to 64 KiB, or with up to 258 keys
in 8 MiB, does not reach the limit, unless a peer picks keys that collide in the
check. Evenly filled objects reach it at about 2,830 keys in 1 MiB and 430 keys
in 8 MiB. An Advertise above the limit is rejected as `malformedPayload`, and
`ownedEvent()` throws `payloadExceedsLimit`. A sorted CBOR map has no such limit.

The JSON reader now accepts levels 9 through 32. The CBOR reader rejects
level 33 even for an empty container and accepts more than 24 nested keys
while still rejecting duplicates. `NestingDepthTests` covers both limits.
`WireNestedObjectTests` and `ProtocolNestedPropertyTests` cover 24, 25 and 100
nested keys. `WireCBORTraceParityTests` checks host and static Channel delivery
at level 32 and rejection at 33.

### Event DTO field-kind validation

The borrowed DTOs now reject a present field whose lexical kind does not match
the owned event shape. This closes a state-corruption path where a wrong-kind
Associate route was interpreted as an omitted route and removed a live row.
Optional `privateData`, `error`, filter, parameter, and collection fields are
validated before delivery, so an accepted borrowed event also passes
`ownedEvent()` for the same profile. The exception is the
[check for repeated keys](#reader-structure-limits) in `coaty/3`: a Channel
object with a repeated key is delivered, but `ownedEvent()` refuses it.
Explicit `null` remains absent for the data fields whose existing contract
treats null as absent; Associate's optional route, external-route flag, and
update rate reject null because CoatyJS rejects it.

Advertise requires a map-valued `object` with a usable UUID `objectId` on both
profiles and on both presence paths. A non-UUID string is deliberately rejected
because Axoloty's bounded object table is keyed by `UUID16`; CoatyJS accepts a
non-empty string there, so this is an intentional acceptance divergence
recorded in [issue #1099](https://github.com/phynics/axoloty/issues/1099).
On `axoloty/1`, the skip path also verifies that tag 37 wraps exactly a
16-byte byte string. These checks tighten acceptance only; they do not alter
any emitted wire bytes.

### Bare IO value gate on `coaty/3` and `axoloty/1`

Per Owner Decision 5A in [#1119](https://github.com/phynics/axoloty/issues/1119)
and [#1105](https://github.com/phynics/axoloty/issues/1105), `coaty/3` removes
its former inbound first-byte JSON heuristic. Previously, `coaty/3` rejected
bare `IoValue` payloads starting with any of the 17 JSON-start leading bytes
(`"`, `-`, `0`–`9`, `[`, `f`, `n`, `t`, `{`) whenever the payload was not
well-formed JSON. Both `coaty/3` and `axoloty/1` now admit any nonempty bare
`IoValue` payload independently of its leading byte on profile and external
routes, so previously rejected raw binary and text payloads starting with those
17 bytes are now accepted (matching CoatyJS raw `IoActor` delivery).

Zero-length `IoValue` payloads are rejected with
`ProtocolError.Code.malformedPayload` consistently across profile routes
([#1100](https://github.com/phynics/axoloty/issues/1100) / `#1131`) and
external routes on both host and static runtimes, and on outbound `IoValue`
operations. Explicit JSON validation remains enforced at every boundary that
claims JSON: typed JSON IO actors (`JSONIoValue.decodeIoPayload`,
`DynamicIoValue.decodeIoPayload` for `.json`), outbound JSON IO encoders
(`IoJSONOutput`, `DynamicIoValue.withEncodedIoPayload` for `.json`), and JSON
wire DTOs (`OwnedIoValueWireData`, `WireWriter`).

Regression: `WireCodecTests` (`wireCodecAppliesTheProfilesBareValueGate`),
`ProtocolProcessorAssociationTests` (`coaty3RawIoValueStartBytesAndEmpty`),
`StaticTypedIoTests` (`staticRawVsJsonAndEmptyAdmission`),
`AxolotyRuntimeIoTests` (`hostRawVsJsonAndEmptyAdmission`), and
`IoValueContractTests` (`jsonOutput`).

### Deliberate divergences on `axoloty/1`

One `axoloty/1` behavior differs from the `coaty/3` JSON profile by design.
It is locked by regression tests and changes no `coaty/3` byte.

- **Zenoh `Encoding` is advisory.** The binding admits every inbound sample
  whatever its `Encoding` label and decodes it by route. A label other than
  `application/cbor` is delivered. The C façade counts it and reports it once
  as a diagnostic; the Swift binding does not expose that count
  ([#1062](https://github.com/phynics/axoloty/issues/1062)). External routes admit
  any encoding, because their payloads are application-defined and the carrier does not
  interpret them. A profile-route payload that is not valid CBOR fails as a
  structured rejection. Regression: `ZenohBindingTests`,
  `ZenohBindingReceivePumpTests`, and the `CAxolotyZenoh` contract suite.

This is the wire-visible consequence of
[ADR 0011](./adr/0011-codec-format-seam.md) alongside external IO routes:
format conditionals live behind the codec facade, while both profiles share
the same nonempty bare IO value gate.

### Update and request delivery

[Decision 2A](https://github.com/phynics/axoloty/issues/1119) and the
[request echo ruling](https://github.com/phynics/axoloty/issues/1098)
define the following behavior for the shared processor.

- Update uses the Advertise canonical-type test. A noncanonical object
  publishes on both `UPD:<coreType>` and `UPD::<objectType>` with distinct
  correlations. Missing or canonical object types use only the core topic.
- Sequences 3 and 4 of the [CoatyJS 2.4.0 capture](../Tests/AxolotyTests/WireCompatibility/Fixtures/coatyjs-2.4.0/coatyjs-update-complete.jsonl)
  carry identical payloads on different filters with different IDs.
  `ProtocolTraceTests.capturedUpdateCopies` replays both on host and static
  runtimes and checks the host responder sends a Complete for each.
- Every matching Complete and Return delivers until deadline or cancellation,
  or until a new request needs the slot of an answered Call or Update.
  The live `duplicate-reply` scenario requires both Return variants. The
  reverse Update scenario requires both CoatyJS observers and two correlated
  Completes. These live checks are separate from offline replay.
- A valid inbound Discover, Query, Update or Call from the host source ID,
  a locally advertised source or a source retained in the bounded request
  ledger is ignored. A static registry ID alone does not identify a wire
  source. This rule leaves explicit local events and peer responses intact.

See [request delivery and migration](./API.md#request-delivery-and-migration)
for capacity, selector and cancellation behavior. Both encodings share these
request transitions under [ADR 0008](./adr/0008-axoloty-1-cbor-extension-profile.md).

### Query response matching

The shared processor accepts Retrieve responses for an active Query. A
Complete on that correlation returns `correlationMismatch` and leaves the
Query active until its deadline or cancellation. The pinned CoatyJS receiver
also discards Complete on a Query. See [#1101](https://github.com/phynics/axoloty/issues/1101).

### G5 host typed IO evidence

Host typed IO uses the same bounded `ProtocolProcessor` path as static IO for
endpoint Advertise, Deadvertise, and IoValue publications. The host regression
suite covers endpoint normalization and catalogue-capacity rollback; the
required live CoatyJS capture/verifier remains the merge gate for the new
transport path. This slice intentionally adds the optional externalRoute
field to a source Advertise when a validated external MQTT route is configured;
route-less sources retain the prior field omission. The field-presence change is
covered by the host Advertise regression and is not used by static registration.

### G4 embedded Advertise topic normalization

Host and static publishers use `ADV:<coreType>` for the core filter.
For a noncanonical object type they also publish `ADV::<objectType>`.
For example, a `CoatyObject` of type `com.example.Device` produces
`ADV:CoatyObject` and `ADV::com.example.Device`. A single colon denotes
a core filter. Older fixtures that used a single colon for an object type
need updating. `PresenceTraceParityTests.hostAndStaticPublishIdenticalAdvertiseTopics`
checks both publishers against the [pinned capture's filter convention](#peer-advertise-delivery-and-tracking).
Firmware smoke vectors belong to `phynics/axoloty-embedded`.

### Host lifecycle publications through the shared processor

Host startup, reconnect, and graceful shutdown now construct Identity
Advertise and Deadvertise operations at the runtime boundary and route them
through `ProtocolProcessor.processOutbound`. The MQTT binding only selects the
normalized topic and publishes the owned action. This preserves the canonical
Coaty/3 Deadvertise envelope (`{"objectIds":["..."]}`) and keeps lifecycle
state updates on the same bounded processor path as application publications.

### IO lifecycle ownership and migration

[Decision 3A](https://github.com/phynics/axoloty/issues/1119) and the
[identity and migration decisions](https://github.com/phynics/axoloty/issues/1103)
align host lifecycle topics with CoatyJS 2.4.0. The runtime owns the
identity, IO sources and IO actors under one `RuntimeDefinition.sourceID`.
Use that ID in Advertise and Deadvertise topic filters and read the endpoint
ID from `object.objectId` or `objectIds`. Keep using the IO source endpoint
ID for `IoValue` and the endpoint IDs for Associate.

With `RuntimeIdentity`, the host supplies a single Deadvertise will naming
the identity followed by every registered IO endpoint. This excludes
application-managed objects. Startup checks the complete will against the
configured payload bound before connecting. The default 2,048-byte JSON
frame fits 52 UUIDs, leaving room for 51 endpoints alongside the identity.
The host rejects a larger will without sending a partial list. Graceful
stop withdraws endpoints individually before the identity.

`RuntimeBuilder(sourceID:namespace:)` still supports IO without identity
metadata. It uses the configured source and supplies no will. Broker cleanup
after an unclean disconnect requires both an identity and a will-capable
binding. A peer removes tracked objects owned by the will source and releases
the associations naming them, subject to the [tracking limits](#peer-advertise-delivery-and-tracking).

Static `coaty/3` registration and replay use `registryID` as the Advertise
source. Set it to the owner's source ID and use the same source for explicit
Deadvertise. The static runtime owns no transport will. Firmware integration
remains in `phynics/axoloty-embedded`. Static typed IO on `axoloty/1` still
rejects registration with `unsupportedCapability`.

During a rolling upgrade, older publishers still use endpoint sources.
A new identity-sourced will cannot withdraw those older records. Reconnect
receivers or reset their transport state to clear them. Axoloty sends no
dual-source withdrawals.

`AxolotyRuntimeIoTests` checks the [replay frames](../Tests/AxolotyTests/WireCompatibility/Fixtures/axoloty-io-lifecycle.json)
against host startup and the exact will supplied to transport. It also
replays those frames on host and static receivers and checks both association
roles. Run `make test-tier TIER=wire NODE=wire-capture-reverse-advertise`
for the [CoatyJS observer](../Tests/Support/WireCompatibility/Reverse/replay-io-will.js).
MQTT.js replays the publisher and drops its connection without DISCONNECT.
Mosquitto sends the will. The observer tracks three objects at startup,
none after the will and three again after restart. This tests a real broker
and observer with a replayed publisher.

### Peer Advertise delivery and tracking

[Decision 1A](https://github.com/phynics/axoloty/issues/1119) resolves
[#1096](https://github.com/phynics/axoloty/issues/1096). Like CoatyJS 2.4.0,
Axoloty delivers repeated peer advertisements, including renamed objects
and restarts. The [offline CoatyJS capture](../Tests/AxolotyTests/WireCompatibility/Fixtures/coatyjs-2.4.0/coatyjs-advertise.jsonl)
shows the same object on `ADV:CoatyObject` (sequence 2) and
`ADV::com.coaty.test.WireFixture` (sequence 3). Axoloty deliberately
delivers one event per core publication. Object-type subscribers match
the payload on that event. A valid double-colon copy returns `ignored`
even when it arrives first or alone. There is no time window or payload
comparison. A core-topic echo for a local `(source, objectId)` remains
`duplicate` and leaves the local record intact.

The host tracks up to 256 objects by default. The static tiny and ESP32-C6
presets track 1 and 16 respectively. Repeats refresh a tracked peer's role
in place. When full, the table skips new peers until a later Advertise finds
space. A local publication can reclaim the first peer slot in table order.
An all-local table still rejects a new local registration. Payload and action
sink limits still apply atomically.

An Advertise delivery guarantees no IO association. The association table
has its own bound. Skipping or displacing a peer neither creates nor releases
rows. A Deadvertise still delivers, but only a tracked object removed by its
owner triggers endpoint cleanup. Rows for an untracked endpoint can persist
until explicit disassociation or transport reset.

The rule for the double-colon copy applies to `axoloty/1` too
([#1311](https://github.com/phynics/axoloty/issues/1311)): the copy delivers
nothing and renews no lease. Every Axoloty release that sends the copy sends the
core topic first. Up to 1.5.0, a receiver handled the copy as a repeat. An
object that it could not track was then delivered twice.

The rule for repeats on the core topic applies only to `coaty/3`. [ADR 0015](./adr/0015-axoloty-1-soft-state-presence.md)
still governs them on `axoloty/1`. With presence off, repeats remain duplicates.
With presence enabled, unleased repeats remain duplicates, same-epoch
renewals are silent, and a changed epoch re-announces.

### Inbound Deadvertise delivery matches CoatyJS

Pinned CoatyJS 2.4.0 keeps no object table. It delivers any inbound
Deadvertise whose `objectIds` passes `DeadvertiseEventData._hasValidParameters`
(`src/com/deadvertise.ts` lines 57-60): `CoreTypes.isStringArray(objectIds)`
(`src/model/types.ts` line 107, an array whose every element is a non-empty
string) and `length > 0` for each element. Nothing else decides delivery
(`CommunicationManager._createEventInstance`, `src/com/communication-manager.ts`
line 1208). An empty array, an identifier no peer advertised, and a string that
is not a UUID are all well-formed. A missing field, a non-array, an empty
string, and a non-string element throw `TypeError`, and the manager logs and
drops the event.

`ProtocolProcessor` now does the same for an inbound Deadvertise on both
profiles. Before this change it also required either a table match or the
source's own identity in `objectIds` (#1068), so a consumer that joined after a
peer advertised could miss a peer's departure or a broker last will naming
other ids. The earlier rule was a captured discrepancy and is removed.

- A well-formed inbound Deadvertise is delivered even when it matches nothing.
  It creates nothing and removes only matching peer records for the frame
  source. Naming a local record on its own source leaves that record and its
  IO associations intact.
- A malformed `objectIds` (missing, not an array, an empty string, a
  non-string element) is still rejected.
- A local Deadvertise stays strict: an array of UUIDs naming at least one
  announced local object. A local deadvertise of an object never announced is
  still rejected.
- On `axoloty/1` an element is a non-empty text string or a tag-37 UUID item.

No wire bytes change. The late-join Deadvertise tests in
`ProtocolProcessorTests` and `AxolotyRuntimeTests` cover delivery.
`WireCBORTraceParityTests` compares host and static behavior in
`lateJoinIdentityDeadvertiseParity` and `localDeadvertiseParity`.

### IO association scope and routing

The [routing decision](https://github.com/phynics/axoloty/issues/1104)
applies to both profiles without changing wire bytes. Profile values match
the IO source ID and the profile route class. External values match an exact
route and a local actor. A valid unmatched value returns `.ignored` without a
family-level delivery. Observe Associate events to see foreign pairs. Only a
locally advertised source or actor gives the pair a slot in the bounded table.

Static bindings that relied on profile traffic reaching an external actor
must pass the external route and bytes to
`receive(externalRoute:payload:nowMS:)`. Use the association classifier for
both calls. Namespace admission remains the binding's responsibility.

The [offline comparison](../Tests/Support/WireCompatibility/IO/replay-raw-routes.js)
uses the pinned CoatyJS 2.4.0 manager with a test binding. It associates
one source with a local actor on its profile route, another on `external/a`
and a foreign actor on `external/b`. The manager requests raw subscriptions
for the two local actors. Each receives only its own route's bytes for all
17 JSON-looking prefixes followed by NUL and invalid UTF-8. Neither the
foreign route nor an unmatched route delivers. `mixedIoRoutes` checks the
same byte vectors, actions and state on host and static runtimes in both
profiles. `foreignAssociationStorage` exercises the 16-row bound and
`inboundProfileAdmission` checks unmatched values and validation order.
These checks cover processor dispatch independently of live broker tests.

### Associate update rate on 32-bit targets

The processor accepts `updateRate` from 0 through 4,294,967,295 milliseconds
on both `coaty/3` JSON and `axoloty/1` CBOR. Negative integers and values above
that range cause `malformedPayload` without a state change. The wire key
remains `updateRate`.

**Upgrading a 32-bit receiver can change routing.** Earlier builds
[rejected the entire Associate](https://github.com/phynics/axoloty/issues/1385#issuecomment-8217971082)
above 2,147,483,647 ms. A valid message in the upper half of the range now
reaches observers and can activate a route for a local endpoint. Keep rates
at or below 2,147,483,647 ms until all 32-bit receivers have upgraded.

Read `updateRateMS` on the borrowed or owned Associate and pass
`updateRateMS:` when constructing an `OwnedAssociateWireData`. The legacy
`updateRate: Int?` still returns every value that fits. On a 32-bit receiver
it returns `nil` for a larger interval, so copying that property alone would
omit the rate. Converting a borrowed event with `owned(profile:)` preserves it.

At the wire layer a native integer outside the protocol range can still
appear in `updateRate` with `updateRateMS == nil`. Only a missing field has
both properties set to `nil`. The processor rejects an out-of-range value
before changing any association.

### G2 external-route semantics

The binding-owned external-route fixture is exactly
`external/wire-compat-v1/io-external-1`. The positive CoatyJS Associate payload
does **not** serialize `isExternalRoute`; its classification is supplied as
trace/binding metadata. G2 offline coverage records all of the following as
shared-processor evidence:

- omitted `isExternalRoute` is accepted;
- an explicit value is accepted only when it agrees with the binding
  classifier;
- a contradictory value is rejected without state mutation; and
- an unrelated route is ignored.

The fixed-inline processor and both host/static trace adapters have unit
coverage for these semantics. Live cross-implementation IO evidence remains
governed by the existing IO runners and is a separate transport/runtime gate.

Allowed results are `Compatible`, `Compatible with normalization`, `Partial`, `Fixture-backed`, `Intentional divergence`, `Unsupported`, and `Not tested`. Any intentional divergence requires a linked decision and fixture update.

### Profile event filters

Both profiles require nonempty filters for ADV, UPD, CHN, CLL, and ASC, as
the pinned CoatyJS grammar does. ADV and UPD also accept the double-colon
object-type form. Other families reject filter suffixes. Trailing separators
are rejected. Outbound Advertise and Update filters come from decoded object
fields. Reserved topic characters are rejected before publication or state
mutation. Use the named Call and Associate operations to supply an operation
name or IO context. See [#1102](https://github.com/phynics/axoloty/issues/1102).

### Decision: Axoloty 256-byte topic ceiling

MQTT and Coaty do not define Axoloty's 256-byte topic limit. Axoloty adds the
limit so host and embedded routing use the same finite storage. The limit fits
an application route with three UUIDs and routing labels. It also fits the
largest generated Coaty Core 3 topic when the runtime namespace contains at
most 64 UTF-8 bytes. A generated topic with the 64-byte namespace, the
128-byte object-type filter, and a source UUID occupies 243 bytes.

Axoloty accepts topics of at most 256 bytes and rejects longer inbound topics
before protocol-state mutation. Axoloty does not emit longer topics. A peer
that requires a topic above 256 bytes is not wire-compatible with Axoloty for
that route. Coaty Core 3 retains its sealed topic grammar. Application routes
that carry three UUIDs remain external IO routes, not Coaty Core 3 topics.

`ExternalIoRoute` is carrier-neutral: it accepts bounded UTF-8 routes with no
control scalars or empty slash-separated segments. Advertised external IO
routes must also be directly representable as bounded JSON string content:
control characters, quotation marks, and backslashes are rejected instead of
consuming a larger escaped metadata buffer. The route is stored as encoded
IoSource `externalRoute` content, so a raw backslash would be advertised as a
JSON escape. For example, `escape/\u0041` would be advertised verbatim and
decoded by a peer as `escape/A`, while the carrier used the literal key. This
rule applies to every carrier and is narrower than MQTT's complete topic
character set. Carrier-specific rules apply when an adapter uses the route.
`MQTTBinding` also excludes the MQTT wildcards `+` and `#`, Unicode
noncharacters, and `$share/` filters. `ZenohBinding` excludes the reserved
characters `*`, `$`, `?` and `#`, and also `+`. Each binding ignores an Associate
whose route it excludes, or rejects it when `isExternalRoute` is `true`. These
restrictions do not change Coaty's sealed topic grammar or the wire shape of
protocol messages; they determine which external routes a carrier can use.
This boundary was established for Zenoh in [#799](https://github.com/phynics/axoloty/issues/799).

The exact-limit and one-over-limit tests cover 256-byte acceptance and
257-byte rejection on the host and physical ESP32 path. Static action batches
retain unique topic and route bytes in one shared 2 KiB arena. Repeated fan-out
routes occupy the arena once instead of once per action slot.

### Decision: Axoloty 2 KiB payload ceiling

Coaty and the pinned CoatyJS reference implementation define no 2,048-byte
event-payload limit. The common composition uses that limit for the complete
encoded payload, excluding the route. Static runtimes and default host
bindings reject larger frames. A [hosted configuration](API.md#hosted-frame-admission)
with `MQTTBindingConfiguration(maximumPayloadBytes:base:)` opts into encoded
payloads up to 8 MiB while retaining the 2,048-byte default. Axoloty does not
fragment or reassemble oversized messages.

The [portable codec and processor](API.md#configuring-a-portable-frame-bound)
can share a different finite bound. Oversized frames fail before protocol
state changes or actions. Changing the bound preserves field presence,
route grammar and structural limits.

The exact-limit and one-over-limit fixtures verify the current bound in
[WireBoundsTests.swift](../Packages/AxolotyWire/Tests/AxolotyWireTests/WireBoundsTests.swift),
the shared protocol action-sink tests, and the physical ESP32 vectors now
owned by `phynics/axoloty-embedded`. Static runtimes may choose a smaller
compile-time capacity, which narrows compatibility further for that firmware.

[ADR 0017](adr/0017-configurable-payload-limits.md) preserves the 2 KiB
default. Larger hosted frames require separate qualification for each
transport and deployment. The wire grammar stays unchanged.

As of issue #397, both shipping host directions use AxolotyWire event codecs:
ingress owns `BorrowedWireEvent` before async delivery, and publication uses
`OwnedWireEvent.encode(to:)`. Host-only registration, core fallback, unknown
types, and custom-field hydration remain in Axoloty and do not extend the
AxolotyWire dependency boundary. This is an ownership change only; it adds no
intentional wire divergence and preserves the Call/Return shapes above.

`Modern → JS` for the seven core capabilities is backed by `Tests/Support/WireCompatibility/Reverse/`: Axoloty produces (or, for request/reply pairs, requests) against the pinned CoatyJS 2.4.0 reference agent. Axoloty publishes every non-canonical Advertise (where `objectType` differs from the canonical `coaty.<coreType>` of the twelve CoatyJS core types, including unknown core types) on both `ADV:<coreType>` and `ADV::<objectType>`, and omits `ADV::<objectType>` for canonical objects (so `ADV::coaty.CoatyObject` is not emitted), matching CoatyJS 2.4.0; `coatyjs-advertise-consumer.js` exercises `observeAdvertiseWithObjectType` for both `CoatyObject` and `IoSource`. The reverse Update consumer subscribes with both `observeUpdateWithCoreType` and `observeUpdateWithObjectType` and replies on each correlation. For the four request/reply pairs (Discover/Resolve, Query/Retrieve, Update/Complete, Call/Return) the assertion lives in the Swift test itself, decoding CoatyJS's response and checking its fields with `#expect`. For the two one-way events in the core runner (Deadvertise, Channel), `AxolotyCoreProducerTests.swift` only publishes; the decoded-semantics check instead happens in `run-axoloty-core.sh`, which greps the CoatyJS consumer process's log for its `"state":"ack"` line, itself only emitted after the consumer's own field-level match succeeds. Either way, delivery alone is never treated as sufficient. It is marked "with normalization" because dynamic identifiers and timestamps are normalized before comparison.

Query/Retrieve additionally exercises `objectFilter` (#119): the `query-retrieve` scenario publishes an `Equals` filter on `name` that matches the fixture, and pinned CoatyJS 2.4.0 evaluates it via `event.data.matchesObject`. A negative filter (`query-retrieve-filter-negative`) asserts no Retrieve arrives. Operand-type coverage (`query-retrieve-filter-operands`) tests int, double, bool, and null operands — all non-matching, proving the reference implementation parses these types without error. Number-typing preservation (e.g. `42` staying `Int`, not `42.0`) is **not** covered by this scenario: JavaScript numbers are all doubles, so CoatyJS's `matchesObject` happily matches `42.0` against `42`. That gap is covered separately by #112's characterization tests.

The live scenarios do not cover `contains` and `notContains`. `ObjectPredicateContainmentTests` compares the portable matcher with a table of results from `ObjectMatcher` in `@coaty/core` 2.4.0.

> **Known CoatyJS 2.4.0 defect:** `QueryEventData.matchesObject` in `@coaty/core@2.4.0` uses `||` instead of `&&` between type matching and filter matching (`object-matcher.js:matchesFilter`). When `_coreTypes` is undefined (the common case where only `objectTypes` is set), the first clause short-circuits to `true` and the `objectFilter` is never evaluated. The `query-retrieve-filter-negative` and `query-retrieve-filter-operands` scenarios bypass `matchesObject` and call `ObjectMatcher.matchesFilter` directly, so the filter is actually checked. The positive `query-retrieve` scenario still uses `matchesObject` because it only asserts a match (which the bug does not affect).

`JS → modern` is backed by live cross-implementation scenarios in `Tests/Support/WireCompatibility/Reverse/`: `run-coatyjs-to-axoloty-advertise.sh` covers Advertise, and `run-coatyjs-to-axoloty-core.sh` runs Deadvertise and Channel by default and supports Discover/Resolve, Query/Retrieve, Update/Complete, and Call/Return when `WIRE_SCENARIOS` names them. Each starts pinned CoatyJS 2.4.0 and Axoloty in an isolated broker network, gates publication on a file written after Axoloty acquires its MQTT subscription, and asserts decoded semantic fields in Swift Testing. For request/response capabilities, Axoloty validates the request and publishes the correlated response while the CoatyJS requester validates the response. These scenarios were run end-to-end with Podman on Linux; no Python capture or verification script is involved.

Identity lifecycle / last will has nine executable live scenarios of eleven, evidenced by `Tests/Support/WireCompatibility/Lifecycle/Live/run-lifecycle-matrix.sh`. Three (`unexpected-disconnect-last-will`, `qos-0`, `graceful-deadvertise`) have both subject and observer as CoatyJS reference agents, so they are not cross-implementation evidence for either directional column. Six have **Axoloty as the genuine live subject**: `duplicate-reply` and `late-reply` (Axoloty as Call/Return initiator against pinned CoatyJS 2.4.0 as a deliberately misbehaving responder, via `run-lifecycle-call-return.sh`), and the four network-failure scenarios `offline-queueing`, `reconnect-resubscribe`, `broker-restart`, and `clean-session` (via `run-lifecycle-network.sh`, which severs and restores the subject's broker connectivity through a controllable TCP proxy — or really stops and restarts Mosquitto — and proves post-reconnect re-subscription by having Axoloty decode an Advertise probe published by pinned CoatyJS 2.4.0 only after the reconnect; `clean-session` additionally verifies proxy-decoded CONNACK `sessionPresent=false` handshakes). The runners cross-reference an independent MQTT capture with the timestamped Axoloty application log. Getting `broker-restart` to pass exposed and fixed a real defect: `MQTTNIOClient`'s failed connect attempts never rescheduled auto-reconnect (only established-then-closed connections fire mqtt-nio's close listener), so one refused attempt against a not-yet-listening broker permanently ended reconnection. See `Tests/Support/WireCompatibility/Lifecycle/Live/README.md` for the full disposition of every catalog scenario. `qos-1`/`qos-2` remain `unsupported` for a separate, verified reason: pinned `@coaty/core@2.4.0` hardcodes QoS 0 for every publish regardless of configuration. Legacy CoatySwift 2.4.0 is not a live lifecycle subject, by decision (#30): its macOS runner publishes one scenario and exits, its CocoaMQTT client does not reconnect deterministically, and a divergence in the unmaintained 2.4.0 release could only be recorded, not fixed.

`Legacy → modern` for Advertise, Deadvertise, and Discover/Resolve is backed by real, provenance-bound CoatySwift 2.4.0 captures generated on a macOS host (`Tests/AxolotyTests/WireCompatibility/Fixtures/coatyswift-2.4.0/*.jsonl` plus their `*.manifest.json`) and decoded by `WireCaptureContractTests.swift`, which asserts the decoded Swift event's semantic fields, not only that the capture parses. Generating these captures required two fixes to the previously unexercised macOS runner (`Tests/Support/WireCompatibility/Legacy/macOS-runner/`), documented in that directory's README: pinned CoatySwift 2.4.0's CocoaMQTT client dispatches socket callbacks on the main queue, so the runner's blocking `Thread.sleep`/`DispatchSemaphore.wait` calls starved that queue and silently dropped every publication; and the Discover/Resolve requester and responder identities produced an identical truncated MQTT ClientID, so the broker repeatedly disconnected one side. `Modern → legacy` (Axoloty producing for a legacy CoatySwift consumer) remains `Not tested`: the macOS runner has consumer and responder scenarios, but no Axoloty producer drives them.

Reference-agent pins, build instructions, and the documented legacy Swift
platform constraint live in `Tests/Support/WireCompatibility/ReferenceAgents/README.md`.

The ESP32-C6 embedded-to-embedded Phase 4 slice uses production AxolotyWire,
fixed-capacity topic and payload buffers, and the ESP-IDF MQTT client against a
real broker. The static device agent validates checksummed serial evidence for
Advertise, correlated Discover/Resolve, graceful Deadvertise, and disconnect,
plus the failure-mode contract added in #325: a single bounded outstanding
Discover request, a deterministic 5-second Resolve timeout polled by the C
wait loop, wrong-correlation Resolve rejection, and duplicate-Resolve
rejection. Byte-exact device vectors lock the generated Advertise, Deadvertise,
Discover, and Resolve topics and payloads against the
`coaty/<version>/<namespace>/<eventType>[:<filter>|::<objectTypeFilter>]/<sourceId>[/<correlationId>]`
contract. Physical evidence was captured under #326 and is recorded under
`.testing/embedded/`; it does not change the JS/modern columns above, which
require separate pinned CoatyJS directions. The firmware, its device commands,
and its evidence now live in `phynics/axoloty-embedded`; the commands below are
retained as the historical capture record. The host side of
`embedded-host-test` moved there as `EmbeddedHostPeer`.

**Captured physical evidence (#326):**

- `make embedded-agent-test` — two ESP32-C6 devices (A↔B): 10/10 exchange
  checks passed on both devices (WiFi, IP, MQTT connect, subscribe, reconnect,
  Advertise, Discover, Resolve, Deadvertise, disconnect). Zero hot-path
  allocations. Artifacts: `agent-a-result.json`, `agent-b-result.json`.
- `make embedded-swift-test` — on-device vector corpus: 313/313 tests passed
  including the #325 lifecycle vectors (bounded Discover, timeout, duplicate
  rejection, callback-boundary state, byte-exact topic/payload fixtures). Zero
  hot-path allocations. Artifacts: `vector-swift-smoke-result.json`.
- `make embedded-host-test` — host Axoloty ↔ ESP32-C6 (role A): Swift
  `EmbeddedHostInteroperabilityTests` passed (host discovers embedded Advertise,
  publishes Discover, receives Resolve, observes Deadvertise). Device serial:
  10/10 exchange checks passed. Artifacts: `embedded-host-a-result.json`.
- `make embedded-coatyjs-test` (role A) — pinned `@coaty/core@2.4.0` requester
  → embedded responder: CoatyJS published Discover, received Resolve with
  correct correlation ID and object ID. Device: 10/10 checks passed.
  Artifacts: `coatyjs-a-result.json`.
- `make embedded-coatyjs-test` (role B) — embedded requester → pinned
  `@coaty/core@2.4.0` responder: CoatyJS published Resolve and Deadvertise in
  response to the embedded Discover. Device: 10/10 checks passed.
  Artifacts: `coatyjs-b-result.json`.
- `make embedded-last-will-test` — forced-reset last-will: observer saw
  device Advertise, then broker-issued Deadvertise after forced reset. Device:
  8/8 exchange checks passed (no Discover/Resolve in this scenario).
  Artifacts: `embedded-last-will-result.json`, `embedded-last-will-observer.jsonl`.
- `make check-budget-manifest` — budget manifest validation passed.
- `make embedded-broker-restart-test` — managed broker restart/reconnect:
  device connected, broker was killed and restarted, device reconnected and
  received Advertise/Resolve/Deadvertise from the responder. 11/11 exchange
  checks passed (including `exchange:brokerReconnect`). Zero hot-path
  allocations. Artifacts: `embedded-broker-restart-result.json`,
  `embedded-broker-restart-serial.log`.

The Phase 4 embedded↔CoatyJS harness is implemented by
`make embedded-coatyjs-test`. It runs one pinned `@coaty/core@2.4.0` runner
per physical direction: CoatyJS requests the fixed embedded A exchange, or
CoatyJS advertises/responds to embedded B. The matching host Axoloty harness
is `make embedded-host-test`, with role A covering host Discover → embedded
Resolve and role B covering host Advertise → embedded Discover → host Resolve
→ host Deadvertise. `make embedded-last-will-test` distinguishes a
broker-issued Deadvertise after a forced device reset from the graceful path,
while `make embedded-broker-restart-test` requires a received message after
automatic reconnect and wildcard resubscription. All harnesses passed with
reviewed physical evidence under `.testing/embedded/`.

`Associate / IoState / IoValue` is backed by `Tests/AxolotyLiveWireTests/IO/`
(T-021). Generic Associate and IoValue wire families remain owned by
`AxolotyProtocol` and `AxolotyWire`; the current live subjects use
`AxolotyRuntime` and bounded peer acknowledgements. The matrix stays `Partial`
until the forced live gate is rerun with current evidence. The optional
`AxolotyIoRouting` product now provides the bounded host-side Basic IO routing
policy; `IoState` remains an internal API, not a wire publication. Raw
`IoValue` bytes and external routes have no live CoatyJS capture. Legacy
CoatySwift is not a live IO subject, by decision (#31): its macOS runner cannot
host the long-lived router and source that IO routing needs. JS integer
IoValues exceeding 2^53 lose precision through CoatyJS's float64
(`Int64.max` round-trips as `9223372036854776000`); Axoloty preserves Int64
exactly.

`SensorThings` is an optional G5 product. Its bounded schema models, source,
fixed-Sensor observation, and Thing-driven Sensor-registry workflows use the
standard Coaty Advertise, Discover/Resolve, Query/Retrieve, Deadvertise, and
Channel event paths. The registry's Sensor-ID Channel is a semantic event
identifier; no raw MQTT topic is exposed. No compatible CoatyJS SensorThings
package is available, so this row records fixture-backed wire evidence rather
than fabricating live SensorThings interoperability claims. The 0.7 registry
change is therefore classified as fixture-backed until a compatible reference
agent is available; no `coaty/3` profile change is intended.

## CI enforcement of live wire evidence

Protocol-affecting changes must record live CoatyJS wire compatibility evidence
or carry a reviewed exemption before merge, enforced by the repository's
required `Live CoatyJS compatibility gate` check (issue #457).

**Protocol-affecting paths** (authoritative list in
`Tests/Support/wire/classify-wire-change.mjs`, `PROTOCOL_AFFECTING`):

- `Packages/AxolotyWire/**` — AxolotyWire codec, routing, and package-owned tests.
- `Source/**` — host runtime, lifecycle payloads, and route construction.
- `Tests/AxolotyTests/WireCompatibility/**` — offline Swift wire tests and committed fixtures.
- `Tests/AxolotyLiveWireTests/**` — live Swift subjects, compiled separately and gated by the live environment.
- `Tests/Support/WireCompatibility/**` — live scenarios, reference agents,
  capture/verifier tooling, and other wire test infrastructure (Markdown
  stays on the fast path).
- `Package.swift` and `Package.resolved` — package manifest and resolved
  dependency graph.

The `Source/Axoloty.docc/**` documentation tree, and changes to test
orchestration (`Makefile`, `Tests/Support/test-tiers.json`, `Tools/`,
`.github/`), do not change the bytes that flow across a wire and stay on the
fast path.

The list does not include `Packages/AxolotyProtocol`, `Packages/AxolotyMQTT`,
`Packages/AxolotyObjectModel`, `Packages/AxolotyStaticRuntime`,
`Packages/AxolotyIoRouting`, or `Packages/AxolotySensorThings`. For a
protocol-facing change in those packages, run `make test-tier TIER=wire`.

**Gate behavior.** The `Live CoatyJS compatibility gate` job always runs (it is
a reliable required status check). When a change set contains a
protocol-affecting path, the gate runs the containerized live CoatyJS capture
and its verifier (`make test-tier TIER=wire`) and requires the resulting captures and
manifest. When no protocol-affecting path changed, the gate fast-paths to a
pass without the expensive capture.

**Exemption mechanism.** Add the `live-wire-exemption` label to a
protocol-affecting PR together with a recorded rationale and expiry in the PR
description (typically an issue or decision reference). The label waives only
the live capture; it is never treated as a protocol-affecting pass, so the
`protocol=/exempt=` disposition is recorded in the workflow summary. Exemptions
are visible, dated, and expire with their linked decision. Example exemption,
used only when matching the reference agent is impossible or more harmful than
breaking compatibility (see AGENTS.md "Wire compatibility"):
`live-wire-exemption` + PR description citing the recorded decision and expiry.
