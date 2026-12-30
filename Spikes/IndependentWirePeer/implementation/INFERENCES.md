# Inferences: `axoloty/1` from its documents

Clean-room log. Entries I-01 to I-60 were written after reading every input and
before any code existed. Entries are never edited; later findings are appended
under "Addenda". "Code" names the planned location (`file: function`).

Document short names: **AX1** `docs/protocol/axoloty-1.md`, **CC3**
`docs/protocol/coaty-core-3.md`, **WC** `docs/wire-compatibility.md`, **WVM**
`docs/wire-value-mapping.md`, **CONF** `Packages/AxolotyZenoh/CONFORMANCE.md`,
**A08/A09/A15/A17/A21/A22** the ADRs.

Severity: **BLOCKS** a wrong guess stops messages being understood or delivered;
**BEHAVIOR** messages flow but the outcome differs; **COSMETIC** only names,
local reports or unreachable cases differ.

## Routes

### I-01 Which families carry a correlation ID (BLOCKS)
- Consulted: AX1 "Route layout": "the same one-way/two-way correlation rule". CC3 never states the rule or lists the families.
- Choice: ADV, DAD, CHN, ASC, IOV are one-way: a correlation ID is malformed. DSC, RSV, QRY, RTV, UPD, CPL, CLL, RTN are two-way: a correlation ID is required. Source: request/response pairs in CC3 "Event families", WC "the two one-way events ... (Deadvertise, Channel)", and **prior knowledge** of Coaty topics.
- Alternatives: optional correlation on some family.
- If wrong: the peer rejects the route.
- Code: `route.py: ONE_WAY`.

### I-02 Which event code belongs to which family (COSMETIC)
- Consulted: AX1 lists 13 codes and CC3 lists 13 names. No table joins them.
- Choice: by abbreviation and list order (CLL = Call, RTN = Return, RTV = Retrieve, CPL = Complete).
- If wrong: payload checked with the wrong schema. No real alternative exists.
- Code: `events.py: DECODERS`.

### I-03 Text form of `<sourceId>` in event routes (BLOCKS)
- Consulted: AX1 "Route layout" is silent. Only "Liveliness on Zenoh" says "the source UUID in lowercase", and only for the token.
- Choice: send lowercase hyphenated text; accept either case; compare as 16 bytes; reject anything that is not a UUID.
- Alternatives: uppercase (Swift and Coaty differ in habit); any non-empty string.
- If wrong: a case-sensitive peer treats token, route and own-echo as different sources, or rejects the route.
- Code: `route.py: parse_route, build_route`.

### I-04 Form of `<correlationId>` (BLOCKS)
- Consulted: AX1 and CC3 say only "ID". WC speaks of "three UUIDs" for application routes only.
- Choice: send a random lowercase UUIDv4. Accept any non-empty segment and echo it byte for byte in the response.
- Alternatives: reject a non-UUID; normalise case in the echo.
- If wrong: the peer rejects the Discover, or does not match the Resolve.
- Code: `route.py`, `peer.py: _on_discover, start_discover`.

### I-05 Namespace grammar (BEHAVIOR)
- Consulted: AX1 "Route layout" (silent); A08 "the same ... namespace rules ... as `coaty/3`", which CC3 does not state; WC "at most 64 UTF-8 bytes" is a sizing remark.
- Choice: one non-empty segment without `/ + # * $ ?` or control characters. No 64-byte limit, only the 256-byte route limit. No default: the CLI requires a value.
- If wrong: the peer refuses a namespace that I accept, or the reverse.
- Code: `route.py: check_segment`.

### I-06 Reserved characters in filters (BEHAVIOR)
- Consulted: WC "Profile event filters": "Reserved topic characters are rejected". The set is not listed. WC lists sets only for external routes.
- Choice: reject `/ + # * $ ?`, control characters and an empty filter. Spaces and non-ASCII are allowed.
- If wrong: one side rejects a channel or type name that the other allows.
- Code: `route.py: check_segment`.

