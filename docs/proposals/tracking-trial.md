# What a peer tracking read can establish

[Step B](./v2-plan.md#b-test-the-tracking-read-on-its-own-terms)
tests [#1371](https://github.com/phynics/axoloty/issues/1371).
A running read answers which peer objects have slots now. A missing row
gives no time of last renewal. Keep Gnostic's sample until the consumer
can replace it. The sample can also miss a short period of saturation.

> **Since 1.11.0** a host runtime keeps the lease of an object without a slot and
> reports its end ([ADR 0028](../adr/0028-host-keeps-leases-of-untracked-objects.md)).
> In G8 the lost X now has an expiry report at the 45,025 ms sweep, and the healthy
> X has none. The rest of this page records the trial on 1.8.0 through 1.10.0, which
> led to that decision. The observations that it compares are still identical in
> both runs. The driver now also checks the expiry reports, which differ.

## The read that the trial tested

This section comes from the v2 specification of 27 December 2026.
[ADR 0028](../adr/0028-host-keeps-leases-of-untracked-objects.md) later
solved the deadline case without this read. The read stays experimental.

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

## The deadline

In [G8](./v2-conformance.md#a-deadline-that-snapshots-alone-cannot-guarantee),
X first appears at 0 ms. In one run it dies at 1 ms. In the other it
renews silently at 5,010 ms and then every 10,000 ms. The last sweep before
the lease ends runs at 44,975 ms. A local publication takes X's slot at
45,015 ms. The next sweep at 45,025 ms finds nothing to expire.

At 55,001 ms one catalogue must have removed X. The other must have
shown X throughout. The first different keyed delivery arrives at
55,010 ms, **9 ms late**. Reading faster cannot create the missing fact.

The [driver](../../Tests/AxolotyTests/ProtocolTrace/TrackingPressureTests.swift)
runs with one, two and 256 slots. In the two larger cases another source
sends equal-sized frames in place of X's missing renewals. Other peers
renew 2 ms later in both runs. All sources use the same object ID and
X has no separate identity. The trial compares the delivered sources,
admission flags where available, table samples or X's membership and
the absence of expiry reports. Local time comes from an injected clock.
The histories use identical peer payloads and the same local object.

## Pressure controls

The host fixtures use the production processor, a test transport and
a synthetic projection. They do not run Gnostic. The projection allows
512 keys, 32 unread events and 16 MiB of payloads. Each envelope fits
2,048 bytes. The paced test retains 257 keys, including the last peer
that found no slot. A separate burst pauses the reader for 257 inputs.
Its 32-event observation overflows. The runtime stays up.

The decision rules below are explicit controls for X. A full sample
arms a 45-second timer at the first full observation. The flag-only
control waits for X's next delivery or expiry. The read protects X
while present and allows one healthy interval after the first observed
absence. All times are relative to X's first announcement.

| Control on 256 slots | Observations through 55,001 ms | Additional result storage | Longest timed read | Lost X | False removals of healthy X |
| --- | --- | --- | --- | --- | --- |
| 1.8.0 full sample | 266 reads | 1 Boolean | 4.277 ms | 45,000 ms | 1 |
| 1.9.0 admission | 257 peer flags and one local nil | In the delivered context | No extra executor call | No deadline | 0 |
| Experimental read | 266 reads | 8,448 bytes of rows | 8.777 ms | Eligible at 55,015 ms | 0 |

Each leg retained 31,611 encoded bytes for 257 objects. The row figure
counts 256 strides of 33 bytes. It excludes the array header, spare
capacity, epoch and allocator overhead. The sample retains only the
comparison result. These figures measure logical values. Resident
memory depends on the allocator. The test executor times the call and lookup in one turn with
a continuous clock. Maxima include descheduling on a shared host. They
are observations from one debug run per revision, with no latency
guarantee.

The controls stop comparing at 55,001 ms. X's first untracked refresh
at 55,010 ms in the healthy run preempts the read's pending removal.
After the local withdrawal another refresh restores X's slot. Neither
refresh edits content. Using the first absence as a new lease start
would extend the deadline even further.

## Other observations

| Cases | Result |
| --- | --- |
| S1 | The [constrained pair](../../Tests/AxolotyTests/ProtocolTrace/ConstrainedAdmissionTests.swift) keeps the lease when a second route needs 129 bytes or two actions must fit in one slot. A successful local batch leaves no peer to expire. |
| S2–S4 | The [capacity pair](../../Tests/AxolotyTests/ProtocolTrace/ObjectCapacityTraceParityTests.swift) checks repeated untracked arrivals, admission, unleased then oldest replacement and the first slot on a tie. A silent renewal at 10 seconds changes expiry to 55 seconds without a generation change. |
| S5–S7 | The same pair checks suspended and reset state, pending Discover, associations across loss and return, and a mixed withdrawal from one of two owners. An [old host-loss report](../../Tests/AxolotyTests/Runtime/AxolotyRuntimeLivelinessTests.swift) cannot end a later start. Deadvertise carries no epoch. |
| G1–G2 | Two non-full samples can miss displacement. The [read](../../Tests/AxolotyTests/ProtocolTrace/TrackingReadTests.swift) sees the absence. Healthy X returns at 50 seconds with or without a free slot. A timeout from public delivery alone would remove it at 45 seconds. |
| G3 | [Runtime tests](../../Tests/AxolotyTests/Runtime/AxolotyRuntimePresenceTests.swift) distinguish unavailable, empty, managed and unleased rows. An epoch change invalidates old reads. A retained row supplies no fresh evidence after reconnect. Equal endpoint reads can hide displacement and return. A dropped expiry still frees the slot. |
| G4 | Four validated answers 10 seconds apart protect a provisional entry through 75 seconds under a 45-second policy. A fifth unanswered Discover adds no time. The longest in-process request through validated reply took 22.56 ms on 1.8.0, 29.07 ms on 1.9.0 and 30.54 ms on the candidate. These times exclude real transport and provider delays. |

## The extra bit in the host fixture

The [freshness test](../../Tests/AxolotyTests/ProtocolTrace/TrackingFreshnessTests.swift)
uses the [separately approved experiment](./v2-conformance.md#what-to-try-if-the-stronger-test-fails).
Only the input script knows which peer advertisements actually committed.
It supplies a Boolean to the test projection when a managed row has genuine
evidence in the preceding 20 seconds. A new attachment starts without
that evidence. The library exposes no such bit.

For a true sample requested at time `q`, the latest evidence could be
20 seconds old. A 45-second lease therefore protects the entry until at
least `q + 25 seconds`. Direct evidence protects it for 45 seconds from
receipt. The projection keeps the later deadline and requires a current
read before removal.

In the one-slot host replay the projection removed lost X at 45,015 ms.
It kept healthy X visible until the delivered refresh extended protection.
The timing model varies 1,081 sweep and renewal pairs, three sample
phases and two request delays. It assumes usable samples at most one
second apart, up to one second from request to sample, healthy intervals
of at most ten seconds and up to one second to apply a refresh. A missing
sample or a violation of the timing assumptions makes the result
inconclusive. The sum of sweep delay, observation delay and application
delay must stay within ten seconds. A nominal 50 ms tick cannot guarantee
this bound. The consumer still needs a source of genuine renewal evidence
and measured timing bounds before it can use this result.

## Reproduction

Use the pinned Linux image and the [focused test entry point](../testing.md).
Take the test driver from v1.10.0
(`git show v1.10.0:Tests/AxolotyTests/ProtocolTrace/TrackingPressureTests.swift`),
because the driver of this revision also expects the expiry reports of 1.11.0.
Copy only that file into the same test directory on v1.8.0
(`5af91d0b15d71423c8db63ef00768813216399e1`). On v1.9.0
(`49509205bf88238ed378c6ee9632797751d50b72`), also copy
[TrackingFlagTests](../../Tests/AxolotyTests/ProtocolTrace/TrackingFlagTests.swift).
Use this revision for the experimental read. No library sources from
another revision enter either baseline.

```sh
heavy make test-one FILTER='tracking|peerTrackingSnapshot|fullObjectTable|replacedPeerKeepsAssociation|advertisementBatch|hostPresenceOverflowStillFreesSlots|earlierStart'
```

The [snapshot](../API.md#experimental-peer-tracking-snapshot) stays behind
experimental access. Consumer payloads, provider-wide decisions, operation
termination and the [Gnostic comparison](https://github.com/phynics/axoloty/issues/1384)
still need separate evidence.
