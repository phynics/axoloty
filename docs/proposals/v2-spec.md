# Axoloty v2 specification

**Draft of 2 January 2027. Nobody adopted it.** It joins two sources: the
council draft of the same day, and the decisions that the owner made
afterwards. The [v2 goals](./axoloty-v2.md) say what v2 must achieve. This
document says how. v2 has no code. Nothing in this document exists in a release
unless a statement is labeled **Today**.

## How to read this document

| Label | Meaning |
| --- | --- |
| **Today** | Release 1.11.1 does this. A firmware statement names its own revision. |
| **Decided** | The owner decided this on 1 or 2 January 2027. |
| **Council** | The three seats of the design council agree, or two of the three agree. |
| **Draft** | Written after the council, from an owner decision. No seat reviewed it. |
| **One seat** | One seat proposed the rule. No seat opposed it, and no vote took place. |
| **P** | A proposed value that nobody measured. |

The words MUST, MUST NOT and MAY state a rule for an implementation. A lost
position appears as one sentence of dissent. The codes K1 to K16 and D1 to D7 are
the numbers of the disputes that the council voted on.

Rule numbers follow the council draft. A missing number is a rule of the access
link or of the later security goal. The owner moved both out of Core 2.0. Those
rules are in the [access link design](./v2-access-link.md).

