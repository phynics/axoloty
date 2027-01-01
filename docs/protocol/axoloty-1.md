# The `axoloty/1` CBOR wire profile

Status: accepted and implemented profile under
[epic #977](https://github.com/phynics/axoloty/issues/977). The profile
decisions below are settled by
[ADR 0008](../adr/0008-axoloty-1-cbor-extension-profile.md) and
[ADR 0009](../adr/0009-zenoh-carries-only-axoloty-1.md). This document is the
profile contract for the shipped codec, routes, trace parity, and embedded
consumer surfaces.

`axoloty/1` carries the Coaty Core Profile 3 event families and object
semantics unchanged. Only the payload encoding differs: CBOR (RFC 8949)
instead of JSON. `coaty/3` stays sealed and unchanged; see
[coaty-core-3.md](./coaty-core-3.md).

## Route layout

```
axoloty/1/<namespace>/<eventType>[:<filter>]/<sourceId>[/<correlationId>]
```

The layout is identical to `coaty/3` except for the prefix. The same event
codes (`ADV`, `DAD`, `CHN`, `ASC`, `IOV`, `DSC`, `RSV`, `QRY`, `RTV`, `UPD`,
`CPL`, `CLL`, `RTN`), the same one-way/two-way correlation rule, and the same
bounds apply. ADV, UPD, CHN, CLL, and ASC require nonempty event filters,
with a double-colon object-type form on ADV and UPD. The other families
carry only the event code in that level.

### Identifiers and filters

| Family | Event level | Correlation level |
|---|---|---|
| Advertise, Update | `ADV:<coreType>` and `ADV::<objectType>`; the same with `UPD` | Update only |
| Channel | `CHN:<channel identifier>` | None |
| Call | `CLL:<operation>` | Required |
| Associate | `ASC:<IO context name>` | None |
| Deadvertise, IoValue | `DAD`, `IOV` | None |
| Discover, Resolve, Query, Retrieve, Complete, Return | `DSC`, `RSV`, `QRY`, `RTV`, `CPL`, `RTN` | Required |

A receiver rejects a one-way route that has a correlation level, and a two-way
route that has none.

`<sourceId>` and `<correlationId>` are UUIDs in their 36-byte hyphenated form. A
sender writes them in lowercase. A receiver accepts both cases, compares the 16
bytes, and rejects any other text. A response can therefore carry the
correlation ID of an uppercase request in lowercase, so a requester must not
compare the text.

### Advertise on two routes

A sender publishes an Advertise on `ADV:<coreType>`, the core route. If the
object type is not the standard one of a Coaty core type, such as
`coaty.IoSource` for `IoSource`, it publishes the same payload also on
`ADV::<objectType>`, the object-type route. A sender must not use the
object-type route alone.

A receiver handles only the message on the core route. It ignores the message on
the object-type route, also when it arrives first or alone. Such a message
delivers nothing, tracks no object and renews no lease. It is rejected as
malformed if it has no valid object with an `objectId`. The range of its lease
fields is not checked.

An observer of one object type also gets the message of the core route, because
the receiver compares the `objectType` in the payload and not the route. A
transport must therefore not subscribe to the object-type route alone. A single
colon always marks a core route, whatever name follows it.
[`coaty/3`](./coaty-core-3.md) has the same rule. Up to release 1.5.0, a receiver
on `axoloty/1` handled both messages
([#1311](https://github.com/phynics/axoloty/issues/1311)).

The route prefix is the authoritative encoding signal on every transport,
because subscriptions partition on routes and MQTT 3.1.1 has no content type.
A transport that supports encoding metadata (for example the Zenoh `Encoding`
value) labels the payload `application/cbor` as an advisory only. A receiver
must never decode based on the content-type hint alone.

Each transport binding selects exactly one profile at composition time.
Version 1 has no runtime negotiation, no dual mode, and no dynamic profile
registration. `AxolotyProtocol` and the static runtime carry no encoding
conditional.

## Checksum on Zenoh

Zenoh can deliver a message with damaged content, or on another route, after a
send had to wait for a long time
([#1291](https://github.com/phynics/axoloty/issues/1291)). Neither Zenoh nor
TCP notices it. So a sender adds a checksum of the route and the payload as the
Zenoh attachment of each publication. The payload and the route do not change.

| Bytes | Content |
|---|---|
| 0 to 3 | `AXC1` in ASCII |
| 4 to 7 | CRC-32C, most significant byte first |
| from 8 | Reserved. A sender adds nothing here. |

The CRC-32C (Castagnoli) covers the bytes of the key expression, one zero byte,
the payload, and the attachment bytes from 8 on, in this order. It is the common
form with the reflected polynomial `0x82F63B78`, the start value `0xFFFFFFFF`
and a final inversion. The ASCII text `123456789` gives `0xE3069283`.

A complete example, from the shared Zenoh
[contract fixture](../../Packages/AxolotyZenoh/Sources/AxolotyZenohContract/Resources/axoloty-zenoh-facade-v2.json):

| Part | Value |
|---|---|
| Key | `axoloty/1/contracts/CHN:sum/source` |
| Payload | `004180ff0001020304050607` |
| Attachment | `415843311bfe81f5` |

A receiver does this:

- It drops a message whose checksum does not match, and counts it.
- It accepts a message without an attachment. Peers built before this rule send
  none, and they ignore the attachment that they get.
- On a route that starts with `axoloty/1/`, it drops a message whose attachment is
  not such a checksum. The attachment of these routes is reserved.
- On another route, it accepts a foreign attachment and ignores it.

The checksum finds accidents. It does not protect against a peer that changes
messages on purpose. MQTT carries no `axoloty/1` checksum.

An attachment that is present but empty is not a checksum.

## Subscriptions on Zenoh

A receiver subscribes to `axoloty/1/<namespace>/*/*` for the one-way families and
to `axoloty/1/<namespace>/*/*/*` for the two-way families.

## Liveliness on Zenoh

A host with presence declares one Zenoh liveliness token in each session, before its
first Advertise. The key is:

```text
axoloty/1-live/<namespace>/<sourceId>/<ownerEpoch>
```

`<sourceId>` is the source UUID in lowercase. `<ownerEpoch>` is the `ownerEpoch` of
its leases, as a decimal number. The token carries no data. No event route matches
this key, because its second part is `1-live` and not `1`.

A host that watches the tokens does this:

- When a token goes away and does not come back within 2.5 seconds, it ends all
  leases with this source and epoch, as if they had expired. A refresh in this
  time does not keep the lease. Only the token does.
- It ignores tokens while its own connection is lost. After the recovery the
  leases decide ([ADR 0024](../adr/0024-zenoh-liveliness.md)).
- It ignores a token with another epoch than the leases, and a key with another form.
- It never concludes from a missing token that a host is gone. A host does not have
  to declare one, and MQTT has none.

## Deterministic encoding

Writers emit RFC 8949 §4.2.1 core deterministic encoding:

- Definite lengths only. Indefinite-length strings, arrays, and maps are
  never emitted.
- Shortest-form arguments. Every integer, string length, and container count
  uses the shortest possible head.
- Preferred simple-value form. Simple values 0–23 use the direct form; the
  one-byte extension is used only for values 24–255.
- Floating point uses the shortest lossless width of single or double.
  Half-precision is read but not emitted.
- Map keys are sorted by their deterministic encoded bytes. Text keys sort by
  length first, then bytewise.

Readers reject:

- indefinite-length items;
- non-minimal integer, length, and simple-value encodings;
- semantic tags outside the allow-list;
- a key of the root map that is not text. A nested map can have keys of other
  types, and a receiver keeps them as they are;
- duplicate map keys, on every level;
- unsorted maps whose duplicate-key check exceeds a
  [fixed work limit](../wire-compatibility.md#reader-structure-limits), which
  only frames above the default capacity can reach. All fields of a frame share
  this limit;
- container nesting beyond the compile-time bound;
- invalid UTF-8 in text strings.

Readers accept a floating-point item in any width, including one that the
writer would shorten. The profile carries only `false`, `true`, and `null` as
simple values. Every other simple value is rejected as
`cborUnsupportedSimpleValue`, including `undefined` (23) and the one-byte
extension (24–255).

## Profile decisions

### Map keys (CD-5)

`axoloty/1` uses **text keys** that match the `coaty/3` field names.
Readers compare UTF-8 key bytes directly, including literal backslashes. The
epic's size measurement shows a further reduction from a versioned
integer-key registry, but text keys keep one schema, one decoder shape, and a
readable CDDL for both profiles. A registry is deferred; adopting one later
requires a new `axoloty/2` profile, not a silent change to `axoloty/1`.

### UUID representation

Writers emit a UUID as **tag 37 followed by a 16-byte byte string**
(`#6.37(h'...')`). This is the RFC 8949 / RFC 4122 canonical form and is
smaller than the 36-byte hyphenated text form. Readers accept both the tag-37
byte string and the canonical 36-byte hyphenated text string, so a
non-conforming peer stays decodable. A tag other than 37 is rejected as
`cborUnsupportedTag`. A byte string that is not 16 bytes long, or a text
string that is not a canonical UUID, is rejected as `malformedUUID`.

### Semantic tags

The reader allow-list is:

| Tag | Meaning |
|---|---|
| 1 | Epoch-based date/time |
| 37 | UUID |

The profile writer rejects other tag numbers before emitting bytes. The
reader rejects other tags as `cborUnsupportedTag`.

## Bounds

| Bound | Value | Source |
|---|---|---|
| Route length | 256 bytes | ``WireBufferConfig.maxTopicLength`` |
| Default frame capacity | 2,048 bytes | ``WireBufferConfig.maxPayloadSize`` |
| Nesting, including the root | 32 levels | ``WireBufferConfig.maxCBORNestingDepth`` |
| Indexed root map | 24 keys | ``WireBufferConfig.maxIndexedFields`` |
| Comparison of root keys | 1,048,576 bytes; 24 keys of 3,700 bytes always fit | Fixed |
| Nested maps | No separate key count limit | Frame capacity |
| Tracked objects of a host runtime, own and peer together | 256 | `RuntimeCapacities.protocolMaximumObjects` |

The root map is level 1. Each array, map or semantic tag (1 or 37) adds
one level, including empty containers. Scalars add none. A UUID tag at
level 32 can wrap its byte string. Entering level 33 fails with
`cborNestingTooDeep`. Duplicate key checks apply at every map level.
The [JSON profile](./coaty-core-3.md#compatibility-rule) shares the
nesting and field limits.

When the object table is full, a new Advertise of a peer is delivered but not
tracked. The receiver then cannot tell a refresh from an announcement: it
delivers each one. A new local object replaces a tracked peer object. `coaty/3`
follows the same rule. A static runtime has as many object slots as its
`capacity`, and it does not report the expiry of a lease without a slot. A host
runtime keeps up to 4,096 such leases and reports their expiry. See
[Object limits](../API.md#object-limits),
[ADR 0021](../adr/0021-untracked-objects-on-axoloty-1.md) and
[ADR 0028](../adr/0028-host-keeps-leases-of-untracked-objects.md).

Frame capacity covers the encoded envelope and excludes route bytes.
[ADR 0017](../adr/0017-configurable-payload-limits.md) defines capacity per
composition. The hosted target requires separate qualification and uses
the same route grammar and wire profile.

The hot path stays allocation-free: the reader walks a borrowed buffer and
returns borrowed ``ByteSlice`` values; the writer encodes into a caller-owned
fixed buffer.

## CDDL

```cddl
; axoloty/1 core event payloads (RFC 8949 CBOR)
; Routes: axoloty/1/<namespace>/<event>/<sourceId>[/<correlationId>]

uuid = #6.37(bytes .size 16)

; Advertise / Deadvertise
advertise   = {
  "object": object,
  ? "privateData": object,
  ? "leaseMs": uint,       ; axoloty/1 presence lease, 1000..3600000
  ? "ownerEpoch": uint,    ; axoloty/1 owner incarnation, 1..2147483647
}
deadvertise = { "objectIds": [* uuid] }

; Channel
channel = {
  ? "object": object,
  ? "objects": [* object],
  ? "privateData": object,
}

; Associate / IoValue
associate = {
  "ioSourceId": uuid,
  "ioActorId": uuid,
  ? "associatingRoute": tstr,
  ? "isExternalRoute": true,
  ? "updateRate": uint,
}
; An IOV route carries the bare application value, not a map.
; The IoValue wire DTO and the golden corpus wrap that value:
ioValueEnvelope = { "payload": any }

; Discover / Resolve
discover = {
  ? "externalId": tstr,
  ? "objectId": tstr,
  ? "objectTypes": [* tstr],
  ? "coreTypes": [* tstr],
}
resolve = {
  "object": object,
  ? "relatedObjects": [* object],
  ? "privateData": object,
}

; Query / Retrieve
query = {
  ? "objectTypes": [* tstr],
  ? "coreTypes": [* tstr],
  ? "objectFilter": object,
  ? "objectJoinConditions": object / [* any],
}
retrieve = { "objects": [* object], ? "privateData": object }

; Update / Complete
update   = { "object": object }
complete = { ? "object": object, ? "privateData": object }

; Call / Return
call   = { ? "parameters": object / [* any], ? "filter": object }
return = { ? "result": any, ? "executionInfo": any, ? "error": object }

object = {
  ? "objectId": uuid,
  ? "objectType": tstr,
  ? "coreType": tstr,
  ? "name": tstr,
  * tstr => any,
}
```

The shared processor delivers an inbound Deadvertise with any `objectIds` array
of non-empty strings or UUID items, matching `coaty/3`, even when it names no
known object. It removes only peer entries owned by the frame source. Local
and peer withdrawals release rows naming an endpoint only when no other
active record with that object ID survives. The same rule applies to the old
incarnation on a presence re-announce. The processor reports each removal
against the triggering frame and deactivates external routes only for local
actors. See
[`docs/wire-compatibility.md`](../wire-compatibility.md).

A valid Associate for two foreign endpoints reaches observers without
changing route subscriptions. Only pairs with a locally advertised
`IoSource` or `IoActor` occupy association rows.

A valid inbound `IoValue` with no matching association returns `.ignored`
without a delivery or state change, just like an unassociated publication.
A profile `IoValue` matches the IO source ID and the binding's profile route
classification (`.coaty` in the shared processor). External ingress requires
an exact external route and a local IO actor. Static bindings use
`receive(externalRoute:payload:nowMS:)` for external values. The existing
[static registration restrictions](#cbor-only-consumers) still apply.

Host lifecycle Advertise, lease refresh and Deadvertise use
`RuntimeDefinition.sourceID` for both the identity and IO endpoints.
`IoValue` keeps the IO source ID. With a `RuntimeIdentity`, the host supplies
one Deadvertise will under that source with the identity UUID followed by
every lifecycle IO endpoint UUID in registration order, all encoded with
tag 37. Without identity metadata there is no will. Zenoh ignores wills.
On that binding a peer can use lease expiry for unclean loss when presence
is enabled. See [IO lifecycle ownership and migration](../wire-compatibility.md#io-lifecycle-ownership-and-migration).

An Advertise may carry the optional `leaseMs` and `ownerEpoch` presence fields.
Senders emit both together or neither; a receiver with presence on rejects a
partial pair as malformed, while the wire DTO itself carries whatever fields are
present. `leaseMs` is 1,000 to 3,600,000
and `ownerEpoch` is 1 to 2,147,483,647. A receiver with presence enabled renews
a held entry silently when the epoch matches, treats a changed epoch, or a change between leased and unleased, as a
re-announce, rejects an unleased repeat of an unleased entry as `duplicate`,
and expires a leased entry after `lastSeen + leaseMs` without a refresh. A processor with presence disabled
ignores well-formed fields (malformed presence fields are still rejected at
decode); `coaty/3` never carries them. `null` counts as an absent field, so a pair of
two `null` values is an unleased Advertise and one `null` is a partial pair. A sender
omits the fields instead. Only an Advertise starts or renews tracking. A Resolve
delivers an object but has no lease. The fields are an additive
`axoloty/1` extension ([ADR 0015](../adr/0015-axoloty-1-soft-state-presence.md)).
ADR 0015 specifies the receiver behavior. The shared processor, the host runtime,
and the static runtime implement it.

Every valid Discover reaches the responder, and the application decides which of its
objects match. A requester that sends only `objectTypes`, with complete and
case-sensitive type names, reaches every typed Axoloty responder for such a
type. The [responder rules](../API.md#object-responders) list the other
selectors.

The CDDL shows the emitted field set. Map keys are sorted by their
deterministic encoded bytes, so key order in a payload is not the order above.
An object payload keeps unknown fields and numeric lexemes, matching the
`coaty/3` object-model contract. Two field forms are deliberate and are
locked by the golden corpus:

- An object's `objectId` is a tag-37 `uuid`, but `discover.objectId` is a
  plain text UUID string, matching the pinned CoatyJS shape.
- `retrieve` encodes `objects`; the reader also accepts the legacy `object`
  field so an older peer stays decodable.

Borrowed event DTOs enforce the same top-level shapes as the owned event DTOs:
present `privateData` and `error` values are objects; collection fields are
arrays; `objectFilter` is an object; and `parameters` and
`objectJoinConditions` are objects or arrays. A present Associate optional
field with the wrong kind, including `null`, is malformed; an omitted field
still has its documented absent meaning. The Advertise `object` must be a map
with a UUID `objectId`. A non-map object, missing or malformed `objectId`, and
a non-UUID string `objectId` are rejected before protocol state changes. The
last rule is an Axoloty bounded-state divergence from CoatyJS, which accepts a
non-empty string identifier; it is recorded in [issue #1099](https://github.com/phynics/axoloty/issues/1099).

The golden corpus tests the codec and not the acceptance by a receiver. Four of its
Advertise cases (`advertise-minimal`, `-full`, `-lease` and `-refresh`) have an object
without an `objectId`, so a receiver rejects them.

See [wire-value-mapping.md](../wire-value-mapping.md) for the JSON/CBOR value
classes and the raw-field retention rules.

## Error model

CBOR decode failures reuse the structured ``WireDecodeError``. The CBOR-
specific reasons are `cborIndefiniteLength`, `cborInvalidAdditionalInfo`,
`cborNonMinimalInteger`, `cborUnexpectedMajorType`, `cborUnsupportedTag`,
`cborDuplicateMapKey`, `cborNestingTooDeep`, and
`cborUnsupportedSimpleValue`. Shared reasons such as `unexpectedEndOfInput`,
`invalidUTF8`, `integerOverflow`, and `malformedUUID` keep their meaning.

A top-level key that is not a text string is rejected as
`cborUnexpectedMajorType`. A duplicate top-level key reports the shared
`duplicateField` reason, because the top-level field index rejects it. A
duplicate key inside a nested map reports `cborDuplicateMapKey`.

## Implementation status

| Surface | State |
|---|---|
| Route prefix, profile enum, profile-scoped validation | Implemented |
| Bounded deterministic CBOR reader and writer | Implemented |
| `WireDecodable`/`WireEncodable` DTO codec seam (format-neutral, [ADR 0011](../adr/0011-codec-format-seam.md)) | Implemented |
| Raw/custom CBOR payload retention | Implemented ([wire-value-mapping.md](../wire-value-mapping.md)) |
| Facade accessors for the CBOR-only float, byte-string, and tag kinds | Implemented (consumed by `IoValueWireData`) |
| Host-generated envelopes through the profile-aware writer | Implemented ([wire-value-mapping.md](../wire-value-mapping.md)) |
| Zenoh binding on `axoloty/1` only | Implemented |
| Golden `coaty/3`/`axoloty/1` corpus with independent CBOR decode | Implemented |
| Trace-parity gate | Implemented |
| Embedded consumer contract surface | Implemented |

Every row is implemented under epic #977. `AxolotyWire` ships the CBOR
primitives and `axoloty/1` routes with RFC 8949 Appendix A conformance
vectors. The host runtime builds its generated Identity Advertise and
Deadvertise, IO endpoint Advertise, and conformance error and empty envelopes
through the same profile-aware writer; it does not copy `coaty/3` JSON bytes
into a CBOR envelope. IO endpoint metadata is the one JSON-backed input: its
re-encoder reads the stored JSON field by field and walks the fixed
first-party schema. It rejects an unknown field, a fractional number, or an
integer that does not fit `Int` exactly with `ProtocolError.malformedPayload`. The frozen golden
corpus under
`Tests/AxolotyTests/WireCompatibility/Golden` covers every event family and
DTO field-presence variant, and the wire tool independently decodes every CBOR
golden with `cbor-x`. The `wire-cbor` tier runs the golden corpus and the
host/static trace-parity replay on every pull request; `coaty/3` JSON bytes are
unchanged. See [../testing.md](../testing.md) for the tier contract. The facade
also reaches the `axoloty/1`-only float, byte-string, and tag kinds through
`WireReader.readFloat(_:)`, `WireReader.readByteString(_:)`,
`WireReader.readTag(_:)`, `WireWriter.writeFloat64(_:)`,
`WireWriter.writeByteString(_:)`, and `WireWriter.writeTag(_:)` plus their
field variants. `IoValueWireData` consumes the readers through its real
`payload` field: `floatPayload`, `byteStringPayload`, and `tagPayload` expose
the CBOR-only lexical kinds, and each view is `nil` under `coaty/3` JSON.
`OwnedIoValueWireData(cborFloat:)`, `OwnedIoValueWireData(cborByteString:)`,
and `OwnedIoValueWireData(cborTag:taggedItem:)` consume the standalone writers
to build one bare `axoloty/1` payload item. The raw `payload` remains
authoritative, so `coaty/3` bytes and field presence are unchanged and a peer's
exact `axoloty/1` float width is preserved on re-encode.

## CBOR-only consumers

A CBOR-only build omits `_JSONCore`. Its supported `StaticRuntime` surface is
Advertise, Discover, Resolve, Deadvertise, Channel, Update, and Complete.
`StaticRuntimeTests` sends these CBOR payloads through the owning action sink,
builds `axoloty/1` topics, and receives the frames on a peer runtime. It checks
lifecycle state and exact payload bytes, Discover/Resolve correlation, and
Update/Complete correlation. A wrong correlation produces no delivery.
The [shared request rules](./coaty-core-3.md#request-delivery) apply with
the `axoloty/1` prefix and CBOR payloads. Noncanonical Updates use two
correlations and both peer copies deliver. Local request echoes are ignored.
Matching Complete and Return responses keep the request open just as Resolve
and Retrieve do. An answered Call or Update gives up its slots only when a new
request needs them. Cancel other requests or expire their deadlines to release
slots.

Static IO endpoint registration requires `coaty/3`. On `axoloty/1`, even in a
build that includes `_JSONCore`, `registerIoSource`, `registerDynamicIoSource`,
`registerIoActor`, and `registerDynamicIoActor` throw
`ProtocolError(.unsupportedCapability)` before changing runtime state or
queuing an Advertise.

The hardware-free `make check-embedded-core-consumer` gate compiles and
partially links the five-module CBOR-only graph for RISC-V, then compiles it in
Embedded Swift mode for the host and executes the full Core consumer fixture.
Both artifacts are checked for `_JSONCore` symbols. RISC-V execution is not
claimed: the repository has no hardware-free runner for that target. Existing
wire goldens and the `wire-cbor` parity gate provide additional profile evidence;
`ProtocolTraceRuntimeReplay.seedObject` now uses the selected profile writer.

There are no CBOR equivalents for JSON `ObjectEnvelope` decoding,
`ObjectFieldDecoder`, `ObjectPredicate` and its contracts and matcher, or
`CoatyFilterAdapter`. Predicates and filters are absent at compile time; the
Core gate probes each absence. JSON envelope, dynamic-object, typed-object,
and field decoding paths that remain callable throw their existing typed
errors without `_JSONCore`. Selecting a JSON codec produces a failed reader
whose validation throws `WireDecodeError(.invalidValue)`;
`WireCodec.isValidBareValue(_:)` returns `false`. The Core fixture
executes these error paths, including `BoundedObject.init(envelope:fields:)`.
JSON `WireReader` initializers are absent, while borrowed message and event
entry points remain available with profile-aware decoding. The
[consumer contract](../embedded-consumer-contract.md#wire-profiles) lists the
entry points and error mappings.

`BoundedCBORObject` owns validated deterministic CBOR bytes and preserves
unknown fields and CBOR-only values. It is read-only, has no CBOR editor, and
is bounded by both its caller-selected capacities and the reader's 24-field
index. It does not provide schema-driven JSON object-model behavior.

ESP32-C6 device evidence covers Advertise, Discover, Resolve, and Channel
(the Zenoh sensor-node run in
[embedded #127](https://github.com/phynics/axoloty-embedded/issues/127)) and
Deadvertise (the earlier two-device CBOR Zenoh agent exchange). Update and
Complete have host evidence only. The
[family evidence](../embedded-consumer-contract.md#family-evidence) section
links each record and states what it does not establish.