### I-07 Extra colons in a filter (BEHAVIOR)
- Consulted: AX1: "A single colon always marks a core route, whatever name follows it."
- Choice: the filter is everything after the first colon. On ADV and UPD, a filter that starts with `:` is an object type. Later colons belong to the name. `CHN::x`, `CLL::x` and `ASC::x` are malformed. `ADV::` is malformed.
- Alternatives: any second colon is malformed.
- If wrong: names with a colon do not interoperate.
- Code: `route.py: parse_route`.

### I-08 Filter syntax of Channel (BLOCKS)
- Consulted: AX1: "ADV, UPD, CHN, CLL, and ASC require nonempty event filters". What a Channel filter names is not said.
- Choice: `CHN:<channelId>`, where the ID is the application's channel name, compared byte for byte. Source: **prior knowledge** of Coaty, plus WC "Sensor-ID Channel is a semantic event identifier".
- If wrong: readings are not seen.
- Code: `peer.py: publish_channel, _on_channel`.

### I-09 Core type for an application object type (BLOCKS)
- Consulted: WC "G4": "a `CoatyObject` of type `com.example.Device` produces `ADV:CoatyObject` and `ADV::com.example.Device`". AX1 names no list; WC mentions "the twelve core types" and does not list them.
- Choice: `coreType` is `CoatyObject` unless the object type is `coaty.<Name>`; then it is `<Name>`. Overridable with `--core-type`.
- If wrong: the Advertise goes to an unexpected core route. A receiver that compares only the payload `objectType` still works.
- Code: `peer.py: core_type_for`.

### I-10 Core route when the object has no `coreType` (BEHAVIOR)
- Consulted: AX1 CDDL has `? "coreType"`; no text says what route such an object gets.
- Choice: refuse to advertise it locally. Inbound: deliver, and do not compare route filter and payload.
- If wrong: a peer rejects a mismatch that I accept.
- Code: `peer.py: advertise, _on_advertise`.

### I-11 A foreign namespace or prefix (COSMETIC)
- Consulted: AX1 (silent); CONF classifies them for IOV only.
- Choice: ignore, not reject. Subscriptions exclude them anyway.
- Code: `peer.py: receive`.

## Checksum and Zenoh binding

### I-12 No complete checksum example available (BLOCKS)
- Consulted: AX1 "Checksum on Zenoh" sends the reader to CONF for "a complete example"; CONF points to `Resources/axoloty-zenoh-facade-v2.json`, which is not in the bundle.
- Choice: CRC over key bytes, `00`, payload, attachment[8:], verified only with the published check value for `123456789`.
- If wrong: every message is dropped by the peer.
- Code: `checksum.py`.

### I-13 Which key bytes the checksum covers (BLOCKS)
- Consulted: AX1: "the bytes of the key expression".
- Choice: UTF-8 bytes of the concrete key, without any Zenoh session namespace prefix; a receiver uses the key of the sample.
- If wrong: every message is dropped.
- Code: `checksum.py`, `agent.py: _on_sample`.

### I-14 An attachment shorter than 8 bytes, or empty (BEHAVIOR)
- Consulted: AX1: drop "a message whose attachment is not such a checksum"; also "accepts a message without an attachment".
- Choice: shorter than 8 bytes or another magic is dropped. A present but empty attachment is also dropped.
- Alternatives: an empty attachment counts as none.
- Code: `checksum.py: verify`.

### I-15 Order of checks on an inbound sample (COSMETIC)
- Consulted: silent.
- Choice: route length, checksum, route grammar, payload size, payload.
- If wrong: a frame with two faults gets another reason.
- Code: `peer.py: receive`.

### I-16 Subscriptions (BLOCKS)
- Consulted: CONF "Fixed subscriber and queue bounds": `axoloty/1/<namespace>/*/*` and `axoloty/1/<namespace>/*/*/*`. AX1 does not mention them.
- Choice: use these two for both roles.
- Code: `agent.py: _declare`.

