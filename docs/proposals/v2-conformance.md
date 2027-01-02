# Axoloty v2 conformance cases

The [v2 goals](./axoloty-v2.md) name the outcomes. These 40 cases define
what the 1.x trials expect. The timing example follows from the specified inputs.
Record actual runtime and device results in the [owning issues](../ROADMAP.md).

## Test method

Inject clocks, correlations, transitions, queue limits and reader pauses.
Use millisecond times and list inputs in local commit order. Log each input,
its receipt and commit, disposition, ordered actions, retained state, slots,
bytes and high-water marks. Drain one synchronous action batch before the
next operation. Compare with each expected result and across runtime profiles.
Two runtimes agreeing on the wrong result fails.

Put shared cases beside the [existing traces](../../Tests/AxolotyTests/ProtocolTrace/).
Run both host and static requester and responder roles where supported.
Use host fixtures for scheduling, application policy and transport faults.
A synthetic static responder can exercise operations the stock sensor
does not subscribe to. Label those results separately.

## Shared protocol rules

These rules come from the v2 specification of 27 December 2026. Cases P1–P7,
B1–B4 and S1–S7 test them. Core 1.10.0 shipped the exact Discover matcher
([#1379](https://github.com/phynics/axoloty/issues/1379)) and the check of
every generated route and envelope
([#1380](https://github.com/phynics/axoloty/issues/1380)).

### Declare the communication environment

Record the wire profile, transport and version, topology, namespace, roles,
operations, selectors, numeric ranges and presence policy at both ends. Specify each
direction's maximum **encoded envelope** and **route** in bytes, plus value
storage, object slots, actions, pending requests, queue counts, retained
bytes and clock service intervals. The [sensor configuration](./v2-sensor-trial.md#configuration)
uses `axoloty/1` CBOR on Zenoh, 512 envelope bytes and 128 route bytes.

| Participant | Sends | Must handle |
| --- | --- | --- |
| Reference sensor | Primary and alternate Advertise, Resolve, Channel | Discover by exact type list |
| Each host observer | Discover | Primary Advertise, matching Resolve, Channel and any valid withdrawal |
| Separate parity fixtures | Both directions of the tested exchange | The declared capabilities of that fixture, with presence explicitly enabled for leased cases |

Use fixed-width wire ranges independent of native integer size. Check
conversion before narrowing. A value outside the operation's range cannot
wrap, truncate or partially change state. [Test target widths](#target-integer-width)
before advertising the same range on both targets.

Validate known mismatches before startup. Report the unsupported capability
or the resource, required amount and available limit locally. Unknown peer
capacity remains unknown. Keep larger traffic in another namespace and give
exact external IO routes distinct names because they
[bypass namespace matching](../API.md#namespace-isolation).
There is [no capacity negotiation](https://github.com/phynics/axoloty/issues/1092#issuecomment-7945157671).

For an opt-in constrained deployment, preflight **every** generated route
and envelope, including lifecycle announcements, both Advertise routes,
replies and repetitions. Admit the whole operation or reject it before
mutation or publication. No partial emission, displaced peer or stranded
request on refusal. A subsequent transport failure can still interrupt
transmission. The current [host topic setting](../../Source/Runtime/AxolotyRuntimeConfiguration.swift#L61-L66)
limits ingress. Enforcing a deployment's outbound limit is additional work.

Reject oversized input before copying it into runtime storage. Count a
carrier drop where the carrier discards it. Where the processor sees a
rejection, compare its structured result and unchanged state. Both paths
must deliver zero application values for that frame.

### Answer the same Discover

The common responder offers one object by exact `objectTypes` membership.
The host can request the type and restrict which sources and objects it
accepts locally. That restriction cannot direct the wire request.

1. Validate the route, correlation, envelope and field kinds with the
   selected wire codec. Preserve the profile's normal handling of unknown
   data. A malformed envelope takes the existing rejection path.
2. For this responder require `objectTypes` alone among the
   [four selectors](../../Packages/AxolotyWire/Sources/AxolotyWire/WireDTOs.swift#L307-L331).
   An empty array has no match. An absent list, `coreTypes`, `objectId`,
   `externalId` or a combination is outside this offer. Reject an unsupported
   local request before sending. On receipt leave unsupported forms to an
   explicitly registered handler, if any. Never answer only part of a filter.
3. Visit the entire array within the frame bound. More than 512 entries
   or a non-text element anywhere invalidates the typed match.
   Compare complete decoded UTF-8 bytes, case sensitive, without Unicode
   normalization. Scan without allocating a table of offsets or copying
   every string.
4. One or more hits cause **one** Resolve per delivered request for the
   offered object, using the request correlation and the responder's source.
   A repeated request can earn another answer. A mismatch, unsupported form
   or invalid list produces zero replies from this offer.

The shared matcher belongs in `AxolotyProtocol` over `AxolotyWire` readers.
Return match, no match, unsupported selector or invalid list before
running any responder. The binding maps the Discover interest to its
subscription grammar. The application supplies no wildcard string.
Follow the [optional-field rules](../../Packages/AxolotyWire/Sources/AxolotyWire/WireDTOFields.swift#L23-L33).
For example, `objectTypes: null` supplies no list. A valid list alongside
`objectId: null` still selects by type.
Keep raw delivery, typed registration priority, busy-handler behavior and
[existing ID-only dispatch](../../Source/Runtime/AxolotyRuntimeRequestMatching.swift)
intact. Keep any wider sensor support, including core-type lookup, as an
explicit separate offer with its own tests. Review changed firmware reply
counts before replacing the shipped responder.

### Preserve existing protocol decisions

- Use [ADR 0021](../adr/0021-untracked-objects-on-axoloty-1.md) when the
  table fills. A new peer is delivered even without a slot. A new local
  object may replace an unleased peer first, then the least recently heard
  leased peer, breaking ties by lowest slot. All local means refuse.
- On `axoloty/1` with presence enabled, an accepted renewal of a held lease
  under the same owner epoch can update the processor with zero deliveries.
  A tracked unleased object can have a repeated Advertise rejected as a
  duplicate. The secondary object-type route alone cannot substitute for the
  [primary Advertise](../../Packages/AxolotyProtocol/Sources/AxolotyProtocol/ProtocolProcessor.swift#L589-L599).
- Keep [soft-state presence](../API.md#soft-state-presence) opt-in.
  Displacement, lease expiry and the first return to an empty slot leave
  Associate rows intact. On an owning withdrawal or replacement of a held
  endpoint, [preserve a row](../protocol/coaty-core-3.md#event-families)
  if another active record still names that ID. A reset clears associations.
  `coaty/3` has no lease expiry.

The static runtime calls this processor synchronously, drains each bounded
batch and copies only what survives the call. The host owns values before
crossing isolation. Neither an adapter nor the device loop implements its
own protocol decisions.

## Shared decisions

Use the [sensor values](./v2-sensor-trial.md#configuration) unless a row
overrides them. `T` is `axoloty.sensor.Node`. Use a valid primary route,
fresh UUIDs, one exact-type offer and no raw fallback in the matcher cases.
Count typed answers separately from protocol deliveries.

| ID | Stimulus | Expected result |
| --- | --- | --- |
| P1 | Discover `[T]` before and after Advertise. Repeat with `["other", T, T]`. | One Resolve for each delivered request, correct source, object and correlation. Discovery does not require an earlier announcement. |
| P2 | Request `[]`, `[T + "Extra"]`, a prefix, a case variant and a name containing `T` in the middle. | Zero typed replies for each. |
| P3 | Request `[T, 42]` or `[[T]]`. Then supply a scalar instead of an array, malformed text or a truncated envelope. | No typed reply even after an early hit. An invalid array member can reach raw delivery. Reject wire-invalid envelopes at the profile boundary. |
| P4 | Omit selectors, supply a null list, ID alone, `coreTypes` alone, or combine `[T]` with a different ID or `externalId`. | Zero from the narrow offer. A null ID alongside `[T]` gives one reply. Unsupported local requests fail before admission. Repeat with wider registrations to preserve their own dispatch. |
| P5 | Run the equivalent JSON matcher where supported with `axoloty.sensor.\u004eode`. Send an unknown permitted field alongside `objectTypes`. | Decoded exact match, one reply. Preserve raw fields and the pinned CoatyJS behavior. No JSON dependency in the CBOR image. |
| P6 | Send secondary `ADV::T` first, then the primary and another copy of the primary. | Secondary ignored. One new object. A held unleased duplicate on CBOR is rejected. A held same-epoch managed refresh is accepted silently. Compare legacy JSON counts separately. |
| P7 | Open a Discover, then respond with the wrong reply family, unknown correlation, correct correlation, and again immediately after cancellation. | `correlationMismatch`, `correlationMismatch`, one delivery, then `duplicate` while the cancelled ID is retained. The slot is reusable. |

For P3, isolate the [host's list limit](../../Tests/AxolotyTests/Runtime/AxolotyRuntimeContractResponderTests.swift#L523-L542)
from the sensor's byte limit. Use a 2,048-byte CBOR fixture with `T`
followed by 511 one-byte names. Expect one typed reply. Add one more name
and expect zero. In a separate control with a raw registration, preserve
the [existing fallback and priority](../../Source/Runtime/AxolotyRuntimeRequestMatching.swift#L28-L62).

### Byte and action boundaries

Use ASCII and 36-byte UUIDs. Count UTF-8 route bytes without a terminator.
For `axoloty/1/axoloty-embedded` the expected lengths are 104 for Discover
and Resolve, 79 for `ADV:CoatyObject`, 88 for `ADV::axoloty.sensor.Node`,
83 for `CHN:sensor-readings` and 67 for Deadvertise.

| ID | Construction | Expected result |
| --- | --- | --- |
| B1 | CBOR map with only `objectTypes`. `[T]` uses 34 bytes. Add one 475-byte text entry, then try 476 bytes. | 512 bytes yields one reply. 513 exceeds the deployment limit. A long unrelated name must be skippable without truncating it to a match. |
| B2 | Build a valid Discover with 40 and 41 ASCII namespace bytes in separate fixtures. Keep both full UUIDs. | A 128-byte route fits. A 129-byte route fails constrained preflight. No valid Discover fits the second environment. Reject a declared discovery role there at startup. |
| B3 | Use the sensor namespace and a noncanonical object type of 59 then 60 ASCII bytes. Pre-fill the table with a replaceable peer. Repeat the fitting case with room for one action only. | The primary is 79 bytes. The secondary is 128 then 129. Admit both publications or neither. Both refusal cases preserve the peer, correlations and previous state. |
| B4 | Inject each over-limit case past sender preflight. Follow B1 with a short valid Discover. For B2 use a Channel with a one-byte filter in the same namespace. | Zero application delivery or state change on the offending input. The control succeeds. The Channel route is 94 bytes in the 41-byte namespace. |

For the 41-byte control start a Channel-only composition. Inject Discover
through a test adapter without declaring it as a supported role.
Exercise distinct admission points. In a constrained adapter reject routes
over 128 bytes before runtime admission. Record the carrier
counter or local capacity error. The [ordinary static path](../../Packages/AxolotyStaticRuntime/Sources/AxolotyStaticRuntime/StaticRuntimeCore.swift#L113-L137)
defaults to 256. A processor-only control parses at 256 then supplies
`maximumTopicLength = 128` to [processing](../../Packages/AxolotyProtocol/Sources/AxolotyProtocol/ProtocolProcessor.swift#L577-L588)
and expects `capacityExceeded` at 129. Parsing directly at 128 instead
produces [`malformedFrame`](../../Packages/AxolotyProtocol/Sources/AxolotyProtocol/ProtocolFrame.swift#L73-L83).
Do not compare rejection codes across different admission points.

Measure both directions. Keep the [existing maximum-route probe](https://github.com/phynics/axoloty-embedded/blob/11869a8/Tests/embedded/frame-probe.mjs#L212-L258)
for robustness. Its padded correlation and junk payload cannot prove that a
valid boundary request succeeds.

### Target integer width

Run an additional portable processor case on actual 32-bit and 64-bit
targets with Associate enabled, two foreign endpoints and an otherwise
valid, classified route. For `updateRate` in milliseconds expect acceptance
at 0, 2,147,483,647, 2,147,483,648 and 4,294,967,295. Expect
`malformedPayload` and no mutation for −1 and 4,294,967,296.

Follow each refusal with a valid control on the same processor. For each
accepted rate, also check that the borrowed and owned forms preserve the
interval on re-encoding. Repeat with a local actor and verify the stored rate
and the external route activation. See [#1385](https://github.com/phynics/axoloty/issues/1385)
for the inputs and the [32-bit migration guidance](../wire-compatibility.md#associate-update-rate-on-32-bit-targets)
for the receiver behavior.

Associate is outside the [CBOR-only sensor surface](../protocol/axoloty-1.md#cbor-only-consumers).

### Presence and object slots

Extend the [capacity](../../Tests/AxolotyTests/ProtocolTrace/ObjectCapacityTraceParityTests.swift)
and [presence](../../Tests/AxolotyTests/ProtocolTrace/PresenceTraceParityTests.swift)
checks. For P6's managed variant and every leased case, enable presence
on both sides with `axoloty/1`. Use a 45,000 ms lease. For one-row cases
set the object limit to one and retain at least two action slots. Increase
the object and action limits together for larger batches. Use the shared
processor for IO cases outside the static profile's registration surface.

| ID | Stimulus | Expected result |
| --- | --- | --- |
| S1 | Lease X, occupy its only slot with a local object, then stop all input. Repeat with the B3 refusal. | Success leaves no X row to expire. Refusal retains X. No synthetic withdrawal. A later running snapshot distinguishes the rows. |
| S2 | Fill every slot locally. Receive X twice, withdraw a local object, then receive X again. | Three deliveries with tracking false, false, true. Another local object while all rows are local fails atomically. One current key, zero edits on unchanged refreshes. |
| S3 | Fill with one unleased and two leased peers. Insert new local objects, first with unequal last-heard times and then with ties. | Unleased victim first, oldest leased next, lowest slot on a tie. A local refresh never evicts another peer. |
| S4 | Accept X at 0 and renew under the same epoch at 10,000 with `leaseMS = 45,000`. Check expiry at 45,000, 54,999 and 55,000. | No edit or new delivery on renewal. Only the last pass removes X. Check the expiry, even when generation stayed constant on renewal. |
| S5 | Suspend twice with one leased peer, one unleased peer, a pending request and an association. Resume twice. | One interruption. Clear request, association and unleased peer. Retain leased row, rebase once and gain no fresh evidence. Repeat with a hard reset and expect no retained peer. |
| S6 | Create an Associate row, expire its leased endpoint, then receive the first return. Repeat with displacement. Finally replace a held incarnation, send an owning withdrawal or reset in separate runs. | The route survives the loss and first return. A relevant replacement, withdrawal or reset releases it under the existing rules. |
| S7 | Two sources use the same endpoint ID. Withdraw from one, mixing the UUID, a repeat, an opaque string and another owned UUID. Separately signal loss of an old epoch after a newer start. | One raw delivery. End each listed key of that source once. Keep the shared endpoint's association. An old host-loss epoch leaves a newer lease alone. An epoch-free Deadvertise cannot distinguish starts. |

## Host observation and recovery

Replay against the public API first. Record any unobservable fact explicitly.
A partial result is useful evidence for the [next design decision](./v2-plan.md#delivery-order).

| ID | Stimulus | Expected result |
| --- | --- | --- |
| W1 | Register, answer before the submission call returns, then advertise. Reverse arrival order. Include identical object IDs at two sources. | No lost first response. Two keys. Repeated answers from one source update its entry only. A Resolve alone has no tracking or lease assertion. |
| W2 | Hold the reader. At the same clock tick expire X then re-announce it. Reverse commit order with an old timer. Repeat across UInt32 wrap. | Local order wins. A delayed notice or superseded timer cannot remove the newer entry. A real later withdrawal still applies. |
| W3 | Queue an Advertise and a valid Resolve. Interrupt before draining, reconnect, start a new round, then drain the old events. | One invalidation. Old results cannot heal it, even if `collect` reports its limit. A genuine new silent renewal can revalidate a known lease only. A new watch starts empty. |
| W4 | Deliver a different type under a new epoch for a known key. Try an old round's Resolve. Repeat with a withdrawal instead of replacement. | End old membership, fence same-round replies for that key. Other keys remain eligible. A fresh round can supply provisional evidence. |
| W5 | Receive a reading at 0, apply at 8,000 with a 6,000 ms horizon. Also try no reading, wrong source, wrong ID, malformed value, valid Resolve and one full clock wrap after stale. | An overdue reading is immediately stale. Missing first data triggers once at its own deadline. None of the other inputs makes data fresh. |
| W6 | End a round at 5,000. Receive at 4,999 and commit at 5,000 or 5,001. Then commit at 4,999 and finish decoding at 5,001. Finally reset during that decode. | Late commits do not qualify. The timely commit can count in its own round despite late decoding. After reset it cannot refresh the new generation. Preserve existing `collect` behavior. |
| W7 | Combine stale, reconnect and manual triggers. Try three five-second rounds with no answers. Return fresh data without a link event at 15,001. Repeat with the reading at 14,999. | Starts at 0, 5,000 and 10,000. One unresolved result at 15,000. Start one new episode at 15,001 or 15,000 respectively. Exhaustion cannot swallow the pending trigger. No retry per reading. |
| W8 | Send one valid answer then a later conflicting answer under another source. Include an unknown schema version and unknown fields. | Keep both provenances. A failed projection leaves usable raw evidence where structurally valid. No automatic authority choice or lost fields. |

For W4 also replay a withdrawal **before** the first announcement, as in
the [boot-time will scenario](https://github.com/phynics/axoloty-embedded/issues/151).
Expect no new key and no completed exchange. The later Advertise must
still be eligible. This is a host ordering check. The
[decision to keep both MQTT profiles](https://github.com/phynics/axoloty-embedded/issues/163)
allows the firmware regression to proceed separately.

### Saturation and teardown

| ID | Stimulus | Expected result |
| --- | --- | --- |
| L1 | With one unread slot, pause the reader, commit two relevant batches and stop sending. Repeat with byte or key capacity plus one and a multi-ID withdrawal too large for the remaining slots. | No partial batch. Drop unread work for the failed watch. Its next read gets exactly one terminal gap, then end. A separately reserved reader continues. |
| L2 | Give two paused watches local space and one remaining shared reservation. Deliver the same payload to both. Separately fill one scoped collector and running runtime ingress. | Older watch retains the value. Newer gets a shared-budget gap. A collector counts the drop and returns an incomplete sample. Running ingress overflow terminates the runtime. Record shared allocations and logical reservations separately. |
| L3 | Stop, close, cancel or fail during an open Discover, pending repetition, blocked read and retry wait. Race cancellation with the last reply. | One terminal outcome. After quiescence all resources return to the pre-watch baseline with no further traffic. Include [open Discover payloads and deduplication state](../../Source/Runtime/Executor/ProtocolExecutor+Links.swift#L223-L260). |
| L4 | Pause one source while another keeps answering. Repeat an open Discover with more than 256 distinct keys. | No cross-source freshness. Accept duplicate deliveries beyond the runtime's repeat cache without duplicate catalogue entries. Expose truncation or loss. |
| L5 | A wrong-type Resolve has the expected source and object. Add a link, repeat the open Discover, then deliver a valid same-key answer. | A suppressed answer supplies no evidence. Same-ID repetition changes neither deadline nor attempt count. A valid answer to the next fresh round succeeds. Count actual sends. |

## Catalogue timing

For [Gnostic #917](https://github.com/phynics/Gnostic/issues/917) run a
one-peer model and a full host fixture. Use 256 processor slots, at least
257 matching peer objects and enough watch capacity to hold all test keys.
Start with a 512-key projection, 32 unread changes and 16 MiB of variable
storage for this synthetic test with envelopes up to 2,048 bytes. Charge
runtime scope storage separately within the
[shared hosted limits](../../Source/Runtime/RuntimeRetention.swift#L7-L19).
Use paced inputs first, then a burst test. Repeat with real consumer
limits and payloads before accepting a migration.

For the timing cases protect one target X from unrelated activity. No
other tracked identity for X, no early host-loss signal, no useful Resolve,
no delayed packets and no reconnect unless specified. The lease is 45 s,
the maximum healthy inter-arrival time 10 s. Measure from loss to removal
from Gnostic's **active catalogue**. Hiding a live provider even briefly
fails the stronger proposed test. Merely labeling a dead entry uncertain
while leaving it active also fails.

| ID | Input | Required observation |
| --- | --- | --- |
| G1 | X dies just after an Advertise at 0. Displace X at 30 s. Free the local slot before the next sample. Drop the final advisory event in a separate expiry run. | Remove within 55 s of death, including when the table never samples full. A fresh 45 s timer at displacement gives 75 s and fails. |
| G2 | Renew silently at 10, 20, 30 and 40 s. Displace at 44 s. Deliver the next untracked refresh at 50 s. Repeat with re-admission. | Continuous visibility and zero content edits. A timer based only on public delivery at 0 removes a live X at 45 s. |
| G3 | Read while stopped, running empty, with managed and unmanaged rows, then across reconnect. Change Y during every read. Remove and re-admit X between reads. | Distinguish unavailable, empty and managed. Apply only current keys, without starving X on changes to Y. Identical endpoint snapshots can hide intervening transitions. On offline, follow the catalogue rule below. |
| G4 | Use a Resolve-only object, and separately a live responder that answers at least every 10 s. Then stop answers. | No assumed lease. Apply the chosen provisional horizon to that key. A validated answer can protect a responsive provider. Merely sending Discover every 10 s offers no such protection. |

Continuous visibility applies while the observer remains connected. On
[Gnostic's offline transition](https://github.com/phynics/Gnostic/blob/e04b645f317ccfa9cea34fec5b31d9ce8401b11f/Tests/GnosticCoreTests/ZenohCompatibilityTests.swift#L365-L382)
empty the active catalogue. Retain only uncertain history in the watch.
Reacquire a healthy provider from fresh evidence after reconnect. Merely
resuming an epoch or seeing a retained lease cannot make it eligible.

### A deadline that snapshots alone cannot guarantee

**G8 is required before removing the fallback.** Put X in the only slot
available to a peer. Use [50 ms expiry ticks](../../Source/Runtime/AxolotyRuntime.swift#L180)
at the indicated phase. The [sweep](../../Source/Runtime/Executor/ProtocolExecutor+Presence.swift#L293-L317)
removes elapsed rows. An outbound [local Advertise](../../Packages/AxolotyProtocol/Sources/AxolotyProtocol/ProtocolProcessor.swift#L1234-L1289)
can take such a row first. Times below are milliseconds from the initial
receipt. Processing is immediate.

| Time | A, lost | B, healthy | Keyed observation |
| --- | --- | --- | --- |
| 0 | X advertises | X advertises | Advertise, tracked and managed |
| 1 | X dies | X stays up | None |
| 5,010 through 35,010 every 10,000 | Silent | Four same-epoch renewals | Same row, no new delivery |
| 44,975 | Sweep before deadline | Sweep before deadline | Same row |
| 45,010 | Overdue, still held | Another silent renewal | Same row |
| 45,015 | Local object takes X's slot | Local object takes X's slot | Same local receipt, X absent |
| 45,025 | Nothing to expire | Nothing to expire | No expiry |
| 55,001 | Removal due | Must stay visible | Still indistinguishable |
| 55,010 | Silent | Next refresh, now delivered | First different keyed evidence |

Every read of the proposed tracking rows, every delivered Advertise and
every expiry agrees through the deadline. The [presence diagnostic](../../Source/Runtime/Executor/ProtocolExecutor+Ingress.swift#L136-L141)
also requires a delivery. Faster reads cannot separate these inputs.
Aggregate received-frame counts are unkeyed. As a control, add a second
slot and a leased peer Y from another source at time zero. In A send Y's
renewal in place of each hidden X renewal. In both runs renew Y two
milliseconds later. Equalize frame lengths. Y is newer in both, so X
still loses its slot.

An offline timing model produced the same result for 1,081 pairs of clock
phases. To reproduce it, let the first sweep after 45,000 be at
`45,000 + s` for each integer `s` from 1 through 49. For each integer
`k` from 2 through `s − 2`, put B's first renewal at `5,000 + k` and
the displacement at `45,001 + k`. The last renewal precedes displacement,
which precedes the sweep. The first different delivery is at
`55,000 + k`, always later than 55,001. This checks the arithmetic and
event order, independently of a Swift runtime test.

### What to try if the stronger test fails

First measure the approved snapshot. Protect a currently managed row.
After first observed absence, allowing a healthy peer one refresh before
removal can cost up to `45 s + E + P + 10 s + A` from death. Here `E` is
the maximum lateness of an expiry pass, `P` time to observe the absence,
and `A` remaining delivery and application delay. The nominal tick is no
upper bound. The 55 s target leaves no slack for those three delays.

If a bound on **validated answers** suffices in Gnostic, record the bound
and the narrower claim. Keep the lease-only failure visible. If the strict
case matters, try this smaller experiment before a new notification, subject
to a separate decision.

- During an uninterrupted attachment, a host-only test read adds one bit
  per managed row. It tells whether a genuine renewal or initial Advertise
  committed during the preceding 20 seconds. Rebased clocks never qualify.
- On a true result requested at monotonic time `q`, actual evidence is at
  least as recent as `q − 20 s`. Protect visibility until at least
  `q + 25 s`, the lower bound plus 45 s. Take the maximum with the existing
  protection deadline and any direct evidence plus 45 s. Never treat `q`
  itself as the receipt. Require a current read before removal.
- Assume usable samples at most one second apart, at most one second from
  request to sample, and healthy renewals at most ten seconds apart. Just
  before displacement the latest sample is true and its request is at most
  two seconds old. That leaves at least 23 seconds of protection. The next
  visible refresh needs at most 11 seconds including a one-second projection
  delay. Direct delivery covers displacement before the first sample.
- For death at `d` with no late arrivals every such deadline is at most
  `d + 45 s`. Require `E + P + A <= 10 s` in the experiment. Vary the
  phases and fail closed on lost timing bounds or an unavailable read.

This protects visibility in the stated fixture. It cannot recover the exact
last renewal, promise a full lease after an unseen renewal or order identity
loss against a returning Timeline. Do not infer the bit from a processor
generation or a resume timestamp. Keep the fallback during evaluation.

### Consumer regressions

- **G5.** Recreate [late identity expiry](https://github.com/phynics/Gnostic/issues/933).
  Observe a sibling at ordinal 100, identity loss at 200 and a new Timeline
  at 201. Pause the reader. Apply Gnostic's policy when the delayed loss is
  reconciled against newer evidence. Keep the Timeline and remove stale
  siblings. No new provider-wide termination rule follows from this race.
  Repeat with genuine provider loss and no return. End affected Turns once.
  Include identity lifecycle input even when searching for only three
  application types. No 500 ms ordering delay.
- **G6.** Expire [18 providers with a 16-event aggregate buffer](https://github.com/phynics/Gnostic/issues/917#issuecomment-8108160373).
  Install provider-specific interest before dispatch. Every affected
  operation must learn its own loss or explicit gap. After a
  [missed return](https://github.com/phynics/Gnostic/issues/917#issuecomment-8107006761)
  reconcile a new operation against current evidence. Keep interrupted
  operations terminal.
- **G7.** Start a Workspace sweep, receive a newer advertisement, then an
  older Resolve. Preserve the [Workspace generation check](https://github.com/phynics/Gnostic/blob/e04b645f317ccfa9cea34fec5b31d9ce8401b11f/Sources/GnosticCore/Services/NetworkCatalog.swift#L253-L282).
  Use the ordered round start as the cut. Start a manual lookup during the
  sweep. Preserve its [one-second ambiguity window and three-second total budget](https://github.com/phynics/Gnostic/blob/e04b645f317ccfa9cea34fec5b31d9ce8401b11f/Sources/GnosticCore/Runtime/WorkspaceService.swift#L15-L22)
  with a separate bounded request if necessary. Keep Query filters and
  paging. Submit 257 distinct answers, then test a dropped reply. A bounded
  collection cannot certify that all providers replied.
- **G9.** Supply a matching answer for one object while a sibling from the
  same provider renews silently. Preserve provider activity and the healthy
  sibling. Do not refresh that sibling's own lease or data from the answer.
  An explicit sibling withdrawal still applies. Distinguish the last
  object being withdrawn from the last live lease expiring.

## Commands and compatibility

See the [two-provider trial](./command-recovery-trial.md) for the ordered inputs,
per-provider counts and release comparisons.

Use hosted Call and Update fixtures. Count invocations and actual effects
at **each** provider. Verify pre-admission refusal yields zero invocations.
After admission, let two matching providers act, discard all replies and
reconnect. Expect unknown execution and zero extra invocations. Repeat with
one source accepted by the caller, a remote error, a malformed return and
cancellation racing with a valid response. A filter controls which answer
counts. A noncanonical dual-route Update may invoke one handler twice.
A reconnect must add zero invocations to that original count.

For each unchanged profile, exchange supported messages with a 1.8.0 peer
and with the release immediately preceding the candidate, in both directions.
Keep [wire compatibility](../wire-compatibility.md) checks, legacy raw
dispatch and external-route isolation. Record intentional changes in
application answers independently from raw protocol delivery counts.