[Section 18](#18-decisions-that-remain) lists the open decisions.
[Section 21](#21-facts-and-measurements-that-are-missing) lists the missing
evidence.

## 1. Terms

| Term | Meaning |
| --- | --- |
| Participant | One logical protocol identity with one source ID. A program or a board can host several. |
| Host | A participant that uses the host runtime on Linux or macOS. |
| Device | A participant on a microcontroller that uses the static runtime. |
| Full participant | A participant that can send and receive every family. |
| Embedded participant | A participant of the embedded class of [section 12.1](#121-participation-classes). |
| Frame | One route and one payload. |
| Route | The text key of a frame. |
| Owner epoch | A number that identifies one start of a participant. |
| Session number | A number that identifies one Zenoh session of one start. |
| Family mask | The set of request families that a participant receives. |
| Lease | The time for which an advertised object stays valid without a refresh. |
| Revision | A number that orders the changes of advertised objects. |

## 2. Release 1.11.1 and the current firmware

**Today.** This section is the base of the design.

### 2.1 Links and routes

- Zenoh carries `axoloty/1`, which is CBOR. MQTT carries `coaty/3`, which is
  JSON ([ADR 0009](../adr/0009-zenoh-carries-only-axoloty-1.md)). No runtime
  forwards between them.
- Zenoh hosts are Linux x86_64. macOS arm64 has best-effort support
  ([ADR 0010](../adr/0010-zenoh-supported-host-matrix.md)).
- The route is `axoloty/1/<namespace>/<event>[:<filter>]/<sourceId>[/<correlationId>]`.
  It names no receiver. Advertise and Update also use `::<objectType>`.
- The subscriptions of a host cover the ordinary routes of its namespace. The
  processor selects among the delivered frames.
- The reference sensor subscribes only to Discover. The smoke agent subscribes
  to more.
- An Advertise or Update of a non-standard object type goes out on two routes.
  The processor ignores the second Advertise. Both Update copies can run the
  same handler.
- The route limit is 256 bytes. A 64-byte namespace with a 128-byte Update
  filter needs 282 bytes on `axoloty/1` and 280 bytes on `coaty/3`
  ([`ProtocolRouteBudget.swift`](../../Packages/AxolotyProtocol/Sources/AxolotyProtocol/ProtocolRouteBudget.swift)).
- Five validators enforce different conditions on a namespace.

### 2.2 Security

| Link | Encryption | Who can connect |
| --- | --- | --- |
| Zenoh, every link | None | Each program that can reach the address |
| MQTT, host to broker | TLS when `usesTLS` is set | The broker decides |
| MQTT, device to broker | None. The carrier uses `mqtt://` | The broker decides |

No link verifies the source ID in a route. On a Zenoh network, a peer can publish
with the source ID of another participant. A matching Deadvertise then removes
the listed remote objects of that participant. The processor protects its local
objects.

[ADR 0025](../adr/0025-zenoh-encryption-waits-for-devices.md) forbids shipping
encrypted Zenoh links before devices have a solution. It permits design work.
The pinned `zenoh-c` can crash with TLS (zenoh 2910). It can also trust public
roots beside private ones (zenoh 2711)
([ADR 0027](../adr/0027-stable-zenoh-host-product.md)). `zenoh-pico` has TLS and
no QUIC.

### 2.3 Faults

- ADR 0024 reports that others see a killed host with a token in about 3
  seconds. A silently vanished host takes about 13 seconds
  ([ADR 0024](../adr/0024-zenoh-liveliness.md)). With no token and no lease,
  silence alone causes no expiry.
- The MQTT last will has no owner epoch. In two Linux loopback trials, the old
  will arrived 44 to 45 seconds after the replacement advertised
  ([API guide](../API.md)).
- The processor does not order owner epochs. A leased Advertise with another
  epoch can replace the held record of the same source and object.
- A refresh after the lease limit renews the object, if the expiry pass did not
  run first. A queued refresh can also restore an object after expiry.
- A full Zenoh receive queue of a host reports a transport failure and starts a
  reconnect. A full shared ingress queue fails the runtime. A device drops and
  counts the new frames and continues.
- In one two-network trial on Linux, local messages arrived up to 12 seconds
  late during a silent link ([Zenoh guide](../transports/zenoh.md)).
- A runtime never sends an admitted Call or Update again. A new Zenoh link can
  repeat open Discovers and announcements. A reconnect queues some one-way
  frames and sends them later.
- A reconnect gives each kept lease its full time again
  ([ADR 0028](../adr/0028-host-keeps-leases-of-untracked-objects.md)).
- A receiver cannot find a loss that occurred behind an entry point.

### 2.4 Devices

| Subject | State |
| --- | --- |
| Hardware | ESP32-C6 with ESP-IDF |
| Core pin | 1.10.0 |
| Runtime | `StaticRuntime<2, 512>` for the sensor |
| Limits of the sensor | 128 route bytes and 512 payload bytes |
| Link | `zenoh-pico` 1.10.2, client mode, TCP, without liveliness and TLS |
| Evidence | Ten records pass at the locked Core revision. One is a recovery run with 100 carrier outages. The separate physical sensor trial is `unexecuted`. |

The sensor submits one Advertise without a lease, which goes out on two routes.
It publishes readings on a Channel. It answers each matching Discover with a
Resolve. A failed publish ends its session. With direct publishing enabled, a
skipped offer keeps the session until 30 seconds pass without a successful send.

## 3. Decisions of the owner

**Decided.** The owner made these decisions on 1 and 2 January 2027.

1. v2 is Core 2.0, a release that breaks the host API.
2. v2 introduces a new wire profile, `axoloty/2`.
3. Migration from 1.x is not a goal. Core 2.0 does not read `axoloty/1`.
4. Core 2.0 has one carrier, Zenoh. MQTT, `coaty/3` and the Coaty object model
   leave. The transport interface stays, so that a later release can add a
   carrier.
5. The iPhone, the access link, forwarding between transports and Bluetooth are
   later work. `axoloty/2` keeps what an access link needs
   ([section 13.3](#133-the-door-for-the-access-link)).
6. A participant is full or embedded. Each participant states the request
   families that it receives.
7. One namespace can hold participants with different payload limits.
8. A host joins a local network without configuration. The mesh has no
   protection in Core 2.0, and the runtime says so.
9. Authenticated and encrypted links are a later goal. An accepted ADR fixes the
   identity model before `axoloty/2` freezes.
10. The ordered observation feed is a host feature.
11. Hosts are Linux x86_64 and macOS arm64, both validated, and Linux arm64 with
    best effort. Core 2.0 does not support Intel Macs and iOS.
12. Core 2.0 starts without `AxolotyIoRouting` and `AxolotySensorThings`. The
    codes `ASC` and `IOV` stay reserved.
13. Core 2.0 takes a recorded exception to the deprecation policy. No 1.12.0
    release comes before it.
14. The owner accepts four council decisions: a target in the route, owner
    epochs that a receiver can order, one lease for each advertised object, and
    bounded heap storage for the host processor.

## 4. Observation feed

**Council.** The feed of goal 1 comes before the wire design. It shows retained
local evidence. It does not claim to be a complete catalogue of the network.
**Decided.** The feed is a host feature. An embedded participant gets none.

1. A reader registers and gets its initial state in one serialized runtime
   step. A change is in the initial state or after it, never in both and never
   in neither.
2. The runtime reserves the complete initial state before the reader becomes
   visible. If it cannot, it refuses with the capacity that it needs. It never
   gives a silently shortened state.
3. The key of a record is the source ID and the object ID.
4. The initial state includes each matching tracked object and each matching
   lease that the host keeps outside the processor. An object appears once. One
   seat.
5. An initial record holds the owner epoch, revision, object type, last receipt
   time, lease deadline and tracking state. It also states whether the runtime
   can report the expiry, whether content is present, and what is uncertain.
6. The initial state holds no payload. The content follows with the next
   refresh, which is a complete Advertise. A reader that needs content sooner
   asks for it with a bounded Discover or Query.
7. The runtime delivers that refresh as content to a reader that lacks it. Today
   the reader drops it. A refresh that supplies content is not an edit.
8. Changes arrive in complete batches, in local commit order. A batch names its
   observation generation, commit number and commit time.
9. A reader can tell the last advertisement, the last matching answer and the
   last reading apart. An answer or a reading creates and renews no lease.
10. If the retained facts cannot answer a selector, the runtime marks the view
    incomplete.
11. The feed keeps three signals apart: a local overflow, a sequence
    discontinuity, and a loss of confidence after a change of path or subscriptions.
12. When the runtime can no longer report an expiry, that change is itself an
    observation. The runtime reports it without waiting for a frame.
13. A reconnect starts a new observation generation. Old answers do not heal it.

**Problem solved.** A catalogue that attaches late sees a provider whose
renewals are silent. **Cost.** The processor record stores the object type, and a
reader can wait for content. A lost refresh or an outage extends that wait.
Nobody compared rule 6 with the catalogue cases of
[#1384](https://github.com/phynics/axoloty/issues/1384).

## 5. Identity, start and link

**Council.**

- **I1.** A participant MUST have one source ID. Each of its frames MUST use it.
- **I2.** The owner epoch MUST be a positive `UInt64`. A host with storage MUST
  take the larger of the stored value plus one and the Unix time in
  milliseconds. It MUST store the value before its first frame.
- **I3.** A host without storage MUST take the Unix time in milliseconds. A device
  MUST add one to a stored counter and store it before its first frame.
- **I4.** An application MAY supply the epoch. It MUST then give each start a
  higher value.
- **I5.** A participant MUST NOT wrap an epoch, revision, session number,
  request counter or sequence. At a limit it MUST refuse the operation until a
  new epoch.
  A failed store of the epoch MUST stop publication.
- **I6.** A receiver MUST drop and count a frame whose epoch is below the epoch
  that it holds for the source. A higher epoch MUST retire the objects, open
  requests, withdrawal records and pending token waits of the old start in one
  step.
- **I7.** A receiver holds an epoch only while it holds an object, an open request
  or a withdrawal record of that source. After that it takes a new baseline.
- **I8.** Before an epoch change, a receiver MUST check integrity, structure,
  route and eligibility. An unmatched reply MUST change no evidence. One seat.
- **I9.** The session number MUST start at 1 in each epoch. A participant MUST
  add one for each new Zenoh session. A neighbor link that Zenoh adds or restores
  inside a session MUST keep it.
- **I10.** A receiver MUST drop and count a data frame whose session number is
  below the highest that it saw for that source and epoch.
- **I11.** A participant that receives its own source ID MUST first suppress the
  echoes of its own session. A higher epoch, or an unused session number of its
  epoch, MUST report `identityConflict`. The participant MUST NOT take the other
  epoch.
- **I12.** The Zenoh adapter MUST exclude the publications of its own session at
  their origin. The processor MUST NOT suppress a frame by source, epoch and
  session number alone, because a second participant can use the same three
  values. **Draft.**
- **I13.** An adapter that opens a new Zenoh session MUST report it to the
  runtime. The runtime then applies rules I9, L12 and L22. **Draft.** Today the
  adapter of a peer without a neighbor opens a new session every 30 seconds
  ([ADR 0022](../adr/0022-zenoh-without-a-central-router.md)) and reports
  nothing.

**Problem solved.** While the receiver holds the evidence, a late frame or loss
notice of an old start or link has no effect. **Cost.** A device needs durable
storage, which the sensor does not declare today.

**Limit.** A clock can repeat or step back. A host without storage then cannot
separate two starts. A deployment that claims restart protection MUST show
increasing epochs or use a new source ID.

**Dissent (K1).** Astra wants a durable reservation or a new source ID for each
start, and a bounded history that receivers keep after expiry.

**Dissent (rule I7).** Astra says that a withdrawal record protects one object
and does not extend the ordering of the source.

**Dissent (D4).** Fable wants to accept the lower session number, because a drop
can lose a valid reply that a provider sent before its reconnect.

## 6. Routes

**Council.**

```text
axoloty/2/<namespace>/<target>/<event>/<filter>/<source>
```

| Level | Bytes | Content |
| --- | --- | --- |
| Profile | 9, with its slash | `axoloty/2` |
| Namespace | 1 to 64 | `A-Z a-z 0-9 . _ ~ -` |
| Target | 3 or 22 | `all` or a source ID |
| Event | 3 | Uppercase ASCII letters |
| Filter | 1 to 128 | The namespace characters. `-` alone means no filter |
| Source | 22 | A source ID |
| Separators | 5 after the profile | `/` |

- **R1.** A route MUST have exactly these levels. It MUST NOT have an empty level
  or a final slash.
- **R2.** A source ID MUST be the unpadded base64url text of 16 bytes. Its last
  character MUST be `A`, `Q`, `g` or `w`. A decoder MUST reject every other
  spelling.
- **R3.** A route MUST NOT exceed 256 bytes. The longest route of this grammar has
  253 bytes (arithmetic). A binding MAY declare a smaller capacity. It MUST then
  refuse a longer route before admission.
- **R4.** A sender MUST use only the combinations of the table below. A receiver
  MUST drop and count another combination. It MUST count and ignore an unknown or
  reserved event code, before any change of epoch or session state.
- **R5.** A real filter MUST NOT be `-`. Comparisons MUST use the exact bytes.
- **R6.** For `ADV` and `UPD`, the filter MUST equal the type of the object. A
  receiver MUST drop and count a frame that differs.
- **R7.** A sender MUST refuse a name outside the filter characters before
  admission. One seat.
- **R8.** An addressed request MUST NOT become a broadcast. A broadcast Call or
  Update MUST use the broadcast form of the API.
- **R9.** A sender MAY use a configured target without an earlier Discover.
- **R10.** A full participant MUST subscribe to its own target. It MUST subscribe
  to `all` for each broadcast family that it handles. It MAY narrow a target to
  families, with one key expression for each family. Rule P3 states the
  subscriptions of an embedded participant.
- **R11.** Only an observer MAY subscribe to other targets.
- **R12.** A participant MUST drop and count a frame whose target is not `all` and
  not its own ID, before a state change. Observation is exempt.
- **R13.** A participant that selects Advertise by type needs `DAD` to see a
  withdrawal at once. Without `DAD`, the object ends with its lease, a loss signal
  or a higher epoch.
- **R14.** `AxolotyWire` MUST own the route builder, parser, validator and length
  function. `AxolotyProtocol` MUST own the family table. An adapter MUST NOT
  copy them.

| Family | `<target>` | `<filter>` | Header counter |
| --- | --- | --- | --- |
| `ADV` | `all` | Object type | 0 |
| `DAD`, `HBT` | `all` | `-` | 0 |
| `CHN` | `all` | Channel name | Sequence |
| `DSC`, `QRY` | `all` or a provider | `-` | Request |
| `CLL` | A provider, or `all` | Operation name | Request |
| `UPD` | A provider, or `all` | Object type | Request |
| `RSV`, `RTV`, `RTN`, `CPL` | The requester | `-` | Request |
| `ASC`, `IOV` | Reserved | Reserved | Reserved |

**Object type.** The type of an object MUST NOT change in one owner
epoch. An owner that needs another type MUST advertise a new object ID, and it
MAY withdraw the old one. A receiver that holds the object MUST drop and count an
Advertise with another type.

**Problem solved.** The transport selects frames, so a device does not receive
the replies of others. **Cost.** A reply route with a namespace of 16
bytes has 78 bytes (arithmetic), and it had 104 with `axoloty/1`. IDs in routes
are not readable as UUID text. A change of type needs a new object ID.

**Cost of names.** A type, channel or operation name can use only
`A-Z a-z 0-9 . _ ~ -`. Release 1.x permits other UTF-8 text except six bytes.

**Dissent (K2).** Neon wants the correlation in the route, so that an inspector
can pair a reply without a CBOR decoder.

**Dissent (K4).** Astra notes that a new start can reuse an object ID with another
type, which a narrow subscriber does not see.

## 7. Payload header and encoding

**Council.** A payload MUST be the CBOR array `[header, body]` with nothing after
it. The header MUST be `[ownerEpoch, session, flags, counter]`, with an
optional fifth item `extensions`.

| Position | Field | Range |
| --- | --- | --- |
| 0 | `ownerEpoch` | 1 to `UInt64.max` |
| 1 | `session` | 1 to `UInt32.max` |
| 2 | `flags` | `UInt32` |
| 3 | `counter` | `CHN`: 1 to `UInt64.max`. Requests and replies: 1 to 2^48 − 1. Others: 0 |
| 4 | `extensions` | A map with 1 to 8 entries (P) |

- **H1.** A sender MUST omit an empty extension map. A receiver MUST reject one.
- **H2.** Bit 0 of `flags` means droppable and MAY be 1 only on `CHN`. All other
  bits MUST be 0. A receiver MUST reject a frame that breaks this rule.
- **H3.** An extension key MUST be a positive `UInt16`. An odd key is critical,
  and an even key is optional. A receiver MUST skip an unknown even key after it
  checked the structure.
- **H4.** A receiver that does not know an odd key MUST NOT execute the
  operation.
- **H5.** A receiver MUST reject a defined key in the wrong family, on the wrong
  target or with the wrong value type.

| Key | Name | Value | Where |
| --- | --- | --- | --- |
| 1 | `requesterEpoch` | `UInt64`, at least 1 | MUST be in each reply. MUST NOT be elsewhere |
| 2 | `receiveLimits` | `[routeBytes, payloadBytes]`, both `UInt32` | MUST be in each `ADV` and `RSV` of a participant whose limits differ from the common capacity. MAY be in `HBT`, `DSC`, `QRY`, `CLL` and `UPD` |
| 3 | `expectedProviderEpoch` | `UInt64`, at least 1 | MAY be in an addressed `CLL` or `UPD` |
| 4 | `receiveFamilies` | `UInt32`, the family mask of rule P6 | MUST be in each `ADV` and `RSV`. MUST NOT be elsewhere |

- **H6.** A sender MUST use definite lengths, shortest integers and length heads,
  valid UTF-8 and increasing encoded map keys. A receiver MUST reject duplicate or
  unordered keys at each depth.
- **H7.** The outer array is nesting level 1. Each array, map or tag adds one. The
  depth MUST NOT exceed 32.
- **H8.** Application integers MUST fit `Int64` or `UInt64`. A float MUST be
  finite and use the shortest exact form. The sign of zero stays. One seat.
- **H9.** The only simple values are false, true and null. The only tags are 1
  for a time and 37 for a 16-byte UUID. Both MAY appear only in a value `V`. One
  seat.
- **H10.** A receiver MUST check the complete structure before it changes state.
  The complete payload counts against the payload limit.
- **H11.** A decoder MUST read each protocol integer into a fixed unsigned type.
  It MUST NOT use a platform `Int`. Test vectors at `Int32.max`, `UInt32.max` and
  `UInt64.max` MUST give the same result on 32-bit and 64-bit targets.
- **H12.** Lease arithmetic MUST stay correct when a 32-bit millisecond clock
  wraps.

**Problem solved.** Epoch, class and correlation are readable without the body.
Later 2.x revisions can add signatures. **Cost.** The header and the outer array
add 6 to 26 bytes before extensions with the flags of 2.0 (arithmetic). A
receiver decodes the header to match a reply.

**Dissent (extension keys).** Astra wants the numbers 1, 3 and 5, so that the
receive limits are critical.

## 8. Event bodies

**Council (D2).** A body MUST be a map with unsigned integer keys, and it MUST
hold only the keys of its family. In the table, `?` marks an optional key. `ID` is
a bare byte string of 16 bytes without a tag. `Type` is a legal filter. `V` is a value under H8 and
H9. `M` is a map from text to `V`. `O` is an object.

An object MUST be a map with text keys. It holds `objectId` (`ID`), `type`
(`Type`), and optional `name` and `externalId`. Other text keys are application
fields. A receiver MUST keep unknown fields. The profile sets no limit on the
number of fields. **Today** a typed value keeps 24 top-level fields
([ADR 0023](../adr/0023-field-limits-by-role.md)), and item 5 of section 18
decides whether Core 2.0 keeps that limit. A failed typed projection keeps the
raw observation.

**Decided.** An object has one type. The Coaty fields `coreType` and
`objectType` do not exist in `axoloty/2`. **Draft.** The selectors of `DSC` and
`QRY` lost their core type list for that reason, and their key numbers changed.

| Family | Body |
| --- | --- |
| `ADV` | `{0:O, 1:revision, 2:leaseMs, ?3:M}` |
| `DAD` | `{0:[[ID, revision], …]}`, 1 to 256 distinct IDs (P) |
| `HBT` | `{0:periodMs}`, 1,000 to 3,600,000 |
| `CHN` | Exactly one of `{0:O}` or `{1:[O, …]}` with 1 to 256 objects (P). Optional `2:M` |
| `DSC` | A nonempty set of `{0:[Type], 1:ID, 2:text}`: types, object ID, external ID |
| `QRY` | A set of `{0:[Type], 1:predicate, 2:page, 3:M}` |
| `CLL` | `{?0:M or [V], ?1:predicate}`: parameters and a restriction of the provider |
| `UPD` | `{0:O, ?1:expectedRevision}` |
| `RSV` | `{0:0, 1:O, ?2:revision, ?3:[O], ?4:M}` |
| `RTV` | `{0:0, 1:[O], ?2:lastID, ?3:M}` |
| `RTN` | `{0:0, 1:V, ?2:M}`. A void success carries null |
| `CPL` | `{0:0, ?1:O, ?2:revision, ?3:M}` |
| Any reply that fails | `{0:status, 1:code, ?2:text of at most 256 bytes, ?3:M}` |

Status 1 is a protocol refusal before the handler runs, with a code of section 16.
Status 2 is a failure that the application reports, with its own code.

Selector rules:

- **B1.** A list of types holds 1 to 512 entries. A responder MUST combine the
  categories with AND and the entries of one list with OR.
- **B2.** A responder MAY offer only the type list of `DSC`. It MUST NOT answer a
  combination by ignoring a selector that it does not support.
- **B3.** A predicate is `[0, [predicate]]` for all, `[1, [predicate]]` for any,
  or `[2, [segment], operator, [operand]]`. A segment is a property name or an
  array index.
- **B4.** The operator numbers are:
  - 0 to 3: less, less or equal, greater, greater or equal
  - 4 and 5: between, not between
  - 6: LIKE
  - 7 and 8: equal, unequal
  - 9 and 10: exists, absent
  - 11 and 12: contains, does not contain
  - 13 and 14: in, not in
- **B5.** A predicate MUST have at most 64 nodes, 128 segments, 128 operands and
  2,048 operand bytes (P). A comparison MUST NOT convert text to a number.
- **B6.** A page is `[limit, ?afterID]` with a limit of 1 to 256 (P). A responder
  MUST order matches by object ID bytes. A page is no snapshot.
- **B7.** A provider MUST compare `expectedRevision` of a `UPD` with the revision
  of the object that it holds. If they differ, no handler runs. An addressed
  Update gets a refusal with `objectRevisionMismatch`. A broadcast Update gets no
  answer (rule X14). **Draft.**
- **B8.** An addressed `DSC` or `QRY` with a selector that the responder does not
  support gets a refusal with `unsupportedSelector`. A broadcast one gets no
  answer. **Draft.**

**Draft.** The integers of a body have these types. A receiver MUST reject a
value outside the range.

| Field | Type | Range |
| --- | --- | --- |
| `revision`, `expectedRevision` | `UInt64` | 1 to `UInt64.max` |
| `leaseMs`, `periodMs` | `UInt32` | 1,000 to 3,600,000 |
| `status` | `UInt8` | 0 to 2 |
| `code` with status 1 | `UInt16` | A code of section 16 |
| `code` with status 2 | `UInt32` | The application defines it |
| Page `limit` | `UInt16` | 1 to 256 |

**Draft.** These are the meanings of the keys that the table leaves open. A map
`M` is private data of the application, and the protocol does not read it. In
`RSV`, key 2 is the revision of the object and key 3 holds related objects. In
`RTV`, key 2 is the ID of the last object of the page, which the next page uses
as `afterID`.

**Problem solved.** An independent peer can encode each family from the profile
alone. **Cost.** Integer keys are not readable without the table. A native CBOR
predicate evaluator does not exist today.

**Dissent (D2).** Fable wants one key registry for all families.

## 9. Object lifetime and loss

**Council.**

Objects and revisions:

- **L1.** Each advertised object MUST have its own lease, and each Advertise MUST
  state it. The range is 1,000 to 3,600,000 milliseconds.
- **L2.** The owner MUST repeat the complete Advertise before the lease ends. The
  first test values are a refresh of 10 seconds and a lease of 45 seconds (P).
- **L3.** A participant MUST take revisions from one counter for each epoch. Each
  creation, change or withdrawal of an object MUST advance it. An unchanged
  refresh MUST reuse the revision.
- **L4.** A higher revision MUST replace the object in one step. A lower revision
  MUST have no effect.
- **L5.** An equal revision MUST renew the lease and MUST NOT replace content. A
  receiver that can compare MUST drop and count different content, and MUST NOT
  renew.
- **L6.** An Advertise MUST renew its own object. No other frame renews an object.
- **L7.** The binding MUST stamp each frame with its receive time. The deadline
  MUST be that time plus the lease. A deadline that passed before the commit adds
  nothing. A later Advertise restores an expired object.
- **L8.** An expiry timer of an old renewal MUST have no effect. A local
  reconnect MUST NOT move a receive time forward or grant a new lease.

Withdrawal:

- **L9.** A Deadvertise MUST list distinct pairs of object ID and revision. The
  revision is the new one that rule L3 gives to the withdrawal. A receiver MUST
  check the whole list before it changes a record. It MUST remove only an object
  of the same source and epoch with a lower revision. Withdrawing the object
  whose ID equals the source ID MUST leave the other objects.
- **L10.** A host MUST keep each pair, also when it held no object. It MUST drop an
  Advertise at or below that revision. A higher revision clears the record. The
  test value is 512 records for 45 seconds (P).
- **L11.** When a host evicts a record early, it MUST report uncertain ordering. A
  device MAY keep no record. A delayed Advertise can then show a withdrawn object
  for one lease.

Loss signals:

- **L12.** A host that enables presence MUST declare one Zenoh liveliness token
  before its first Advertise of a session. The key MUST be
  `axoloty/2-live/<namespace>/<source>/<ownerEpoch>/<session>`, with decimal
  numbers without leading zeros.
- **L14.** A receiver MUST ignore the loss of a token below the highest session
  number that it saw. Otherwise it MUST wait 2.5 seconds. It MUST cancel the wait
  if the token returns, or if a higher session number or epoch appears. Then it
  MUST end all objects of that source and epoch. It MUST also end each open
  addressed request to that source and epoch with the code `pathLost`. The
  outcome of such a request is unknown.
- **L16.** A runtime that is reconnecting MUST NOT apply token changes. It MUST
  mark its peers unknown. A peer with an open session and no neighbor still
  applies them. A token that was never seen is no loss.
- **L19.** After recovery, a participant MUST restore its subscriptions and its
  token before it publishes.

Heartbeat and restart:

- **L20.** A participant MAY send `HBT` on `all` with a fixed period of at least 1
  second. It MUST then send one in each period.
- **L21.** An `HBT` MUST NOT renew or remove an object. After three missed periods
  (P), a receiver MUST mark the heartbeat evidence of that source as unknown.
- **L22.** After each new Zenoh session, a participant MUST send the complete
  Advertise of each object.

**Problem solved.** A missed withdrawal ends with the lease, also when the owner
stays active. A late join or a gap can heal with the next refresh. **Cost.** A
host with 256 objects sends about 26 Advertise frames each second (arithmetic).
The sensor gains a periodic publication. A refresh cannot rebuild missed history.

**Dissent (K7).** Neon wants one lease for each participant, with a heartbeat and
a catalogue digest. Per-object refreshes cost more traffic and keep the
4,096-lease table.

**Dissent (K8).** Fable says that the Advertise of the identity object already
shows presence, and that a heartbeat adds a second state that can disagree.

**Dissent (D5).** Astra wants 4,096 withdrawal records for up to one hour.

## 10. Channels, congestion and queues

**Council.** Only Channel frames carry a sequence.

- **Q1.** A producer MUST start each sequence at 1 for each channel and epoch. It
  MUST advance it only when it admits a publication. A new session MUST NOT
  restart it.
- **Q2.** A receiver MUST take the first number that it sees as its baseline. It
  takes a new baseline after its own new session or a change of its subscriptions.
- **Q3.** A jump is a discontinuity of that channel. A receiver MUST drop and
  count an equal number. It MUST deliver a lower number with a late mark, and
  MUST NOT lower its high-water mark.
- **Q4.** A publication is **waiting** or **droppable**. The class states what a
  queue does with an admitted frame. A sender MAY refuse any publication before
  admission.
- **Q5.** Each family except `CHN` MUST be waiting. A Channel is waiting unless
  the publication selects droppable.

A lost final frame stays invisible to a sequence. Requests use the counter and
the deadline. The document claims no relief of the 12-second stall before the
two-network fault test shows it.

| Queue | Rule when it is full |
| --- | --- |
| One observation reader | Retire the reader, discard unread work, and deliver one terminal gap. |
| One reply collector | Keep the valid replies and report an incomplete collection. |
| Host carrier receive queue | Report a gap at its position, mark the affected peers incomplete, and keep the session if it stays usable. |
| Device carrier queue | Count the refused frames, report one gap at its position, and keep the session. |
| Shared protocol ingress | Fail the startup attempt or the running runtime, as today. |
| Token changes | Keep the fallback of ADR 0024 to leases. |

Gap storage is reserved apart from the queue that filled. A gap report never
invents a count of lost frames. A gap ends a blocked reader, also during silence.
After a carrier gap, the runtime starts a new observation generation and a
bounded recovery. No earlier answer restores confidence in the new generation.

**Problem solved.** A queue can shed a replaceable reading before waiting work,
and observed shedding leaves a trace. No test shows the effect on delay. **Cost.**
Each channel needs sequence state.

**Dissent (K11).** Fable wants no default class, because a default of waiting
keeps the measured 12-second stall in applications whose author chose nothing.

## 11. Requests and commands

**Council.**

- **X1.** A request identity is the requester, its epoch and its counter.
- **X2.** A requester MUST allocate increasing counters from 1 and MUST NOT reuse
  one in an epoch.
- **X3.** A requester MUST reserve the identity, the deadline, its ledger entry,
  the result space and the outbound capacity before it submits. A full ledger
  MUST refuse the request.
- **X4.** A reply MUST name the requester as target, copy the counter and carry
  extension key 1.
- **X5.** A requester MUST accept a reply only if requester, requester epoch,
  counter, family and permitted responder match an open request before its
  deadline. It MUST drop and count every other reply. A wrong reply MUST NOT
  close the request.
- **X6.** A provider with another epoch than the expected one MUST refuse and run
  no handler. The requester MUST accept this refusal from the addressed provider.
- **X7.** The runtime MUST send to a target that it has no current record of, also
  when a record expired. The caller MAY require current evidence, and then the
  refusal is before admission.
- **X8.** A provider MUST hold the identities of its open requests and drop a
  repeated one. It keeps no durable history.
- **X9.** A new neighbor link MAY repeat an open Discover with the same counter
  and deadline. A completed Discover MAY then answer again. A reconnect MUST
  close the old rounds.
- **X10.** A Discover or Query answer MUST NOT create or renew a lease.
- **X11.** One accepted Update MUST run at most one dispatch for each matching
  registration. The protocol promises no exactly-once effect.
- **X12.** Cancel, reply selection, deadline and link loss MUST give one final
  result. A cancel after the selection of a valid result MUST have no effect.
- **X13.** An admitted Call or Update MUST NOT be sent again.
- **X14.** A receiver MUST NOT answer a broadcast or a malformed frame with a
  refusal.
- **X15.** A requester MUST support a deadline of up to 3,600,000 milliseconds.
  **Draft.**

The application still owns durable identity and reconciliation.

| Observation | The application can conclude |
| --- | --- |
| Refusal before admission | This attempt sent nothing. |
| Admission, then loss, silence, cancel or deadline | Execution is unknown. |
| Invalid reply | A reply failed validation. Its result is not available. |
| Valid refusal or error | This responder reported it. |
| Valid success | This responder reported success. |
| Incomplete collection | The received answers are valid, and the collection stopped for the stated reason. |

A selected reply does not limit which providers executed.

**Problem solved.** A caller knows what a timeout proves and what it does not.
**Cost.** Both sides hold bounded ledgers.

**Dissent (K12).** Neon wants a refusal before admission for a target that is
expired locally, unless the caller asks for a best effort.

## 12. Classes, limits and storage

### 12.1 Participation classes

**Decided**, with details that are **Draft**.

- **P1.** A participant MUST be full or embedded. The profile defines no other
  class. An embedded participant MUST NOT use a family outside its class.
- **P2.** An embedded participant MAY send `ADV`, `DAD`, `CHN`, `RSV` and `RTN`.
  It MAY receive `DSC` and an addressed `CLL`. It MUST NOT send another family.
- **P3.** An embedded participant MUST subscribe to `DSC` on `all`. It MUST
  subscribe to its own target only for the families of its mask. It MUST NOT
  subscribe to another family.
- **P4.** Each frame of an embedded participant MUST obey every rule of this
  document. The test vectors of the embedded class prove it.
- **P5.** Each `ADV` and each `RSV` of a participant MUST carry extension key 4,
  the family mask. No object has a special role for the mask.
- **P6.** The family mask is a `UInt32`. Bit 0 means `DSC`, bit 1 `QRY`, bit 2
  `CLL` and bit 3 `UPD`. A set bit means that the participant receives addressed
  requests of that family. Other bits MUST be 0. A full participant MAY set each
  of the four bits. An embedded participant MAY set only bit 0 and bit 2.
- **P7.** The mask MUST NOT change in one owner epoch. A receiver MUST drop and
  count a frame whose mask differs from the held mask of that source and epoch.
- **P8.** A receiver holds the mask in the record that holds the receive limits of
  that source (rule C4). The mask ends with that record.
- **P9.** A sender that holds the mask of a target MUST refuse an addressed
  request of a family that the mask excludes. The refusal comes before
  admission, with the code `unsupportedFamily`. Without a held mask, rule X7
  applies.
- **P10.** A participant MUST drop and count a request of a family that it does
  not handle. It MUST NOT answer it.
- **P11.** The mask says nothing about broadcasts. An embedded participant
  receives a broadcast `DSC` and no other broadcast.

| Class | Sends | Receives | Legal masks |
| --- | --- | --- | --- |
| Embedded | `ADV`, `DAD`, `CHN`, `RSV`, `RTN` | Broadcast `DSC`, addressed `DSC`, addressed `CLL` | 0, 1, 4, 5 |
| Full | Every family | Every family | 0 to 15 |

The subscriptions of a participant use these key expressions.

| Participant | Key expressions below `axoloty/2/<namespace>/` | Slots |
| --- | --- | --- |
| Full host | `<self>/*/*/*` and `all/*/*/*` | 2 |
| Embedded, mask 0 | `all/DSC/-/*` | 1 |
| Embedded, mask 1 | The row above, and `<self>/DSC/-/*` | 2 |
| Embedded, mask 5 | The row above, and `<self>/CLL/*/*` | 3 |

The reference sensor has the mask 0 and one subscription, as today.

**Problem solved.** A requester learns at once that a sensor accepts no Call. A
fixed class gives the golden corpus and the independent peer a subject to test.
**Cost.** Each Advertise and Resolve grows by a few bytes. A device that needs
Query or Update must wait for a new class.

The council voted against a role name on the wire (rule C1). The mask is no role
name. It states which requests a participant receives.

### 12.2 Limits and storage

**Council.**

- **C1.** No role name and no runtime class goes on the wire. No participant
  forwards in Core 2.0.
- **C2.** The common capacity MUST be 256 route bytes and 2,048 payload bytes
  ([ADR 0017](../adr/0017-configurable-payload-limits.md)). A constrained
  composition MAY declare smaller bounds. Hosted payloads have a ceiling of
  8 MiB.
- **C3.** **Decided.** A participant with other limits MUST state them in
  extension key 2. One namespace MAY hold participants with different limits.
  This changes [`AGENTS.md`](../../AGENTS.md) and ADR 0017.
- **C4.** A sender MUST use the limits of a target only while it holds evidence of
  that source and epoch. The evidence is a held `ADV`, `RSV` or `HBT` of that source, or an
  open request from it that carries key 2. Without evidence, an addressed frame
  MUST fit the embedded bound of rule C6. **Draft.**
- **C5.** The send limit is the smallest of the local, binding and recipient
  limits. A sender MUST refuse a larger frame before admission.
- **C6.** The embedded bound is 128 route bytes and 512 payload bytes. A
  broadcast `DSC` MUST fit it, because an embedded participant receives that
  broadcast. A deployment MAY declare a larger bound, if each of its participants
  accepts it. **Draft.** The council wanted a bound that each deployment declares.
  A host that joins without configuration has no such declaration.
- **C7.** A receiver MUST drop a frame above its own limits. It MUST count it
  where its carrier reports it. `zenoh-pico` drops a large fragmented message
  without a count.
- **C9.** A composition MUST refuse a class at startup if it cannot hold the
  largest route or frame that the class needs.
- **C10.** A host MUST allocate its bounded processor storage once, before the
  runtime becomes visible. The portable processor MUST NOT allocate. A device
  keeps its inline storage.
- **C11.** Each composition MUST declare every bound that the tables lack, with
  its owner and its result when full. One seat.

Fable first opposed a broadcast bound, and accepts it with rules C6 and C7.

Existing limits:

| Resource | Value | When it is full |
| --- | --- | --- |
| Common route and payload | 256 and 2,048 bytes | Refuse the send, drop the receipt |
| Sensor route, payload and application state | 128, 512 and 8,192 bytes | Refuse the send, drop the receipt |
| Hosted frames in each direction | 64 frames and 128 MiB, 8 MiB each | Refuse outbound. Full shared ingress fails the runtime |
| Tracked objects of a host | 256 | Deliver a peer object as untracked |
| Kept leases of a host | 4,096 plus 256 reserved | Report lost expiry coverage |
| Open requests as requester | 64 | Refuse |
| Zenoh sessions in one process | 4 | Refuse |
| Zenoh subscriptions in one session | 8, with 1,024 frames each | Refuse a ninth. A full queue reports a gap |
| Queued token changes | 512 | Fall back to leases |

Proposed first test values (P):

| Resource | Value | When it is full |
| --- | --- | --- |
| Open requests as provider | 64 | Refuse before dispatch |
| Channel scopes of a sender | 256 | Refuse the new channel |
| Channel scopes of a receiving host (D7) | 1,024 | Report the lost baseline |
| Withdrawal records of a host (D5) | 512 for 45 seconds | Report uncertain ordering |
| Observation readers | 8 | Refuse the registration |
| Receive limits and masks of peers, on a host | 1,024 sources | Use the embedded bound for that source, and rule X7 for its mask |

A static composition declares only the channel scopes that it supports. Memory of
these values is not measured.

**Problem solved.** Each listed resource has a number and a stated result when it
is full. **Cost.** Most new numbers are guesses until the fixtures of section 20
run.

**Dissent (D7).** Astra wants 4,096 receiver scopes.

## 13. Carrier, joining and platforms

### 13.1 Carrier and platforms

**Decided.**

- **T1.** Core 2.0 has one carrier, Zenoh. `AxolotyZenoh` carries `axoloty/2`
  only.
- **T2.** The runtime MUST reach a carrier only through the transport interface.
  No protocol rule MAY live in an adapter.
- **T3.** Core 2.0 MUST supply an in-memory transport for tests. It joins the
  runtimes of one process without a router. It replaces `AxolotyTestBroker`,
  which is an MQTT broker. It MUST select frames by the same key expressions,
  hold the tokens of rule L12, and report a full queue as a gap. A test MUST be
  able to cut a link and to delay a frame. It carries no checksum. **Draft.**
- **T4.** A device is a Zenoh client of one node in router mode, as today.

| Host | Support | Evidence that the claim needs |
| --- | --- | --- |
| Linux x86_64 | Validated | The pinned container and both Zenoh tiers, as today |
| macOS arm64 | Validated | Its own CI run of both Zenoh tiers |
| Linux arm64 | Best effort | A pinned archive checksum and one recorded run of both tiers |
| macOS x86_64, iOS | None | |

Upstream publishes a `zenoh-c` 1.10.2 archive for Linux arm64.
[ADR 0010](../adr/0010-zenoh-supported-host-matrix.md) excludes that host today,
because it has no pinned checksum and no tier run.

### 13.2 Joining without configuration

**Decided**, with rules that are **Draft**.

- **J1.** A host runtime that gets only a namespace MUST join as a Zenoh peer
  with multicast scouting. It MUST listen on a port that the system selects.
- **J2.** Two such hosts on one local network MUST find each other without an
  address.
- **J3.** A configuration MAY name endpoints for a network that multicast does
  not reach. The topology rules of
  [ADR 0022](../adr/0022-zenoh-without-a-central-router.md) stay.
- **J4.** The runtime MUST report each link as unprotected (rule S1).
- **J5.** A device gets the address of its node from its firmware configuration.
  A device that finds its node by itself is later work.
- **J6.** A network with a device MUST have one host in router mode with a listen
  endpoint, or a `zenohd` router. A peer accepts no Zenoh client. Rule J1 alone
  does not cover such a network.
- **J7.** A deployment MUST use a namespace of its own, and each participant MUST
  have a source ID of its own. Multicast joins every peer of the network,
  whatever its namespace. Two applications with one namespace mix.

**Today.** The default mode is a client of `tcp/127.0.0.1:7447` with scouting
off. Peer mode with scouting exists. Its tier tests run on one machine and not
on a real network ([support matrix](../SUPPORT_MATRIX.md)). Setup on a new
machine needs six manual steps ([Zenoh dependency](../dependencies/zenoh.md)).
The owner keeps the manual install of the `zenoh-c` archive.

**Problem solved.** A developer starts two programs on two computers, and they
find each other. **Cost.** Each program on that network that knows the namespace
can read and publish (section 14).

### 13.3 The door for the access link

**Decided.** A later release adds an access link for phones and for Bluetooth.
`axoloty/2` MUST need no change for it. The profile keeps three things for that
purpose.

1. The target level of the route (section 6).
2. The session number of the header (section 7). An access attachment will use
   the same counter.
3. The declared receive limits (rule C3). A request MAY carry them, so that a
   participant without an advertised object can bound its replies.
4. An identity model that permits a node to publish for a participant that it
   admitted (rule S16).

Before the freeze, a review MUST show that the
[access link design](./v2-access-link.md) fits the frozen profile without a
change of a frame. The codes 42 to 46 of section 16 stay reserved for it.

## 14. Security

**Decided.** Core 2.0 ships no protected link. Goal 7 adds authenticated and
encrypted links in a later 2.x release. The identity model comes first.

- **S1.** The configuration MUST state for each link whether it is protected. In
  Core 2.0 each link is unprotected, and the runtime MUST report that state. The
  host API MUST expose the protection state of each link.
- **S7.** A runtime MUST refuse a request for a protected Zenoh link. This lasts
  until an ADR supersedes ADR 0025, the pin has fixes for 2910 and 2711, and a
  test shows them.
- **S8.** On an unprotected link no node verifies a source. No document MAY claim
  source verification there.
- **S13.** A deployment MUST NOT be called protected unless each of its links is
  protected.
- **S16.** Before `axoloty/2` freezes, an accepted ADR MUST state who may use a
  source ID, how a node verifies it, and which header or extension fields the
  proof needs. The model MUST permit a forwarder of a later access link. **Draft**, from a council amendment that passed 3 to 0.
- **S17.** The quickstart MUST say that each program on the network that knows
  the namespace can read, publish and use the source ID of another participant.
  **Draft.**

Extension keys can carry later fields. Core 2.0 reserves the credential settings
in the transport configuration, so that goal 7 needs no API break.

The council wrote more rules: credentials with three privileges, the order of
enforcement, and the replacement of certificates. They belong to goal 7 and are
in the [access link design](./v2-access-link.md#security-rules-of-the-council).

**Problem solved.** No document claims more than a test shows. **Cost.** A
Core 2.0 deployment is open to its local network.

## 15. Checksum on Zenoh

**Council.**

- **Z1.** Each publication under `axoloty/2/` MUST carry an 8-byte attachment:
  `AXC1`, then the CRC-32C with the most significant byte first.
- **Z2.** The CRC MUST cover the route bytes, one zero byte and the payload. It
  uses the reflected polynomial `0x82F63B78`, the start value `0xFFFFFFFF` and a
  final inversion. `123456789` gives `0xE3069283`.
- **Z3.** A receiver MUST drop and count a frame with a missing or wrong
  attachment. An attachment that is not exactly 8 bytes is wrong.

Today the checksum code accepts a missing attachment. The host and the firmware
both name `axoloty/1/` in that check.

**Problem solved.** Accidental damage of a route or payload is detected. **Cost.**
8 bytes for each publication and a pass over the bytes. The checksum proves no
delivery and no identity.

**Dissent (rule Z1).** Neon wants the new magic `AXC2`.

## 16. Rejections and codes

**Council (D1).** A receiver drops and counts (D), refuses before admission or
dispatch (R), or reports a gap (G). An unknown code from a peer stays a refusal
and permits no retry.

| Fault | Action |
| --- | --- |
| Bad route, target, filter, object type or family combination | D |
| Bad CBOR, header, flags, body or integer range | D |
| Missing or wrong checksum | D |
| Stale epoch, revision or session number | D |
| Unknown odd extension key | R for an addressed request, else D |
| Unmatched or duplicate reply or request | D |
| Wrong expected provider epoch | R, and no handler runs |
| A family that the mask of the target excludes | R before admission |
| Frame above a limit, or a full bounded table | R before admission, D on receipt |
| A full queue, a jump of a Channel sequence, or lost ordering history | G |

| Code | Name | Code | Name | Code | Name |
| --- | --- | --- | --- | --- | --- |
| 0 | `normal` | 16 | `staleEpoch` | 32 | `pathLost` |
| 1 | `malformedRoute` | 17 | `staleSession` | 33 | `interestChanged` |
| 2 | `unsupportedProfile` | 18 | `staleRevision` | 34 | `orderingHistoryLost` |
| 3 | `unsupportedFamily` | 19 | `revisionConflict` | 35 | `counterExhausted` |
| 4 | `invalidTarget` | 20 | `identityConflict` | 36 | `unsupportedCapability` |
| 5 | `filterMismatch` | 21 | `correlationMismatch` | 37 | `objectTypeChanged` |
| 6 | `malformedCBOR` | 22 | `duplicate` | 38 | `transportFailure` |
| 7 | `nonCanonicalEncoding` | 23 | `providerEpochMismatch` | 39 | `incompleteCollection` |
| 8 | `invalidHeader` | 24 | `objectRevisionMismatch` | 40 | `cancelled` |
| 9 | `invalidFlags` | 25 | `unsupportedSelector` | 41 | `unknown` |
| 10 | `unsupportedExtension` | 26 | `busy` | 42 | `discoveryDenied` |
| 11 | `invalidBody` | 27 | `invalidState` | 43 | `noCompatibleEndpoint` |
| 12 | `integerOutOfRange` | 28 | `verificationFailed` | 44 | `endpointsExhausted` |
| 13 | `capacityExceeded` | 29 | `notAuthorized` | 45 | `namespaceRefused` |
| 14 | `checksumMissing` | 30 | `deadlineExceeded` | 46 | `limitsTooSmall` |
| 15 | `checksumInvalid` | 31 | `queueOverflow` | | |
The code 33 reports a change of subscriptions in Core 2.0. The codes 36 and 42
to 46 belong to the access link and stay reserved.

**Problem solved.** One number has one meaning in a counter and a reply. **Cost.** A registry that later revisions extend and never reuse.

**Dissent (D1).** Neon wants number bands for wire, link and security faults.

## 17. Devices

**Council**, except where a label says otherwise.

1. **Decided.** A device stays on Zenoh in v2. The council's test of an access
   link on the ESP32-C6 moves out with the access link.
2. **Decided.** A device is an embedded participant (section 12.1). The
   reference sensor sends `ADV`, `CHN` and `RSV`, and it receives the broadcast
   `DSC`. Its mask is 0, and it needs one subscription.
3. The sensor on `axoloty/2` MUST stay within the six build and runtime limits of
   the current
   [sensor profile](https://github.com/phynics/axoloty-embedded/blob/main/Profiles/esp32c6-sensor-node-zenoh/profile.json).
   The application state limit and the frame limits come from the manifest of the
   sensor application.

| Resource | Limit |
| --- | --- |
| Image | 814,080 bytes at most |
| Flash text | 642,048 bytes at most |
| Static RAM | 153,600 bytes at most |
| DRAM BSS | 38,912 bytes at most |
| Free heap | 246,784 bytes at least |
| Free stack | 6,144 bytes at least |
| Application state | 8,192 bytes at most |

4. Each firmware composition has one recovery controller. It owns retry, link
   states, Wi-Fi retention and announcements after recovery. A carrier reports
   each refusal with its reason. One seat.
5. Each firmware application publishes only frames that the processor planned, in
   order, with the exact route and bytes. A host test compares the complete
   publication list with the plan.
6. The sensor renews its object with its Advertise (rule L2). Each Advertise and
   Resolve carries the family mask (rule P5).
7. The existing recovery trial expects a session end for each router cut. Keep it
   as history, and define the expected transitions of the selected design.

The recovery run had a minimum free heap of 257,996 bytes and 13,560 bytes of
free stack ([record](https://github.com/phynics/axoloty-embedded/blob/main/docs/evidence/esp32c6-sensor-node-zenoh-sensor-node-recovery-cycles.json)).
That leaves 11,212 and 7,416 bytes above the floors. The record holds no TLS
measurement.

### 17.1 Sensor check

All three seats checked the reference sensor. It can obey the rules with 128 route
bytes and 512 payload bytes. No limit must change.

| Operation | Route, 16-byte namespace | Route, 64-byte namespace | Payload |
| --- | --- | --- | --- |
| Discover subscription, `all` | 38 | 86 | None |
| Discover subscription, own target | 57 | 105 | None |
| Advertise | 77 | 125 | 176 |
| Channel reading | 73 | 121 | 184 |
| Exact-type Discover, addressed | 78 | 126 | 49 |
| Resolve with revision | 78 | 126 | 192 |
| Addressed Call, without the operation name | 77 | 125 | Not computed |
| Withdrawal of one object | 59 | 107 | About 48 |

These counts are arithmetic for the bodies of the council draft. They use a
48-byte name, the Coaty `coreType` field, the receive limits and the largest
counters. This draft removes `coreType` and adds the family mask. Nobody
recomputed the counts. An addressed Call leaves 51 bytes for the operation name
with a 16-byte namespace and 3 bytes with a 64-byte namespace. The checksum adds 8 bytes outside the payload. With a
64-byte namespace, the type and channel names can use 22 bytes at most.

The sensor must get a stored epoch counter, which its manifest does not declare. A
second subscription adds 2,560 bytes of frame buffers (arithmetic), before
bookkeeping. Measure first the counter, this heap cost, the periodic Advertise
under load, and the four build budgets.

**Problem solved.** The sensor has a stated class and stated budgets before
firmware work starts. **Cost.** The sensor gains a stored counter and a periodic
publication.

## 18. Decisions that remain

The owner settled the scope on 2 January 2027 (section 3). These decisions are
still open.

1. **Identity model.** What rule S16 records: who may use a source ID, and what a
   node verifies. It gates the freeze.
2. **Epoch source.** Rule I2 uses a stored value or the clock. Astra wants a
   durable reservation (K1). The identity model can change the answer.
3. **Update and Call.** One council amendment wants to merge Update into Call.
   The owner waits for measured use in Gnostic.
4. **Default Channel class.** The council selected waiting, 2 to 1 (K11).
5. **Field limit.** Lift the limit of 24 typed fields, or state it as the
   Core 2.0 contract.
6. **Zenoh pin.** Which release replaces `zenoh-c` 1.10.2, and when.
7. **Test values.** Each value with the mark P needs a measurement before the
   freeze.
8. **Predicates.** The operand counts and types of the operators of rule B4, and
   the syntax of LIKE. Also the object against which a provider evaluates the
   predicate of a `CLL`.
9. **Codes.** A table that gives each rule of this document its code of section
   16.
10. **Silent peers.** Whether a host that joins without configuration needs
    tuned Zenoh threads. ADR 0022 measured stalls of up to 10 seconds after a
    silent loss.

## 19. Changes that other records need

This document does not edit another file. One new ADR records the Core 2.0 scope
after the owner approves it. These records then change.

| Record | Change |
| --- | --- |
| [ADR 0004](../adr/0004-literal-inline-bounded-runtime-state.md) | Host storage is bounded heap storage. Devices stay inline. |
| [ADR 0008](../adr/0008-axoloty-1-cbor-extension-profile.md) | `axoloty/2` gets its own profile ADR. It drops the Coaty object fields. |
| [ADR 0009](../adr/0009-zenoh-carries-only-axoloty-1.md) | Superseded. Zenoh carries `axoloty/2` in Core 2.0. |
| [ADR 0010](../adr/0010-zenoh-supported-host-matrix.md) | The host matrix of section 13.1. |
| [ADR 0012](../adr/0012-approved-product-and-ownership-contracts.md) | The list of stable products changes. MQTT, the Coaty models, IO routing and SensorThings leave. |
| [ADR 0015](../adr/0015-axoloty-1-soft-state-presence.md) | `axoloty/2` has its own presence rules. |
| [ADR 0017](../adr/0017-configurable-payload-limits.md) and `AGENTS.md` | Declared receive limits, and different limits in one namespace. |
| [ADR 0018](../adr/0018-opt-in-root-zenoh-product.md) and `AGENTS.md` | `AxolotyZenoh` carries the profile of its release line. MQTT leaves the module list. |
| [ADR 0022](../adr/0022-zenoh-without-a-central-router.md) | A host without configuration is a peer with scouting. A new session reaches the runtime. |
| [ADR 0023](../adr/0023-field-limits-by-role.md) | The field limit of a typed value, after item 5 of section 18. |
| [ADR 0024](../adr/0024-zenoh-liveliness.md) | The token key adds the session number. |
| [ADR 0025](../adr/0025-zenoh-encryption-waits-for-devices.md) | Stays until goal 7 supersedes it. |
| [ADR 0027](../adr/0027-stable-zenoh-host-product.md) | Decide it on the Core 2.0 transport interface. |
| [ADR 0028](../adr/0028-host-keeps-leases-of-untracked-objects.md) | A kept `axoloty/2` lease holds the revision and the type. A reconnect no longer renews it without an Advertise. |
| [Versioning policy](../versioning.md#deprecation-policy) | A recorded exception names the seven symbols that 1.11.0 deprecated. |
| [Support matrix](../SUPPORT_MATRIX.md) | The platforms of section 13.1. |
| [Roadmap](../ROADMAP.md#explicit-non-goals) | Link admission enters the Core contract under goal 7. |

These measures of the goals need a precise reading.

- A device can keep no withdrawal record (rule L11). Equal traces of host and
  static runtimes must name the record capacity.
- The bytes of an object change in one frame only for an unchanged type.
- The conformance tests cover each active family, and they check that a receiver
  ignores `ASC` and `IOV`.
- A clock-only epoch limits the restart protection of the profile.

## 20. Qualification and order of work

**Draft.** The order follows the council draft and the
[gates](./axoloty-v2.md#what-gates-the-core-20-tag) of the goals.

1. The ordered feed, the initial state and bounded host storage.
2. The `axoloty/2` specification, the Core 2.0 API and the identity ADR.
3. A prototype of the profile on Zenoh between two hosts and the sensor. It tests
   this draft before the freeze.
4. The freeze of profile and API, after the review of section 13.3.
5. The host stack, with an upgrade plan for the Zenoh pin.
6. The quickstart on two computers, the inspector and the independent peer.
7. Device recovery, the hardware rig and protected links follow in 2.x.

Each fixture must show its result before the related claim.

| Fixture | Gate | Required result |
| --- | --- | --- |
| Late catalogue | 2.0 | Tracked objects appear at the start. The next refresh supplies content without a false edit. |
| Sibling after withdrawal | 2.0 | A participant withdraws the object with its own ID. Its other leased object stays in the feed. |
| Full lease table | 2.0 | Lost expiry coverage reaches each affected reader without another frame. |
| Queued refresh | 2.0 | Both commit orders, the exact limit, delayed decoding and a clock wrap give the stated state. |
| Vanished peer | 2.0 | A host test records the longest time for which a vanished peer stays reported as present. It reports the token path and the lease path apart. |
| Object replacement | 2.0 | Reordered revisions, withdrawal and recreation never remove a newer object. |
| Restart | 2.0 | Two starts in one millisecond, clock rollback and a failed store. |
| Lost withdrawal | 2.0 | The abandoned object expires while a sibling stays active. |
| Command ledger | 2.0 | Two providers, cancel races, bad replies and restarts. Count handler runs and effects apart. |
| Long Call | 2.0 | An addressed Call with a deadline of 3,600 seconds and a payload of 524,288 bytes: completed, cancelled, and cut off by the loss of its provider. |
| Native Update | 2.0 | One accepted Update runs one dispatch for each matching registration. |
| Trace parity | 2.0 | Host and static runtimes replay the golden corpus of `axoloty/2` with the same state, actions and rejections. |
| Consumer migration | 2.0 | The dashboard and Gnostic use no application correlation, waiter, recovery timer, polling loop or stream merge. Count each helper. |
| Typed contracts | 2.0 | Observation, response and request with a `Codable` value, unknown fields and a failed projection. |
| Queue failure | 2.0 | Each limit fails alone, also during silence. |
| Two computers | 2.0 | Two hosts with only a namespace find each other on a real local network and complete each family. |
| Embedded class | 2.0 | The class vectors pass. A Call to a sensor gets a refusal before admission. |
| Mixed limits | 2.0 | A sensor and a host with large payloads share one namespace. No frame above a declared limit reaches the sensor. |
| Quickstart | 2.0 | The example with three nodes runs on two computers from the written steps, on a clean machine. A provider that stops during a Call gives an unknown outcome. |
| Sensor on `axoloty/2` | 2.0 | The class vectors, the periodic Advertise and the stored epoch counter, within the budgets of section 17. |
| Independent peer | 2.0 | A peer from the profile alone, in CI for each release candidate and family. |
| Tooling | 2.0 | The inspector inspects real Zenoh. It and an application give the same conclusion. |
| Zenoh promotion | 2.0 | All five conditions of [#1278](https://github.com/phynics/axoloty/issues/1278), and an accepted ADR. |
| Device recovery | 2.x | Power cut and Wi-Fi retention with one recovery controller. |
| Rig from a clean clone | 2.x | 100 router outages with an early and a late observer. Wi-Fi and power cases. |
| Protected deployment | 2.x | Each topology, refused credentials with reasons on both sides, and replacement. |

Core 2.0 has one lifecycle entry, one publication path, one request path and one
ordered feed for each runtime role. A consumer imports no experimental symbol.
`axoloty-inspect` uses public interfaces and keys objects by source ID and object
ID. It shows incomplete evidence and lost expiry coverage. It needs new work,
because today it requires Core 1.x and links the MQTT product.

## 21. Facts and measurements that are missing

Nobody has evidence for these facts. Each related claim awaits it.

- Peer mode with multicast scouting on a real network with two computers. The
  tier tests run on one machine.
- The Zenoh tiers on Linux arm64, and a CI run on macOS arm64.
- How the pinned release returns own publications in client mode and with no link.
  One peer-mode test expects that a peer gets them.
- A subscription layout within the eight subscriber slots of the host façade.
- An exclusion of own publications at the origin, on the pinned `zenoh-c` and on
  `zenoh-pico` (rule I12).
- A host in router mode beside peers that joined without configuration, with one
  device as its client (rule J6).
- Flash wear and failure behavior of the epoch counter on a device.
- Route and payload byte counts. All `axoloty/2` counts are arithmetic.
- The sensor with a periodic Advertise and a second subscription within its limits.
- The effect of droppable frames on the 12-second stall.
- The physical sensor trial on Core 1.10.0.
- The catalogue cases of #1384 against rule 6 of section 4.
- The release of Zenoh that fixes 2910 and 2711.
- Zenoh access rules on the pinned `zenoh-c`, and certificates between multicast
  peers. Goal 7 needs them.

## 22. Where this draft comes from

A council of three seats wrote the base text in five rounds on 2 January 2027.
All three seats endorsed it with dissent. The owner then settled the scope of v2
in a series of questions. This draft applies those answers.

No seat reviewed the parts with the label **Draft**: the participation classes,
the family mask, the carrier and joining rules, the changed bodies of `DSC` and
`QRY`, the rules S16 and S17, and sections 17 to 21. One seat, Neon, then
reviewed the whole draft and reported 23 findings. This text applies them. No
seat saw the result. The record of the council holds each position of the seats.