### I-17 Publication QoS (BEHAVIOR)
- Consulted: `docs/transports/zenoh.md` is cited but missing. A15 mentions "`DROP` congestion control".
- Choice: `session.put` with DROP, default priority, not express, encoding `application/cbor`, default locality.
- If wrong: other loss behavior under load.
- Code: `agent.py: _publish`.

### I-18 Zenoh DELETE samples on event routes (COSMETIC)
- Consulted: silent. Choice: ignore and journal. Code: `agent.py: _on_sample`.

### I-19 When a client counts as disconnected (BEHAVIOR)
- Consulted: A15 names "the binding's one-second loss debounce"; A22: a client that lost its router "goes to `reconnecting`". No normative rule in AX1.
- Choice: connected means at least one router or peer link. It is polled every 100 ms without a debounce. Any zero reading suspends presence.
- If wrong: a flap shorter than 1 s suspends here and not in the reference. Nothing is visible on the wire except a repeated Advertise and Discover.
- Code: `agent.py: run`.

### I-20 Order at start (BEHAVIOR)
- Consulted: AX1: the token comes "before its first Advertise". The order of subscription and Advertise is not given.
- Choice: subscribe, token, Advertise, then readings. The observer subscribes, watches tokens, then sends Discover.
- Code: `agent.py: _declare`, `peer.py: transport_ready`.

## Liveliness

### I-21 Must the watcher ask for existing tokens (COSMETIC)
- Consulted: silent. Choice: subscribe to `axoloty/1-live/<ns>/*/*` with history on. Code: `agent.py: _declare`.

### I-22 Key forms that are ignored (BEHAVIOR)
- Consulted: AX1: ignores "a key with another form".
- Choice: the source must be lowercase UUID text and the epoch a decimal number in 1..2147483647 without sign or leading zeros.
- Alternatives: accept uppercase or `007`.
- Code: `route.py: parse_live_key`.

### I-23 Token loss while the own transport is down (BEHAVIOR)
- Consulted: AX1 says 2.5 s and nothing about suspension; A15 decision 7 (older than liveliness) says "Expiry is suppressed while suspended". ADR 0024, which decides liveliness, is missing.
- Choice: transport loss cancels all running 2.5 s timers. Token events during suspension start none. After the reconnect only a new loss event starts one.
- Alternatives: keep the timers and end leases after the reconnect if the token stays away.
- If wrong: a provider that died during the outage is reported at its lease end here, and earlier in the reference; or the reverse gives a false loss.
- Code: `peer.py: token_event, transport_lost`.

### I-24 Boundary of the 2.5 s (COSMETIC)
- Consulted: AX1 "within 2.5 seconds". Choice: ends at loss + 2500 ms exactly. Code: `peer.py: tick`.

### I-25 What a token loss applies to (BEHAVIOR)
- Consulted: AX1: "ends all leases with this source and epoch".
- Choice: evaluated at the end of the 2.5 s, including leases that began or were renewed in between. A refresh does not cancel the timer; only the token's return does.
- Alternatives: a refresh inside the 2.5 s proves life and cancels it.
- If wrong: a false loss of up to one refresh interval.
- Code: `peer.py: tick`.

### I-26 Token at shutdown (BEHAVIOR)
- Consulted: silent. Choice: Deadvertise first, then undeclare the token. Code: `agent.py: run`.

### I-27 Does an observer that advertises nothing declare a token (BEHAVIOR)
- Consulted: AX1: "A host with presence declares one ... before its first Advertise"; "A host does not have to declare one".
- Choice: no token for the observer. Code: `agent.py: _declare`.

## Presence

