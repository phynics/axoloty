# Axoloty v2 specification

**Goals adopted on 27 December 2026.** [Epic #1381](https://github.com/phynics/axoloty/issues/1381)
tracks the work. The [roadmap](../ROADMAP.md) and accepted ADRs govern
releases. The requirements below describe what the trials must prove.
Public APIs, wire changes and device qualification require separate decisions.

A developer leaves a dashboard running while a sensor goes away and comes
back. The dashboard shows when the last reading arrived, whether the sensor
answered a new search and what Axoloty last knew about its tracking slot.
If a command reply goes missing, recovery never submits the command again.

## What would make v2 successful?

1. **Hosts and small devices agree through failure.** Given the same
   supported inputs, clock and limits, both make the same protocol decisions.
   After each of 100 router outages, a running Linux dashboard and a new
   observer each have 90 seconds to rediscover an ESP32-C6 and receive
   three fresh readings.
2. **Applications can delete recovery code.** A caller describes an interest
   and its budgets once. Axoloty handles matching, request lifetime, local
   ordering and rediscovery. The dashboard uses one reader. Gnostic can
   remove its table checks and ordering delay. In the connected catalogue
   trial it removes a lost provider within 55 seconds and never hides a
   healthy one.

The [1.x assessment](./v1-assessment.md) finds strong evidence for shared
processing and weaker evidence for these two outcomes. Both must pass.
The hardest case is a provider that renews silently. A lost provider and
a healthy one can produce [identical tracking reads](./v2-conformance.md#a-deadline-that-snapshots-alone-cannot-guarantee)
until the removal deadline. The trial deadlines are targets for
these deployments only.

Use v2 as the goal for the next generation of applications. Keep the
two wire profiles and try compatible improvements in 1.x first.
A separate implementer and a possible native successor have their own
[decision points](./v2-plan.md#version-and-scope-decisions).

| To decide | Read |
| --- | --- |
| What an implementation owes a caller | This specification |
| Which work to start, stop or ship | [Delivery plan](./v2-plan.md) |
| How to test the rules, including the 55-second limit | [Conformance cases](./v2-conformance.md) |
| How to run and judge the device trial | [Sensor trial](./v2-sensor-trial.md) |

## What the application owns

The following is pseudocode. The device supplies storage, a clock and a
polling loop. The host uses one scoped reader. The application chooses the
source, interprets the value and decides whether stale data is usable.

```text
sensor = object(type = "axoloty.sensor.Node", id = provisionedID)
device.offer(sensor, discoverBy = objectTypes)
device.publish("sensor-readings", reading)

interest = discover(sensor.type).accept(sourceID, sensor.id)
                               .read("sensor-readings", decodeReading)
host.withWatch(interest, limits = dashboard, policy = recoverSensor) { changes in
    for change in changes
        dashboard.apply(change)
}
```

An application owns durable data, conflict resolution, access decisions,
provider choice and reconciliation of side effects. No watch replicates a
catalogue, chooses an authority or forwards between wire domains.

## Shared protocol requirements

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
wrap, truncate or partially change state. [Test target widths](./v2-conformance.md#target-integer-width)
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

## What a tracking read can establish

The [decision on Core #1371](https://github.com/phynics/axoloty/issues/1371#issuecomment-8115689280)
approves a later **prototype**. Keep `RuntimeEventContext.isTracked` for
1.9.0. It describes a delivered peer Advertise at its commit. Other events
have no such flag. A separate displacement notification is deferred.

The proposed `AxolotyRuntime.peerTrackingSnapshot()` reads all active
peer rows in one executor turn. Each row gives source, object and whether
the processor manages its lease. The result includes the transport epoch.
Outside `running` return `nil`. An empty running result means zero
tracked peers. A row can still be awaiting an
expiry pass. No row gives a last receipt time, object payload or history.

Use one read at a time. Capture the runtime, attachment, transport epoch
and a revision for each key being checked. Discard the whole result after
an attachment or epoch change. Otherwise apply it only to keys whose
revisions still match. Include removal and re-creation in that comparison.
Retry skipped keys together. Traffic on Y must never postpone a decision
on X. A missing key establishes only that it had no slot at that instant.
It cannot prove withdrawal, expiry or death. Never start a new lease at
read time. Keep Gnostic's existing fallback until integration proves the
[catalogue cases](./v2-conformance.md#catalogue-timing).

## Proposed host watch

This is the target for two consumer experiments. It requires evidence that
today's separate streams can lose. Start with existing scopes and the
tracking read. If a case fails, isolate the missing fact before proposing
a runtime change. No public watch type or additional product is approved.

### Registration and order

A watch borrows a running runtime. Its interest contains a finite list of
exact types, optional source and object restrictions and, for a single
sensor, one exact Channel with a reading decoder. A catalogue can also ask
for identity lifecycle events for sources it observes. These name
`(source, source)` and count against the same limits.

Register one reader, its limits and all inputs together before submitting
Discover. Refuse the entire registration if it cannot fit. Start empty at
that local commit. A pre-existing row cannot supply an initial value.
An earlier frame still waiting for protocol processing may commit after
registration. Keep its original receipt time.

Within a runtime attachment, key by **source ID and object ID**. Another
source using the same object ID has a separate entry. Keep any owner epoch
for equality checks only. Distinguish runtime instance, watch lifetime,
connection recovery and discovery round. Guard work that crosses an await
against the lifetime and revision it observed.

Apply accepted inputs, deadlines, resets and cancellations in one local
order. Give each output batch the next watch ordinal, even on the same
millisecond. Reduce changes in that order. A processor generation, a
transport epoch and a timestamp each answer different questions.
An obsolete timer must recheck its key and revision. The watch reports
local observation order. Neither a Channel nor a Deadvertise identifies the
owner's start, so a delayed wire frame can still look new.

### Independent facts for each key

| Fact | What can change it |
| --- | --- |
| Latest announcement | A matching peer Advertise introduces the object. A replacement, an end or an interruption changes its status. |
| Latest answer | A valid correlated Resolve reports an answer to that round. It can introduce a provisional object. It confers no lease or owner epoch. |
| Tracking | Unknown, observed without a slot, tracked without managed expiry, or tracked with managed expiry. Keep the observation point. A sampled value describes only that sample. |
| Reading | Never received, fresh or stale. Retain receipt time and any uncertainty independently. A lease or answer cannot make a reading fresh. |

Each output carries its watch lifetime, ordinal and recovery generation.
For a key change include the key, cause, updated facts and receipt time
where available. Supply the owned envelope and context for application
decoding. Keep at most the latest announcement, answer and reading per key.
Preserve competing sources separately. Deliver a differing answer with its
provenance, leaving conflict resolution to the application.

Separate content changes, evidence changes, round results and gaps. An
unchanged renewal causes zero object edits. Silent internal time updates
need no callback until an observable fact changes. In these fixtures the
same key and identical encoded object and private data count as unchanged.
Ignore lease metadata for that comparison. Applications can recognize
further equivalences in their own schema.

| Accepted input | Required effect |
| --- | --- |
| New or re-admitted Advertise | Apply the type and key restrictions. Record tracking and genuine evidence. A different owner epoch ends continuity. Clear the current reading for that incarnation. A replacement of a known key by an out-of-interest type ends its old membership. |
| Renewal | Update genuine lease evidence when available, even on a zero-action renewal. Repeated unchanged untracked deliveries extend evidence without duplicate entries. Never reinterpret a held same-epoch renewal as new metadata. |
| Resolve | Check the round and payload. Record each accepted answer, upsert by key and preserve advertised metadata separately. It can confirm an answer while reading age and lease validity remain unchanged. |
| Tracking lost | Remove the expectation of managed expiry. Carry forward the last genuine evidence time if known. Otherwise mark coverage uncertain. No new lease, withdrawal or claim of death. |
| Withdrawal or removal | Apply an owner's Deadvertise to the named keys only. Distinguish it from lease timeout and an early host-loss removal when the cause is available. End the affected evidence, retain a last reading only as history. |
| Channel | Ignore unrelated channels, sources, types and IDs. Require a single matching object and valid reading fields. A reading may arrive first. It creates no announcement or answer. A malformed candidate reports a decode failure and leaves age unchanged. |
| Interruption | Invalidate affected evidence once, or the whole watch if the affected set is unknown. Retire the round. A connection, retained row or [rebased lease clock](../../Packages/AxolotyProtocol/Sources/AxolotyProtocol/ProtocolProcessor.swift#L424-L441) restores no evidence. |

After a known key's withdrawal, expiry or replacement, ignore answers for
that key from the round already in flight. Keep that marker against the
key budget until the round closes. A later accepted Advertise can introduce
it again. An unknown withdrawal creates no record. A new search can produce
a provisional answer. Gnostic decides whether losing an identity also
affects older siblings and ongoing operations.

Revalidate each fact separately after an interruption. A genuine silent
renewal of a previously known lease can confirm that lease. It cannot
restore a reading or reconstruct a missed payload. Mark a fact uncertain
when its evidence is unavailable. A design relying on snapshots alone
must expose that limit and fail any case requiring stronger evidence.

### Clocks and silence

Use one monotonic host clock. Measure reading age from binding handoff,
before runtime and observer queues. The Zenoh binding
[stamps after polling](../../Packages/AxolotyZenoh/Sources/AxolotyZenoh/ZenohBindingReceivePump.swift#L283-L296).
Time in the native queue and the sensor's own sample age remain unknown.
Use the processor's transition clock for lease decisions. Record both
when they differ. Decoding or presenting a queued value cannot reset its age.

For a deadline `d` act at the first scheduled check with `now >= d`.
Continue age checks through reconnect. Before the first reading, count
from attachment or a new incarnation. Report missing data once. After
each valid reading count from its receipt. An already overdue value arrives
stale. Latch stale until a fresh value arrives. Report interruption even
if the reading is still young.

Unleased, untracked and provisional objects need a finite evidence horizon
chosen by the caller. Count from matching evidence for that key. Keep
separate horizons for answers and announcements. Reaching a horizon means
evidence is too old for that policy. Only the application removes a
provider from its active list. Release expired key storage once no other
fact, deadline or fence needs it.

Use extended monotonic milliseconds on hosts. For 32-bit time compare
`Int32(bitPattern: now &- due) >= 0` only within half the counter range.
Require relative durations in `1...2,147,483,647` ms and service within
that half-range. If continuity cannot be established, invalidate the
affected evidence. Never order two commits by clock subtraction.

### Discovery rounds

One watch has at most one active Discover and one pending request to search
again. An episode is a bounded set of attempts to answer one trigger.

1. **Trigger.** Attach, recovery, missing or stale evidence, a manual search
   or an opted-in periodic sweep can start an episode. A stale condition
   triggers once when it begins. Coalesce simultaneous triggers into one
   pending search. Remember the latest triggering ordinal. Only a round
   started after it can satisfy that search. A new recovery generation
   retires old work.
2. **Issue.** Wait for a usable runtime and the minimum interval from the
   previous attempt start. Register the reply path and a fresh runtime
   correlation before publication. Reserve an ordered start marker with the
   round ID, attempt start and deadline. Commit it on admission before
   exposing any answers. A consumer can freeze its object revisions at
   that marker. Charge every attempted admission, including a transient
   refusal, to the attempt limit. Refuse permanent configuration
   errors immediately. Never queue an offline Discover for later replay.
3. **Accept.** Stamp a candidate when the runtime executor accepts it
   for this watch. Require `start <= commit < deadline` on that clock,
   the current runtime, watch, recovery generation, round, correlation,
   Resolve family and matching key. Decode owned candidates serially in
   that order. Count only valid matches. A later decode can finish a
   timely candidate after the deadline. A reset prevents it from updating
   the new generation. [Zenoh repetition](../../Source/Runtime/Executor/ProtocolExecutor+Links.swift#L165-L203)
   may resend an eligible open request under the same ID. It never starts
   another round or extends the deadline.
4. **Finish.** Stop intake at the deadline. Place the round result after
   all earlier candidates. Include its start ordinal with every answer and
   result. Record admission, end reason, accepted replies, distinct
   keys and local drops separately. A single known sensor may finish on
   its first valid answer. A catalogue holds the window open for other
   sources. Repeated keys update one entry. A limit, drop or deadline
   cannot establish completeness, uniqueness or absence.
5. **Retry.** When the requested evidence is missing, try again within
   the episode budget. On exhaustion report unresolved once. Honor a newer
   pending trigger even if it arrived during the last attempt. Otherwise
   wait for a new trigger. A periodic sweep skips missed ticks. No burst on resume.
   The [sensor policy](./v2-sensor-trial.md#recovery-policy) asks once more
   after data resumes, including when the host saw no connection change.

Report a refusal with its reason and no admitted round. End an admitted
round once on the first applicable result, reply limit, deadline, reset,
cancellation, scope exit or failure. A terminal watch gap carries the
interrupted round ID when its separate result could not be delivered.

A [repeat cache](../../Source/Runtime/Executor/ProtocolExecutor+Links.swift#L30-L64)
can remember a key before application validation, suppressing a later usable
answer on the same ID. Keep the existing delivery behavior. If no usable
answer arrives, retry with a new ID within budget.

A reply already queued by an existing [request scope](../API.md#scoped-requests-and-observations)
can still drain after reset. It belongs to the old round. Never deliberately
reuse correlations across observers or attempts. Unchanged wire profiles
cannot distinguish a collision or an indistinguishable late replay.

### Capacity, loss and shutdown

The runtime bounds watch count, selectors, keys, unread changes, in-flight
work and retained bytes. Validate all limits and checked arithmetic before
registration. Charge fixed metadata by slot and variable storage by bytes,
including keys held for a round, queued envelopes, retained values,
requests, decoding scratch and pending repetitions. Measure physical bytes
once per allocation while any owner holds it. Each queued reference also
needs one count reservation and its full logical length in that watch's
budget and any shared scope budget. Include a fixed terminal result and one
blocked reader per watch. Use one bounded coordinator and timer service,
with no task per key or frame.

Filter unrelated input before charging a watch. Check negative transitions
against existing keys even when they carry no type. Reserve the entire
change batch before making it visible. Process UUIDs in a Deadvertise in
wire order, once per key. Skip opaque strings as in
[`RuntimeDeparture`](../../Source/Runtime/AxolotyRuntimeTypedObservation.swift#L15-L24).
A watch cannot veto a committed protocol change.

| Failure | Visible result |
| --- | --- |
| Invalid or oversized frame | Local rejection or carrier counter. No matching evidence. |
| Known recoverable transport interruption or receive loss | Uncertainty and recovery. A count of possibly lost outbound frames measures exposure only. |
| Full running [runtime ingress](../../Source/Runtime/Executor/ProtocolExecutor+Ingress.swift#L8-L24) | Runtime failure reaches all dependent watches. |
| Watch key, queue or byte limit | Detach that watch, discard its unread backlog, retire its work and wake the reader. Return one terminal gap with the exhausted limit on the next read, even in silence. Subsequent reads finish. |
| Shared budget exhausted | Reserve in watch registration order. Each watch denied a required batch ends with a shared-budget gap. Admitted readers keep their data. Only reserved capacity guarantees isolation. |

A checked drop from an underlying reply collector makes its search
incomplete. Keep usable answers and report the count. A missing committed
watch change instead breaks the observation order and ends that watch.
Dropping a diagnostic alone says nothing about a particular key.

A batch already handed to the reader precedes a gap. Treat the old
projection as uncertain on a gap. Recovery needs a new watch and fresh
evidence. On cancellation, scope exit, stop or failure, the first terminal
transition wins. Detach exactly once, release readers, timers, correlations,
keys, repeat caches and reservations without waiting for another frame.
Already submitted transport work can finish. Account for it separately at
quiescence. A borrowed runtime stays with its owner.

## Commands and other side effects

Automatic interest recovery may repeat discovery and supported declarations.
It must never resubmit an admitted Call or Update. Keep one-way publication
policy separate. Start with [`collect`](../API.md#scoped-requests-and-observations)
for a bounded reply set. Keep its existing completion and drain semantics.

| What the caller sees | What it may conclude |
| --- | --- |
| Local refusal before admission | No submission by this attempt. The caller may retry a transient refusal inside its deadline. |
| Admitted, then no usable reply, cancellation or loss | Execution unknown. Reconcile using the application's durable operation ID. |
| Valid return or remote error | This responder reported this result. Other providers may have acted too. |
| Several replies, or a filtered first reply | Reply selection cannot restrict execution. Keep [both Update routes](../API.md#request-delivery-and-migration) and count actual effects. |

An application may retain private data, filters, schema versions and
unknown fields in an owned raw payload. A decoding failure must be
distinguishable from a remote error, a local refusal and a silent peer.
