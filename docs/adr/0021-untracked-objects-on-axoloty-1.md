---
status: accepted
---

# `axoloty/1` delivers objects it cannot track

The owner accepted this decision on 2026-12-24, after release 1.4.0. It
supersedes one rule of [ADR 0015](0015-axoloty-1-soft-state-presence.md): a
local Advertise takes the slot of a peer only while presence is suspended. The
lease, the refresh, the expiry and the wire fields of ADR 0015 stay in force.

## Context

A runtime tracks a fixed number of objects, its own and those of its peers. When
this table was full, the two wire profiles behaved differently
([#1258](https://github.com/phynics/axoloty/issues/1258)):

| The table is full and | `coaty/3` | `axoloty/1` before this decision |
|---|---|---|
| a peer advertises a new object | delivered, not tracked | refused |
| the runtime advertises a new object | replaces a peer object | refused |

On `axoloty/1` the application did not learn about the refused object. The only
sign was a diagnostic. Peers with many objects could also stop a participant
from advertising itself. A higher limit only moves this point, and a device with
16 slots reaches it with a few peers.

## Decision

Both profiles follow the same rule. The table records what the runtime can
track. It does not decide what the application may see.

1. **A new peer object without a free slot is delivered and not tracked.**
2. **A new local object without a free slot replaces a peer object.** A peer
   object without a lease goes first, because the runtime never reports its
   expiry. Otherwise it is the leased object that was heard least recently. The
   lowest slot breaks ties.
3. **If all slots hold local objects, a new local object is refused** with
   `capacityExceeded`, as before.

Replacing a peer object does not release its IO associations, as on `coaty/3`.
A Deadvertise is delivered for tracked and untracked objects.

The rule is in the shared processor. It therefore holds for host and static
runtimes, and for firmware.

## Consequences

- An untracked object with a lease is delivered again with each refresh, by
  default every 10 seconds, because the runtime cannot recognise the repeat.
  100 such objects give about 10 more messages per second.
- The runtime does not report the expiry of an untracked object. If such a peer
  is lost without a Deadvertise, the application is not told.
- A free slot is used again by the next Advertise that arrives. With presence,
  this is the next refresh.
- There is no `capacityExceeded` diagnostic for a peer object any more. An
  application compares `activeObjects` with `capabilities.maximumObjects`.
- The wire format does not change. Peers cannot tell whether they are tracked.

## Alternatives

- **Keep the refusal and report it better.** The application would still have to
  ask for the object in another way, and a participant could still be stopped
  from advertising.
- **Replace the oldest peer when a new peer arrives.** With more peers than
  slots, each refresh would replace another peer. No peer would stay tracked,
  and expiry would report almost nothing.
- **Reserve slots for local objects.** This costs slots on devices that need
  them for peers, and it does not help the application that misses a peer.