### I-28 How the owner epoch is chosen (BEHAVIOR)
- Consulted: AX1 gives only the range. A15: "per-process incarnation; changes on every start".
- Choice: `--owner-epoch`, else a random number in range. Receivers test only equality, not order.
- If wrong: a receiver that orders epochs would treat a lower one as stale.
- Code: `agent.py: main`, `peer.py: _on_advertise`.

### I-29 Refresh interval for a given lease (BEHAVIOR)
- Consulted: A15 decision 3: R = 10 s, L = 45 s, "keep `L = 4.5R`". Advice, not wire policy; AX1 is silent.
- Choice: R = floor(L / 4.5). Default lease 45000 ms.
- If wrong: more or fewer lost refreshes are tolerated.
- Code: `peer.py: advertise`.

### I-30 Refresh phase (COSMETIC)
- Consulted: A15 decision 4: derived "deterministically from the source and object identifiers"; the function is not given.
- Choice: phase = CRC-32C(source bytes + object bytes) mod R. The first Advertise is immediate, the first refresh at start + phase (a full R if the phase is 0), then every R.
- Code: `peer.py: advertise`.

### I-31 Re-announce of an application object after a reconnect (BEHAVIOR)
- Consulted: contradictory, see C-03. A15 host amendments: "Application objects re-announce at their unchanged phase". A22 item 11: "The runtime announces its objects again".
- Choice: re-announce at once with the same epoch; leave the phase unchanged.
- If wrong: one more or one fewer identical frame.
- Code: `peer.py: transport_ready`.

### I-32 Exact lease end (COSMETIC)
- Consulted: AX1 "after `lastSeen + leaseMs`"; A15 "arrives exactly at that boundary races".
- Choice: expired when now >= lastSeen + leaseMs. Code: `peer.py: tick`.

### I-33 A refresh after the lease end but before the expiry pass (BEHAVIOR)
- Consulted: A15 decision 4: "the processor stays passive".
- Choice: `receive` never expires anything. Such a refresh renews silently.
- Alternatives: expire first, then announce.
- If wrong: a loss and return pair is reported, or not. Not visible on the wire.
- Code: `peer.py: _on_advertise`.

### I-34 Same epoch with another `leaseMs` (BEHAVIOR)
- Consulted: A15 table: "Renew `lastSeen` and the declared lease". AX1 is silent.
- Choice: a silent renew that stores the new lease. Code: `peer.py: _on_advertise`.

### I-35 A repeated unleased Advertise (BEHAVIOR)
- Consulted: AX1: "rejects an unleased repeat of an unleased entry as `duplicate`". CC3: "Each valid peer `ADV:<coreType>` delivers one Advertise, including an unchanged repeat". WC limits the CC3 rule to `coaty/3`.
- Choice: AX1. Code: `peer.py: _on_advertise`.

### I-36 Does a Resolve create or renew a tracked entry (BEHAVIOR)
- Consulted: silent. Only Advertise is described as tracking; the Resolve CDDL has no lease fields.
- Choice: no. After a late join, an object is *known* through Resolve and *tracked* from the next refresh. The two are journaled separately.
- If wrong: loss between the Resolve and the first refresh is or is not reported.
- Code: `peer.py: _on_resolve`.

### I-37 Is tracking limited to the observed object type (BEHAVIOR)
- Consulted: AX1 "Bounds" speaks of all objects; "the receiver compares the `objectType` in the payload".
- Choice: track every peer object, deliver only the matching ones. Expiry of a non-matching object is journaled with `observed: false`.
- Code: `peer.py: _on_advertise`.

### I-38 Unleased peers at a transport loss (COSMETIC)
- Consulted: A15 decision 7: "discards unleased peers as today". Whether this is reported is not said.
- Choice: discard with a local `discarded` action, no loss event. Code: `peer.py: transport_lost`.

### I-39 Slot for a new local object in a full table (COSMETIC)
- Consulted: A21 decision 2: unleased first, then least recently heard, lowest slot breaks ties. Among several unleased peers the rule "heard least recently" may or may not apply.
- Choice: the lowest slot among the unleased. Code: `peer.py: advertise`.

