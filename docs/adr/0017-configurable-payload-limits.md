---
status: accepted
---

# Frame capacity for common and hosted communication

> **Public API superseded.** [ADR 0019](./0019-small-payload-limit-api.md)
> supersedes the public shape of hosted admission, the capacity diagnostics and
> the status of the framed static runtime. The limits, budgets, isolation and
> qualification rules below are unchanged.

The owner accepted the amended design on 2026-12-19 in
[#1085](https://github.com/phynics/axoloty/issues/1085). At acceptance,
Core 1.2.0 capped frames at 2,048 bytes. Hosted capacity and
isolation require the binding and deployment evidence described below.

## Historical evidence

The following evidence comes from the original proposal. Gnostic now pins Axoloty 1.2.0 and also ships opt-in Zenoh under Gnostic ADR 0022. The original MQTT measurements still need transport-specific retesting. #1088 has since closed.

Every Axoloty payload is limited to 2,048 bytes, on the host and on the device.
The limit was chosen to keep parser, protocol-state, retained-action, and
transport storage finite on ESP32-class devices
([`wire-compatibility.md`](../wire-compatibility.md), "Decision: Axoloty 2 KiB
payload ceiling"). Coaty and CoatyJS define no such limit.

[Gnostic](https://github.com/phynics/Gnostic) is a hosted consumer with no
embedded participant, and the limit breaks it in normal use
([phynics/Gnostic#751](https://github.com/phynics/Gnostic/issues/751)):

- A Turn prompt is capped at 1,400 bytes, so that the value fits one
  1,800-byte budget plus its envelope. ACP clients add about 5 KB of context
  to each message, so every Turn fails
  ([phynics/Gnostic#747](https://github.com/phynics/Gnostic/issues/747)).
- Diagnostics snapshots fail once a Runtime has about nine Timelines
  ([phynics/Gnostic#752](https://github.com/phynics/Gnostic/issues/752)).
- Turn results and Workspace tool output are truncated at the bound.
- ACP content blocks such as images cannot fit at all
  ([phynics/Gnostic#731](https://github.com/phynics/Gnostic/issues/731)).

Gnostic runs the host runtime over `MQTTBinding` with the default capabilities,
so it uses `coaty/3` JSON. It sets `protocolMaximumPayloadBytes` to
`WireBufferConfig.maxPayloadSize` and cannot set it higher.

The firmware side has a related request.
[phynics/axoloty-embedded#154](https://github.com/phynics/axoloty-embedded/issues/154)
asks for 8,056-byte frames on ESP32-C6 while the node's own I/O values stay
below 512 bytes.

### Evidence labels

The original source evidence uses these labels.

- **source**: read from the code at `9a7733cb`, with a file and line.
- **derived**: arithmetic from stated assumptions or from source figures.
- **assumed**: a value nobody has checked for this ADR.
- **issue**: quoted from a linked issue; not reproducible here.

The original proposal did not run code.

### Where the original baseline enforced the ceiling

The limit appears in two forms. Some sites **check** a payload against a
limit. Others **size storage** by the limit. Only the processor and its host
caller take the limit as a parameter. Every other site reads the global
constant (source).

| Site | Form | Limit used |
|---|---|---|
| `ProtocolProcessor` inbound and outbound (`ProtocolProcessor.swift:304`, `:690`, `:752`) | check | parameter `maximumPayloadBytes`; the host passes `protocolMaximumPayloadBytes` (`AxolotyRuntime.swift:128`) |
| `RuntimeCapacities` (`AxolotyRuntimeConfiguration.swift:77`) | check | rejects any value above `WireBufferConfig.maxPayloadSize` |
| `WireReader` JSON and CBOR initializers (`WireReader.swift:296`, `:336`, `:389`), `isValidJSONValue` (`:453`) | check | global constant |
| `ProtocolProcessor.validatePayload` (`:1355`), through `codec.reader` | check | global constant, a second time after the parameter check |
| `CBORReader` string default (`CBORReader.swift:72`), `WireValueReader` (`:195`, `:231`), `OwnedWireDataValidation` (`:13`), `ObjectPredicate` (`:470`) | check | global constant |
| External I/O admission (`AxolotyRuntime.swift:1136`), `validateRuntimeTransportMessage` (`ExternalIoRoute.swift:111`), last will (`AxolotyRuntimeTransport.swift:76`) | check | global constant |
| Workspace reader (`WireReader.swift:340`) | check | requires `capacity >= maxPayloadSize + 8`, whatever the frame length |
| `OwnedWireEvent.encodedBytes`, `RuntimeWirePayload.encode` (`RuntimeSupport.swift:72`, `RuntimeWirePayload.swift:196`), `OwnedWireData` (`:259`) | storage | allocates a zeroed array of the full limit, encodes, then trims |
| `RuntimeWirePayload.swift:309` | storage | stack `InlineArray<2048, UInt8>` |
| `Object<S>`, `DynamicObject` (`TypedObject.swift:148`, `:154`) | storage | `<2048, 24>` inline |
| I/O values and endpoints (`IoContracts.swift:257-340`, `IoEndpointDefinitions.swift:173`, `:176`) | storage | `<2048>` inline |
| Zenoh façade slots (`axoloty_zenoh.h:82`, `axoloty_zenoh_session.c:15-22`), `ZenohFrameStorage` (`:6`), `ZenohBindingConfiguration` (`:116`) | storage and check | 2,048 literal, on the host path too |
| `EmbeddedWireParserWorkspace` (`WireParserWorkspace.swift:56`) | storage | 2,056 |
| `ProtocolRetainedRouteStorage` (`ProtocolBufferConfig.swift:12`) | storage | 2,048 route bytes for the static sink; equal to the payload limit only by coincidence |

Copies on the host receive path are exact-length (source). MQTT copies the
payload with `Array(info.payload.readableBytesView)`
(`RuntimeMQTTClient.swift:193`). The host action sink retains borrowed actions
and reports `maximumPayloadBytes == Int.max` (`ProtocolActionSink.swift:82`),
and handlers receive exact-length `[UInt8]` copies (`ByteSlice.swift:199`).
Each nested JSON re-parse makes another padded copy of the nested length plus
eight bytes; CBOR makes none.

### Transports (source unless marked)

- **MQTT.** `mqtt-nio` 2.13.0 (`Package.resolved:14`), with no version passed
  to its configuration (`RuntimeMQTTClient.swift:76`), so MQTT 3.1.1, the
  library default. The binding checks no payload size on publish or on
  receive (`MQTTBinding.swift:269`, `:509-542`). MQTT 3.1.1 has no Maximum
  Packet Size negotiation. A broker that discards an oversized PUBLISH does so
  without telling the sender.
- **Brokers.** The in-process test broker has no size cap beyond the MQTT
  varint maximum (`MQTTPacket.swift:89-125`). The Mosquitto configurations in
  the repository set no `message_size_limit` or `max_packet_size`, so
  Mosquitto's defaults apply. Those defaults were not checked (assumed: no
  limit below the protocol maximum).
- **Zenoh host.** zenoh-c 1.10.0. The façade gives each subscription four
  fixed slots of 2,048 payload and 256 key bytes, and copies each sample into
  a slot. Larger samples are dropped and counted. The session sets no batch or
  fragmentation options, so zenoh-c defaults apply (assumed: large messages
  are fragmented by Zenoh and are not the binding limit).
- **No transport declares a payload limit.** `AxolotyRuntimeTransport` exposes
  capabilities and a wire profile only (`AxolotyRuntimeTransport.swift:89-199`).

### Constraints

- `WireBufferConfig.maxPayloadSize`, `maxTopicLength`, and
  `EmbeddedWireParserWorkspace` are frozen 1.0 symbols
  (`docs/api/core-1.0-public-symbols.json`). Firmware sizes buffers from them,
  for example `withUnsafeTemporaryAllocation(capacity: maxPayloadSize)` in the
  embedded smoke agent. Changing their value is a breaking change for those
  consumers, even though the signatures stay the same.
- `coaty/3` is sealed ([ADR 0002](./0002-seal-coaty-core-profile-3.md)). It
  gains no fields, so a `coaty/3` peer cannot declare anything about itself.
- `axoloty/1` accepts additive, ignorable envelope fields
  ([ADR 0015](./0015-axoloty-1-soft-state-presence.md),
  [ADR 0008](./0008-axoloty-1-cbor-extension-profile.md)). Shipped decoders
  ignore an unknown Advertise envelope field (ADR 0015, Claim 3).
- Host and static profiles share one wire and protocol path. A protocol rule
  lives in `AxolotyProtocol`, never only in a runtime.
- Portable state is finite. Saturation is structured and atomic.

## Decision

### Computing environments and frame capacity

ESP32-class devices use fixed runtime composition and caller-owned or static
storage. Hosted Linux, macOS and Windows applications use asynchronous
execution and bounded dynamic storage. Each platform and transport needs its
own qualification. Both runtime classes use the production codec and processor
defined by [ADR 0012](0012-approved-product-and-ownership-contracts.md).

Frame capacity is the maximum complete encoded protocol payload a composition
admits, including the envelope and excluding route and packet overhead. Wire
syntax has no universal payload ceiling. A valid frame can exceed a
composition's capacity. Distinguish that case from malformed data, unsupported
encoding or operation, transport rejection, saturation and unknown delivery or
execution outcome. Check arithmetic, offsets, lengths, conversions and
allocations for overflow and representability.

| Standard composition | Embedded | Hosted | Encoded payload |
| --- | --- | --- | ---: |
| Common communication environment | Yes | Yes | 2,048 bytes |
| Hosted communication environment | Outside the standard profile | Yes | 67,108,864 bytes |

All publications in the common environment, including discovery, responses,
advertisements and telemetry, obey the common limit before publication. A
hosted environment assumes compatible receivers and transport deployment.
Reachability and Identity advertisements provide no evidence of hosted capacity.
Compatible compositions may set other finite capacities. A participant below
2,048 bytes does not satisfy the standard common capacity contract, and that
contract concerns capacity alone. Route capacity remains 256 bytes.

Existing 1.x initializers, firmware constants and storage contracts retain
their current behavior. `WireBufferConfig.maxPayloadSize == 2048` remains the
legacy default and constrained storage bound. An additive opt-in host
configuration provides hosted capacity after qualification. A 64 MiB logical
value may encode to more than 64 MiB after escaping, base64 and the envelope.

### Traffic isolation

Use independent immutable runtime compositions in deployment-owned namespaces.
The existing route grammar and wire profiles remain in force. Verify actual
MQTT filters and Zenoh key expressions, including profile-wide and wildcard
interests, discovery, responses, associated I/O and external routes, and
subscription restoration. Identify any bypass and fix it or exclude that
composition from support. An embedded participant needs defensive oversized
receive rejection within its storage budget even in an isolated deployment.

A hosted process can opt into both environments through separate instances
once transport ownership and lifecycle are qualified. Each instance owns its
own request ledger, subscription tokens, presence, pending calls, object state
and transport lifecycle. The application owns any identity or authority
relationship between objects it advertises in both. There is no automatic
forwarding, duplication or bridge. Large broadcasts in a mixed-capacity
namespace are outside the initial qualification. Separate namespaces are the
first deployment to qualify. [#1124](https://github.com/phynics/axoloty/issues/1124)
compares that composition with shared-namespace rejection, carrier-selective
delivery, and common discovery with selective hosted routes. Measure receiver
memory and discovery completeness for each candidate. For inbound traffic,
application event selectors run after carrier delivery. Capacity declarations need
separate evidence that the carrier restricts the intended audience.

Peer declarations are optional future work in #1092. A demonstrated need for
directed larger responses, mixed receive capacities or discovery of nonstandard
compositions can justify a separate additive `maxPayloadBytes` decision in
`axoloty/1`. Track undeclared capacity separately, scope learned declarations to
valid presence and incarnation, expire them with presence and reject conflicts
atomically. Declarations grant neither authentication nor delivery guarantees.
`coaty/3` remains sealed. Runtime class stays off the wire.

### Codec and storage

`AxolotyWire` owns syntax, configured validation and caller workspace contracts.
Readers, writers and nested validators share the applicable frame limit.
Separate input length from parser workspace and avoid full-frame stack scratch
and repeated full-frame copies on the host. Preserve the 256-byte route bound,
documented CBOR depth of 32, 24 indexed top-level fields, supported syntax and
object-model capacities. Verify the depth implementation under #1106 and
measure cumulative nested-validation cost before claiming large-frame support.

`AxolotyProtocol` owns shared admission, interpretation and normalized actions.
It remains allocation-free. The static runtime owns fixed storage. Frame,
parser, retained-action, endpoint value, pending I/O, route and protocol-state
storage have independent requirements. Preserve
`StaticRuntime<capacity, payloadCapacity>`. If an independent dimension needs a
new type or composition API, review an additive migration under #1094 against
the 8,056-byte frame and sub-512-byte local value requirement in
[axoloty-embedded#154](https://github.com/phynics/axoloty-embedded/issues/154).

### Hosted admission

The host runtime owns scheduling, allocations and admission. The reference
configuration caps a frame at 64 MiB. Ingress and outbound each have an
initial budget of 64 frames and 128 MiB of retained bytes. Use the RSS and
control-path measurements in #1090 to tune these budgets.
Allocate according to actual length.
Grow an encoder from small storage with checked arithmetic and a finite limit.
Reserve count and bytes before ownership or copying where possible. A 128 MiB
budget can hold at most two 64 MiB allocations before other charges. Charge
distinct owned copies and account once for shared storage. Return reservations
on completion, rejection, encoding or allocation failure, cancellation,
disconnect and teardown.

Trace ownership across transport callbacks, queues, codec and parser, retained
actions, handlers, event streams, encoder and transport handoff. Specify
which reservation follows each retained allocation. Account for replayable local presence advertisements, offline operation
records, pending outbound effects and per-subscriber copies, even when they
outlive the queue that created them. Bound scratch and transient copies
separately where they fall outside those budgets. Document
transport-owned buffers and application data retained after explicit delivery.
Measure peak process RSS, including these costs. Queue limits do not specify
total RSS. Preserve structured saturation, expose capacity rejection through
additive diagnostics and retain uncertainty about accepted operations.
Reconnect does not authorize resending accepted request operations when their
delivery or execution may have occurred. Keep intentional one-way queue
recovery and ADR 0015 presence refresh under their own lifecycle rules.

### Transport qualification

A binding declares its supported payload capacity. Validate known mismatches
before startup and document lower broker, router and deployment limits.
Binding capability alone does not establish remote capacity.

- MQTT carries sealed `coaty/3`. Qualify the pinned MQTT client with a broker
  configured for 64 MiB payloads plus topic and packet overhead. Investigate
  rejection before full packet assembly. A post-receive check bounds the
  Axoloty-owned copy only. If the client assembles oversized packets first,
  document deployment restrictions and upstream or adapter remediation.
- Zenoh carries native `axoloty/1` and remains experimental. Qualify the
  pinned Zenoh implementation with #1093. The host façade needs owned samples
  or equivalent actual-length storage and explicit C and Swift lifetime rules
  across admission, defragmentation, queueing, polling, cancellation and
  teardown. Measure transport storage and qualify platform support separately.
- Firmware qualification belongs to axoloty-embedded. Confirm the transport
  can reject an oversized inbound frame without full hosted-size receive or
  reassembly. Record deployment constraints where the carrier cannot do that.

Transport-native fragmentation stays transport-owned. Axoloty adds no protocol
fragmentation. Applications own logical resources and their transfer lifetime.

## Compatibility and evidence required

The six frozen Core products, 1.x defaults, embedded consumer contract, golden
wire corpus and existing profile semantics remain binding. Changes to stable
entry points must be additive under [versioning](../versioning.md) and update
the API baseline when implemented. Gnostic and axoloty-debug consume released
APIs. Release qualification must match the selected transport.

- Exercise JSON and CBOR at 2,048 and 2,049 bytes on legacy compositions, and
  67,108,864 and 67,108,865 on the hosted composition. Use valid large text or
  byte strings, nested payloads, structural violations, malformed values and
  overflow boundaries. Rejected input leaves state unchanged. Compare
  host/static traces on overlapping supported operations and rerun live CoatyJS
  interoperability and the golden corpus.
- Qualify an 8 MiB encoded-frame increment before qualifying the 64 MiB
  reference. Measure small allocations, count and byte saturation, reservation
  cleanup, concurrent ingress and egress, handler and event-stream lifetimes,
  sustained mixed traffic, teardown, transport retention and peak RSS. Include
  small responses, presence, cancellation and shutdown during large transfers.
  Use measured progress to decide whether scheduling changes are needed.
- Qualify two hosted and two constrained participants, with one hosted
  application explicitly in both environments. Exercise common discovery,
  presence, request/response and telemetry, hosted large traffic, oversized
  send and receive rejection, independent correlation, reconnect and no
  cross-environment delivery. Qualify MQTT and Zenoh where supported. Device
  evidence includes ESP32 stack, static storage, heap and carrier behavior
  during concurrent hosted traffic.

## Sequencing and approval

[#1085](https://github.com/phynics/axoloty/issues/1085) owns the decision and
evidence checklist. #1088 closed with #1120 and tests at 600 and 2,048 bytes.
#1089 extends shared validation, then #1090 adds hosted ownership and admission.
#1091 and #1093 qualify their bindings independently after shared prerequisites.
[#1124](https://github.com/phynics/axoloty/issues/1124) owns isolation evidence
for the two-environment claim. #1094 is
separate from hosted adoption and #1092 is exploratory. Gnostic adoption and
release scope are recorded in
[phynics/Gnostic#751](https://github.com/phynics/Gnostic/issues/751).

The additive API, memory policies and deployment assumptions for each
transport require independent architecture review and owner approval.
The original 256 KiB ceiling, count-only budgets
and a required peer-capacity slice would make hosted adoption depend on embedded
constraints or extra protocol state. The two environments preserve
constrained operation without those requirements.
