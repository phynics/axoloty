# What a paused reader can recover

[Step C](./v2-plan.md#c-find-the-smallest-missing-runtime-behavior)
tests the [watch cases](./v2-conformance.md#host-observation-and-recovery)
in Core [#1382](https://github.com/phynics/axoloty/issues/1382).
The public scopes handle a bounded exchange. They cannot tell a paused
reader which side of an interruption produced a buffered value.

## Two traces that decide the question

[ScopedReaderTests](../../Tests/AxolotyTests/Runtime/ScopedReaderTests.swift)
runs both traces on a host with an injected clock. One caller owns the
runtime through `withRunning`. The other attaches to a running runtime
and checks that detaching leaves it running. These are Core tests with an
in-process transport. They use neither a device nor a Gnostic binary.

1. **W3.** Attach an Advertise reader. Submit Discover, accept a Resolve
   into the caller's decoder and pause there. Queue an Advertise, reconnect
   and open another Discover. Release the caller. The first collection can
   still report `limitReached`. The old Advertise has `isTracked == true`.
   Neither result identifies its connection. A new reader gets no initial
   rows and sees no event for a same-epoch renewal.
2. **L1.** Pause two readers with room for one and two events respectively.
   Send two announcements and stop sending. The first reader gets the old
   value before `observe` throws `overflowed`. The second receives both.
   A terminal gap that takes precedence over unread work would require
   different delivery semantics.

A current table read cannot reconstruct either queue. An executor would
need to stamp a **single ordered sequence** at commit, including interruption,
silent renewal, local displacement and removal. The sequence needs a
generation, ordinal, round, commit time and a way to report lost work before
returning buffered values. Receipt time remains separate for reading age.
Starting the request after several separate registrations leaves a window
between those registrations. No public operation attaches that whole set
atomically.

## Results by case

The [scope tests](../../Tests/AxolotyTests/Runtime/AxolotyRuntimeScopeTests.swift)
and [link tests](../../Tests/AxolotyTests/Runtime/AxolotyRuntimeLinkTests.swift)
exercise the existing runtime. The [reference projection](../../Tests/AxolotyTests/Runtime/ReaderProjectionTests.swift)
uses stamps supplied by a script. A reference result only checks what
a consumer could do **if** it received those facts.

| Case | Observation and limit |
| --- | --- |
| W1 | Attach before Discover. Answer before the collection returns, in both orders relative to Advertise. Two sources share one ID. A second answer from the first source replaces its reply. Resolve carries no tracking assertion. The submission boundary inside `collect` is private. |
| W2 | Expiry and return at one tick have no shared ordinal. In the reference, an old revision cannot expire the new entry, including at clock wrap. A later withdrawal still removes it. |
| W3 | The queued results above cannot establish freshness after reconnect. |
| W4 | An end before the first Advertise creates no entry. In the reference, withdrawal or replacement blocks an old answer for that key until a new round. A sibling can still answer. Public queues lack a common cut for that decision. |
| W5 | A reading from time 0 is stale at 8,000 ms with a 6,000 ms horizon. The reference rejects wrong keys and malformed readings. A valid Resolve does not refresh the reading. Extended time prevents a stale reading from becoming fresh after wrap. |
| W6 | A 4,999 ms commit qualifies before a 5,000 ms deadline even if decoding finishes late. A reset during decoding invalidates it. Commits at 5,000 and 5,001 miss. Public context lacks the executor commit time. |
| W7 | The reference starts at 0, 5,000 and 10,000 ms. It reports exhaustion once. A return at 14,999 or 15,001 starts one new episode at 15,000 or 15,001 respectively. This is application policy. |
| W8 | The version 1 projection succeeds. The version 9 projection fails. Both original replies survive with their source and unknown field. Decoding and the choice of authority stay with the application. |
| L1 | The public failure is above. The reference rejects an entire batch at the key, byte, work or unread change limit, discards queued work and returns one gap then end. |
| L2 | With one shared reservation, the older observer keeps the 100-byte value. The newer one overflows despite free local space. A stalled collector counts dropped replies. [Running ingress overflow](../../Tests/AxolotyTests/Runtime/AxolotyRuntimeBurstTests.swift) fails the runtime. |
| L3 | Cancellation clears the correlation and the scope. On a link-reporting transport the 2-byte Discover and its answer cache can remain until another Discover, repetition or shutdown. A pending repetition prunes the cancelled request before sending. Stop, close and terminal failure clean up. Transport loss ends the collection but leaves the runtime reconnecting with its repetition timer and payload. Racing the last reply against each exit produces one outcome. Only an accepted last answer can complete the collection. |
| L4 | After 257 distinct objects, repeating the same Discover can deliver object 257 again. A consumer can deduplicate it. A 64-reply collection cannot certify a complete sweep. One source's reading cannot refresh another. |
| L5 | A wrong-type answer occupies the repeat cache. The valid same-key answer after a link change is suppressed. A new correlation succeeds. Three physical sends cover two attempts. |

The [retry test](../../Tests/AxolotyTests/Runtime/AxolotyRuntimeReconnectPolicyTests.swift)
checks that stopping during a retry wait or connection attempt releases
the timer. The [repeat cache](../../Source/Runtime/Executor/ProtocolExecutor+Links.swift)
also holds state after cancellation when no link appears. A test reads its
retained payload length directly on the executor. That inspection is an
oracle for cleanup only. An application cannot do it through the public API.

## Cost and scope

The public trial uses one observation body and one concurrent collector.
The test stalls that caller on a separate queue. The reference has one
serial coordinator per reader and one caller-driven clock. No task starts
per key or event. It adds no storage to an idle runtime.

The hosted budget counts one 100-byte allocation and one 100-byte scope
reservation for the surviving reader. Those counters describe the same
bytes. Each additional reader would need a separate logical reservation.

In a Linux debug run the two-source exchange retained 511 encoded bytes.
It took 91.7 ms with the first answer first and 105.6 ms with Advertise
first. The timer includes request submission, the test transport, the
publication barrier and draining the replies. It excludes attachment.
These are individual observations on a shared host.

The scripted coordinator occupies 104 bytes inline. Each key uses 32
bytes, its entry 56 and each unread batch header 16. An unread batch
also holds an array of keys. Count retained reply bytes separately.
These strides exclude dictionary buckets, array capacity and allocator
overhead. The script supplies commit facts synchronously, so it cannot
measure the latency or memory cost of a future runtime producer.

Run the focused tests from the repository root with the pinned image.

```sh
heavy make test-one FILTER='scopedReader|ReaderProjectionTests|scopeDroppedReplies|burstAtIngressLimit|scopeTerminalPaths|scopeLateTimer|reconnectStopDuringRetry'
```

This trial leaves the public scopes, the processor and the wire unchanged.
The decision on a reusable reader remains with
[#1044](https://github.com/phynics/axoloty/issues/1044).

## Experimental ordered reader

[Core #1382](https://github.com/phynics/axoloty/issues/1382) now also tests
[an experimental host reader](../../Source/Runtime/RuntimeOrderedReader.swift).
It attaches one consumer to the existing executor. The inputs below come
from actual host commits. Keep the reference projection for application
policies such as retry, decoding and how long to show a reading.

| Input | What the executor supplies |
| --- | --- |
| Attach | An empty reader with one lifetime, all exact interests and all limits installed in the same turn. Existing rows produce no replay. |
| Discover | Start ordinal and exclusive deadline before any answer. One open request per reader. Refusal leaves no new round. |
| Resolve | Owned envelope for the current correlation and matching type, keyed by source and object. A withdrawal, expiry or type replacement blocks older answers for that key through round end. A sibling can still answer. |
| Advertise | Owned announcement and current tracking state. A silent renewal of a known lease supplies timing and owner epoch without copying changed object metadata. A local eviction changes tracking alone. |
| Channel | A candidate for the exact channel, type and key restrictions. The application validates a reading and measures age from receipt. A reading alone confers no lease. |
| Reset | Retire the round and discard the unread queue. Advance the generation once per interruption. Keep only the keys of known managed leases for renewal. Resume supplies no evidence. |
| Overflow | Discard the backlog, retire the request and return one terminal gap on the next read, even in silence. Unrelated readers continue. |
| Stop or failure | The first terminal reason wins. Scope exit or cancellation releases the attachment and leaves a borrowed runtime with its owner. |

A batch already handed off precedes a gap. Check `isCurrent` after decoding
across a suspension. This checks attachment and generation at that instant.
The caller still serializes updates and checks individual revisions.
A deadline preserves earlier answers. The link test commits one reply at
4,999 ms and offers another at 5,000 ms with the same original receipt time.
Only the first precedes the round result. The reader uses the host's
extended monotonic clock for both admission and deadline checks. It retires
the scoped ledger record and link cache without waiting for new input.

### Attaching to a running host

The [borrowed runtime tests](../../Tests/AxolotyTests/Runtime/OrderedReaderTests.swift)
show what a reader that attaches late can observe.

- A reader that saw the original leased announcement receives its silent
  renewal. A second reader attached in between first sees the announcement
  for the next owner epoch. It can then receive renewals for that epoch.
  After joining or replacing a reader, reacquire content before treating a
  provider as active.
- Suppose source S announces object O and the reader has no key for S's
  own identity. A Deadvertise `[S]` says that S left, so the reader reports
  the removal of O and of every other object of S that it knows. The first
  version of the reader missed this.
- When a reader selects both S and O, either `[S]` or `[O]` from S removes O
  even before its first observation. The withdrawal reserves one key during
  an open round to block late answers. Matching Channel readings can still
  arrive, and they do not lift that restriction. A broader reader cannot
  infer the types of unknown objects from a Deadvertise.

### Storage and outstanding work

A runtime admits up to eight readers within its event-stream limit.
Each reader accepts up to sixteen exact object types, one optional channel,
512 keys, 512 unread batches, 1,024 unread changes and 8 MiB of logical
envelopes. Across all readers the limits are 1,024 keys, 2,048 unread
changes and 16 MiB. These limits also apply to a hosted runtime. Unread
batches take no room from received frames or from scoped requests and
observations. The first version charged them to the 32 values that all scopes
share, so a burst could end a reader below its own limit. A withdrawal counts
each distinct matching key once. A full queue refuses a new Discover before sending.
A committed batch that cannot fit ends that reader.

The executor needs no task per key, frame or reader. Presence ticks service
Discover deadlines when enabled. Readers share one task for timed reads
and, on hosts without presence, Discover deadlines.
The caller supplies one serial consumer. The reader retains a membership
index, including withdrawal fences until the round ends. It leaves the
latest values, decoding scratch and freshness policy to the caller.
A long-lived catalogue can exhaust its key limit on provisional or
untracked entries without withdrawals. A gap requires a new reader and
fresh evidence.

One Swift 6.4.4 Linux debug sample took 34.6 ms from Discover through
the last read with one answer and one announcement. It held 224 logical
bytes including the one-byte request. The test transport and a shared
host limit what this single measurement says about latency. The added
executor fields have a combined stride of 32 bytes. A key occupies 32
bytes, the membership value one byte, a queued entry 240 bytes and the
round 48 bytes. These figures exclude allocator overhead, collection
capacity, the per-reader class and token, task storage and variable
payloads.

The host tests use a controlled transport. They do not qualify physical
recovery, catalogue eviction timing, or a public observation product.
Keep the Gnostic fallback. The existing request and observation scopes
retain their original behavior, including the teardown observation above.

Run the [reader](../../Tests/AxolotyTests/Runtime/OrderedReaderTests.swift)
and [link](../../Tests/AxolotyTests/Runtime/AxolotyRuntimeLinkTests.swift)
controls with the original cases.

```sh
heavy make test-one FILTER='orderedReader|scopedReader|ReaderProjectionTests'
```

## Consumer results

Keep the reader and the [tracking snapshot](./tracking-trial.md#the-deadline)
experimental. Both consumer fixtures used scripted frames. The
[physical trial](./v2-sensor-trial.md) tests recovery of an unleased sensor.
Even a successful run cannot establish a catalogue deadline for leased peers.

### Persistent dashboard

In [Embedded's comparison](https://github.com/phynics/axoloty-embedded/blob/efb197bdaa1bcc60391e107d80c78eb2957603ae/docs/sensor-watch-ordered-reader.md),
the reader reduced application coordination from 91 lines to 53 and
long-lived tasks from five to two. The dashboard stopped polling and
merging streams. On Core `fb5530ba` it still needed a second task for the
recovery timer because cancelling a pending read ended the attachment.
That missed the
[application target](./v2-plan.md#e2-prove-the-reduction-in-application-code).

The [experimental API](../API.md#experimental-ordered-reader) now addresses
[the five gaps](https://github.com/phynics/axoloty/issues/1408) from that run.
The [link tests](../../Tests/AxolotyTests/Runtime/AxolotyRuntimeLinkTests.swift)
check commits at 4,999, 5,000 and 5,001 ms, timeouts in silence, a controlled
clock, retained state and notices for full and suppressed repeat entries.
The [reader tests](../../Tests/AxolotyTests/Runtime/OrderedReaderTests.swift)
cover departure before first evidence and two leases expiring with a Discover
on one tick across a UInt32 wrap. The [capacity tests](../../Tests/AxolotyTests/Runtime/OrderedReaderCapacityTests.swift)
fill the shared key, change and byte limits separately. Rerun the dashboard
with timed reads before counting any reduction in tasks or claiming recovery.

### Borrowed catalogue

[Gnostic's paired runs](https://github.com/phynics/axoloty/issues/1384#issuecomment-8244357516)
distinguished the two [G8 histories](./tracking-trial.md#the-deadline)
when the reader attached before the first announcement. It removed the
lost provider at 45,975 ms and kept the healthy provider visible. A snapshot
alone cannot distinguish those histories by the deadline. A late reader
missed the original lease. With Discover answers lost, the healthy provider
stayed invisible until about 55,010 ms. The prototype added 141 lines and
removed no production code.

The [rerun](https://github.com/phynics/axoloty/issues/1384#issuecomment-8249719198)
on `fb5530ba` covered withdrawals and bursts only. A provider-only withdrawal
removed both known objects. The reader handled 257 objects with raised
limits. With defaults, 64 back-to-back objects caused one reset in each
run because markers also consume batches. The dashboard and catalogue reader
experiments on `fb5530ba` used the same runtime sources as 1.10.0.

Keep the catalogue fallback, periodic Discover and ordinary withdrawal
stream. The rerun did not cover the late answer after an unseen departure,
overlapping lookups or the full catalogue comparison. Retiring the fallback
still requires [Gnostic confirmation](https://github.com/phynics/axoloty/issues/1371#issuecomment-8115689280).

## Watch rules that the cases expect

These rules come from the v2 specification of 27 December 2026. Cases
[W1–W8](./v2-conformance.md#host-observation-and-recovery) and
[L1–L5](./v2-conformance.md#saturation-and-teardown) test them. No public
watch type is approved. [Goal 1 of v2](./axoloty-v2.md#1-trustworthy-local-evidence-through-disruption)
replaces the single watch with an ordered feed and changes one rule. A late
joiner gets a defined initial state, where these rules say that a watch
starts empty.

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