### I-40 Lease field checks on a full table, or on the object-type route (BEHAVIOR)
- Consulted: AX1: on the object-type route "The range of its lease fields is not checked." The both-or-neither rule is not mentioned there.
- Choice: no check of the lease fields at all on the object-type route. On the core route always, also when the object is not tracked.
- Code: `peer.py: _on_advertise`.

### I-41 `null` in a lease field (BEHAVIOR)
- Consulted: A15: "a non-integer ... value" is `malformedPayload`; WC: "Explicit `null` remains absent for the data fields whose existing contract treats null as absent", without a list.
- Choice: `null` is malformed. Code: `events.py: lease_of`.

## Payload rules

### I-42 Which other fields treat `null` as absent (BEHAVIOR)
- Consulted: the WC sentence above; AX1: "present `privateData` and `error` values are objects".
- Choice: `null` is absent for every optional field except Associate's three and the lease pair. Required fields reject `null`.
- Alternatives: reject `null` everywhere.
- Code: `events.py: opt`.

### I-43 Objects without `objectId` outside Advertise (BEHAVIOR)
- Consulted: AX1 requires it only for Advertise; the CDDL marks it optional; `resolve-minimal` and `channel-minimal` have none.
- Choice: accept in Channel and Resolve. Code: `events.py`.

### I-44 Fields that a sent object needs (BLOCKS)
- Consulted: the CDDL marks `objectId`, `objectType`, `coreType` and `name` optional. Only `objectId` is required by text.
- Choice: always send all four. Source: **prior knowledge** that Coaty objects require them.
- If wrong: nothing is lost by sending more. If omitted, a typed receiver could refuse the object.
- Code: `peer.py: advertise`.

### I-45 Content of a reading (BEHAVIOR)
- Consulted: silent; it is application data. AX1 only gives the Channel envelope.
- Choice: `{"object": {objectId, objectType: "<type>.Reading", coreType: "CoatyObject", name, "sequence": n, "value": number}}`. The object ID is new for each reading. The observer reads `sequence` if it is an integer and otherwise reports the raw object.
- If wrong: a peer cannot find the number, but gets the event.
- Code: `agent.py: Provider`, `peer.py: _on_channel`.

### I-46 UUIDs in application fields (BEHAVIOR)
- Consulted: AX1 "Writers emit a UUID as tag 37", but `discover.objectId` is text. Other fields of an object are `any`.
- Choice: only `objectId` and `objectIds` are tagged. My objects carry no other UUID.
- Code: `peer.py`.

### I-47 `discover.objectId` as tag 37 or as non-UUID text (BEHAVIOR)
- Consulted: "UUID representation": "Readers accept both"; "Two field forms": "a plain text UUID string"; the CDDL: `tstr`.
- Choice: send lowercase text. Accept text and tag 37. Non-UUID text is accepted and matches nothing.
- Alternatives: reject with `malformedUUID`.
- Code: `events.py: decode_discover`.

### I-48 Uppercase UUID text (COSMETIC)
- Consulted: "canonical 36-byte hyphenated text string"; case is not mentioned.
- Choice: accept both cases, send lowercase. Code: `cbor.py: parse_uuid_text`.

### I-49 `objectIds` elements that are not UUIDs (BEHAVIOR)
- Consulted: contradictory, see C-05. AX1: "non-empty strings or UUID items".
- Choice: accept any non-empty text; it matches nothing. An empty array is accepted and delivered.
- Code: `events.py: decode_deadvertise`.

### I-50 How a responder matches a Discover (BEHAVIOR)
- Consulted: silent. AX1 gives only the shape, and `discover-full` sets all four fields at once.
- Choice: every present field must match: `externalId` equals the object's `externalId`, `objectId` equal, `objectTypes` contains the type, `coreTypes` contains the core type. An empty Discover matches everything. An empty list matches nothing.
- Alternatives: **prior knowledge**: CoatyJS restricts the allowed combinations and treats them as alternatives; an empty Discover may be invalid.
- If wrong: missing or unexpected Resolves.
- Code: `peer.py: matches_discover`.

