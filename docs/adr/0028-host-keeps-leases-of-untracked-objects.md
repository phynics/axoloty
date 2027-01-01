---
status: accepted
---

# A host runtime keeps the leases of objects without a slot

The owner accepted this decision on 2027-01-01, for release 1.11.0
([#1371](https://github.com/phynics/axoloty/issues/1371#issuecomment-8282029149)).
It supersedes one consequence of
[ADR 0021](0021-untracked-objects-on-axoloty-1.md) for host runtimes: that the
runtime does not report the expiry of an untracked object. The delivery rules of
ADR 0021 and the wire fields of ADR 0015 stay in force.

## Context

ADR 0021 made a full object table deliver what it cannot track. Two cases then
ended without any report:

- A peer object that never got a slot was lost without a Deadvertise.
- An object of the runtime took the slot of a tracked peer object, and the peer
  was lost before its next refresh.

`RuntimeEventContext.isTracked` covers the first case only if the application
keeps a deadline of its own for each such object. It cannot cover the second
one: nothing tells the application that the slot changed hands. In
[case G8](../proposals/v2-conformance.md#a-deadline-that-snapshots-alone-cannot-guarantee)
a lost peer and a healthy one gave identical events, flags and table reads
until after the removal deadline. Gnostic therefore keeps a 45-second fallback
that it arms when it sees the table full, and that fallback can hide a healthy
peer ([Gnostic #917](https://github.com/phynics/Gnostic/issues/917)).

The runtime already has the missing fact. Each accepted Advertise carries its
lease, and the runtime knows when it last saw one. Only the slot is missing.

## Decision

1. **A host runtime keeps the lease of each peer object that has no slot.** This
   holds for an object that never got a slot and for one that lost its slot to
   an object of the runtime. Each later Advertise of the object renews the lease.
2. **`presenceExpiries()` reports the end of such a lease**, with the same value
   and on the same timer as for a tracked object. On Zenoh, the loss of a host
   ends its kept leases too.
3. **An object has its lease in one place.** When the object gets a slot again,
   the processor holds the lease and the runtime forgets its copy. A
   Deadvertise, and an Advertise without a lease, end the copy without a report.
4. **The runtime keeps at most 4,096 such leases.** A further one is not kept.
   `RuntimeEventContext.reportsExpiry` says for each peer Advertise whether the
   runtime will report the end of its lease.
5. **A peer object with a slot has a place reserved.** The runtime said
   `reportsExpiry == true` for it. Beyond the 4,096 places, one place for each
   slot of the object table takes only the lease of an object that loses its
   slot to an object of the runtime. If these places are taken too, the lease
   is not kept, and `RuntimeDiagnostics.presenceExpiriesDropped` counts the
   lost report.
6. **The processor still decides what is delivered and what has a slot.** The
   kept leases change no delivery, no receipt and no byte on the wire.

A kept lease is 12 bytes and its key is 32 bytes. With the storage of the
dictionary, 4,096 of them and at most 256 reserved places need less than 1 MB.
The buffer of `presenceExpiries()` grows by the same number, so that all of
them can end in one timer tick.

## Consequences

- An application that reads `presenceExpiries()` learns the end of every leased
  peer object, also beyond 256 objects. It needs a deadline of its own only for
  an Advertise with `reportsExpiry == false`.
- One case loses a promised report. Objects of the runtime must displace more
  leased peer objects than the table has slots, while 4,096 other leases are
  kept and before those displaced leases end. The counter
  `presenceExpiriesDropped` then rises.
- A report can be late by the time since the last refresh that the runtime
  missed, as for a tracked object. A refresh that the runtime has processed
  renews the lease whether the object has a slot or not. A refresh that still
  waits in the receive queue at the timer tick does not, as for a tracked
  object: the report then comes although the owner lives, and the refresh
  delivers the object again.
- An experimental ordered reader that knows such an object gets its end as
  `.removed` with `.expired` or `.hostLost`, as for a tracked object.
- An untracked object is still delivered again with each refresh.
- A reconnect gives each kept lease its full time again, as for tracked objects.
  A stop discards them.
- Static runtimes and firmware do not change. Their state stays fixed and
  inline (ADR 0004), so ADR 0021 describes them completely. A device still
  needs a deadline of its own for an object with `isTracked == false`.
- The kept leases are bookkeeping of the host, like its retained payloads. They
  are not a protocol rule: a peer cannot observe them, and the shared processor
  behaves the same on a host and on a device.

## Alternatives

- **A larger object table.** The table is shared with firmware and fixed at
  build time. A larger one moves the limit and does not remove it.
- **An event when an object of the runtime takes a slot.** The application would
  still need a timer for each such object, and the two cases above would need
  different code. The experimental ordered reader reports this change for
  callers that want it.
- **A field on the wire that says whether the receiver tracks the sender.** This
  changes the profile and the firmware, and the sender can do nothing useful
  with it.
- **No limit on the kept leases.** Portable state is finite. A peer could
  otherwise grow the memory of a host without a bound.