### I-51 What the observer's Discover asks (BEHAVIOR)
- Consulted: silent. Choice: `{"objectTypes": [<type>]}` only. Code: `agent.py: Observer`.

### I-52 One Resolve per object, and its content (BEHAVIOR)
- Consulted: the CDDL has one `object`; `relatedObjects` is not explained.
- Choice: one Resolve per matching own object, `{"object": ...}` only, on `RSV/<responder source>/<correlation of the request>`. No lease fields.
- Code: `peer.py: _on_discover`.

### I-53 Lifetime of a Discover (BEHAVIOR)
- Consulted: CC3: open "until cancellation, deadline or transport reset". No default deadline. WC mentions 5 s for one device test. A22 item 11: a new link "sends its open Discover requests again", without saying whether the correlation is new.
- Choice: 5000 ms. Transport loss drops the request. After a reconnect a new Discover with a new correlation ID is sent.
- If wrong: a slow Resolve is refused. Both correlation policies look valid to a responder.
- Code: `peer.py: start_discover, transport_lost`.

### I-54 A repeated Resolve (COSMETIC)
- Consulted: A22 item 12: drop it "if the same host already sent the same object for this request"; CC3: Resolves "each deliver".
- Choice: key (source, objectId) per request; the repeat is ignored. Without an objectId it is delivered. Code: `peer.py: _on_resolve`.

### I-55 Own echoes (BEHAVIOR)
- Consulted: AX1: "Local request echoes are ignored"; A15: the owner's echo is `duplicate`; CC3: a Deadvertise echo "still reaches observers". Nothing about a Channel or Resolve echo.
- Choice: as written; a Channel echo is delivered if the channel is observed; a Resolve is judged by its correlation only.
- Code: `peer.py`.

## CBOR

### I-56 Non-text keys in nested maps (BEHAVIOR)
- Consulted: contradictory, see C-01.
- Choice: accept text, byte-string and integer keys below the root and reject duplicates; reject other key kinds as `cborUnexpectedMajorType`. The root accepts text only.
- Code: `cbor.py: _map`.

### I-57 Unsorted maps (BEHAVIOR)
- Consulted: AX1 lists sorting under writer rules and rejects only unsorted maps above a work limit; WVM: "Ascending map-key order is a writer rule, not a reader rule".
- Choice: accept unsorted maps. The work limits (16,777,216 units, 1,048,576 bytes) are not implemented: a hash set does the check, and AX1 says that "only frames above the default capacity can reach" it. How a unit counts for CBOR is not defined.
- Code: `cbor.py: _map`.

### I-58 Names of unlisted error reasons (COSMETIC)
- Consulted: AX1 "Error model". No name for trailing bytes, a root map with more than 24 keys, or wrong field kinds; f8 00..17; additional information 31 on major types 0, 1, 6 and 7.
- Choice: `trailingBytes`, `tooManyFields` (own names), `malformedPayload`; f8 always `cborUnsupportedSimpleValue`; 31 on 0, 1, 6, 7 `cborInvalidAdditionalInfo`.
- Code: `cbor.py`.

### I-59 Content of tag 1; integer range; tag 37 anywhere (BEHAVIOR)
- Consulted: AX1 names tag 1 "Epoch-based date/time" without a content rule. `integerOverflow` is named without a range. WC: "the skip path also verifies that tag 37 wraps exactly a 16-byte byte string".
- Choice: tag 1 may wrap any item. Integers use the full CBOR range -2^64..2^64-1. Tag 37 is checked wherever it occurs.
- If wrong: a value outside Int64 is refused by one side only.
- Code: `cbor.py: _item`.

### I-60 NaN and float width (COSMETIC)
- Consulted: AX1: "shortest lossless width of single or double".
- Choice: NaN is `fa7fc00000`; infinities and negative zero are single. A float read as half is written as single. Integral floats stay floats.
- Code: `cbor.py: encode`.

## Contradictions between documents

- **C-01** Non-text map keys. AX1 "Deterministic encoding" rejects duplicate "text, byte-string, and integer keys" and AX1 "Error model" rejects a non-text key only at the "top-level". WVM says of a "Map with non-text keys": "the `axoloty/1` reader rejects it", and "the profile rejects non-text keys". See I-56.
- **C-02** `objectId` in Advertise. The CDDL has `? "objectId"`, and the goldens `advertise-minimal`, `-full`, `-lease` and `-refresh` have none. AX1 below the CDDL: a missing `objectId` is rejected. So four of the five Advertise goldens are frames that every receiver must reject, including both presence goldens.
- **C-03** Re-announce after a reconnect: A15 (application objects wait for their phase) against A22 item 11 (announces its objects again). A22 claims that no ADR is superseded. See I-31.
- **C-04** `privateData`: `any` in A15's CDDL, `object` in AX1's.
- **C-05** `objectIds`: `[* uuid]` in the CDDL and "a text string that is not a canonical UUID, is rejected as `malformedUUID`", against "any `objectIds` array of non-empty strings". See I-49.
- **C-06** Transport loss: CC3 ends requests at "transport reset", A22 item 11 sends open Discovers again. A22 speaks of links and CC3 of resets; for a client the two coincide.
- **C-07** ADR 0015 still rejects Zenoh liveliness and says that a local insert may evict only while suspended. The first is overridden by AX1 and the missing ADR 0024, without a note in ADR 0015; the second by A21, which says so.
- **C-08** A08 calls the CDDL-level fields "unchanged" from `coaty/3`; the golden family `ioState` (three cases) has no CDDL, no route and no event code. WC calls it "an internal API, not a wire publication", yet it is in the frozen wire corpus.
- **C-09** CDDL for `retrieve` has a mandatory `objects`, while the reader "also accepts the legacy `object` field". Intentional, but the CDDL alone rejects such a frame.

## Missing inputs

- **M-01** `Packages/AxolotyZenoh/Sources/AxolotyZenohContract/Resources/axoloty-zenoh-facade-v2.json`: the only complete checksum example. The most important gap (I-12).
- **M-02** ADR 0024 (Zenoh liveliness): behavior under suspension and reconnect (I-23).
- **M-03** `docs/transports/zenoh.md`: QoS, session and reconnect settings (I-17, I-19).
- **M-04** `docs/API.md`: object limits, request delivery, deadlines (I-53).
- **M-05** The pinned CoatyJS reference, which CC3 calls "normative" for payload semantics ("Inherited"): Discover matching, required object fields, the correlation rule, core type names (I-01, I-09, I-44, I-50).
- **M-06** ADR 0002, 0011, 0012, 0019, 0023, `docs/versioning.md`, `docs/embedded-consumer-contract.md`, `docs/testing.md`, `docs/migration/coaty-parity.md`, and the protocol trace corpus: cited, not needed here.

## Statements that need the Swift code

- **S-01** AX1 "Bounds" gives sources such as `WireBufferConfig.maxTopicLength` and `RuntimeCapacities.protocolMaximumObjects`. The values are stated, so only the names are opaque.
- **S-02** "as if they had expired", "returns `.ignored`", "`.accepted` with zero actions": outcome names of an enum that no document defines as a whole.
- **S-03** "the data fields whose existing contract treats null as absent" (WC): the contract is only in the DTO code (I-42).
- **S-04** The work-limit unit for CBOR maps: "For JSON, a unit is one byte that is read again". CBOR is not defined (I-57).
- **S-05** The twelve core types are referred to and never listed.
- **S-06** The refresh phase hash (I-30) and the "one-second loss debounce" (I-19).

## Addenda

(Appended after implementation started.)

### I-61 Does a refresh also use the object-type route (BEHAVIOR)
Added while designing `peer.py`, before running anything.
- Consulted: AX1 "Advertise on two routes" speaks of "an Advertise"; A15 "a refresh carries the complete object". Neither names the routes of a refresh.
- Choice: a refresh is an Advertise, so it goes to both routes, core first.
- If wrong: one unneeded frame per refresh, or an old receiver without it.
- Code: `peer.py: _advertise_frames`.

### I-62 Time between Deadvertise and session close (BEHAVIOR)
Added while designing `agent.py`, before running anything.
- Consulted: silent.
- Choice: publish the Deadvertise, wait 200 ms, undeclare the token, close the session. Without a link no Deadvertise is sent, and that is journaled.
- If wrong: a clean stop looks like a loss after 2.5 s.
- Code: `agent.py: run`.

- **To I-19** (first loopback run): Zenoh's `routers_zid()` and `peers_zid()` do not list a client that is linked to a listening peer. The check now asks for any open transport. For a client of a router the meaning is unchanged. The guess itself stands.

The following choices were already in the code and were found in a self-review after the loopback tests, before any contact with another implementation.

### I-63 Must a provider advertise an Identity object (BEHAVIOR)
- Consulted: AX1: "With a `RuntimeIdentity`, the host supplies ..."; "Without identity metadata there is no will." So an identity seems optional. No document says whether a peer expects one.
- Choice: none is sent. Only the one object is advertised and withdrawn.
- If wrong: a peer that lists participants by identity does not show the provider.
- Code: `agent.py: Provider.start`.

### I-64 Readings from a source that is not tracked (BEHAVIOR)
- Consulted: silent. Choice: a Channel event is delivered whether or not its source has a live lease, and it does not renew a lease.
- Alternatives: any message from a source proves that it is alive.
- If wrong: an observer reports a loss while readings still arrive.
- Code: `peer.py: _on_channel`.

### I-65 Readings while disconnected (COSMETIC)
- Consulted: silent for application data; A15: do "not refresh while reconnecting".
- Choice: none is produced or queued, and the number does not advance. A gap in the numbers therefore means loss.
- Code: `agent.py: Provider.tick`.

### I-66 Discover without a Resolve (BEHAVIOR)
- Consulted: silent. Choice: one Discover per connection, no retry.
- If wrong: a lost Discover is healed only by the next refresh.
- Code: `agent.py: Observer.connected`.

### I-67 A checksum attachment on a non-`axoloty/1` route (COSMETIC)
- Consulted: AX1: "drops a message whose checksum does not match" (no route limit) and "On another route, it accepts a foreign attachment".
- Choice: `AXC1` with a wrong CRC is dropped on every route. The first version checked `axoloty/1/` routes only; corrected in the self-review. Such routes are never subscribed here.
- Code: `checksum.py: problem_with`.

### I-68 End of `--duration-s` (COSMETIC)
- Choice: the provider withdraws as it does on SIGTERM. Code: `agent.py: run`.

- **Correction to `peer.py: _on_discover`** (self-review): it also ignored a foreign Discover that reused one of my correlation IDs. WC ignores by *source* only, so that condition is removed.
- **To I-26, I-62**: my loopback tests show the Deadvertise arriving before the token loss, for a client that closes after 200 ms. Only between my own agents, without a router.
- **To C-02**: confirmed by test. `advertise-minimal`, `-full`, `-lease` and `-refresh` decode and re-encode byte for byte as CBOR, but fail the Advertise rule.
- **To I-60 and the value mapping**: every golden matches its JSON partner. `iovalue-bytes` needs a guess that the manifest flag `jsonSurrogate` means "hex text" there; for the two presence cases the same flag means "plain JSON of the same value". No document defines the flag's two meanings.
