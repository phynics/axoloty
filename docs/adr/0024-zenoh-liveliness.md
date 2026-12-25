---
status: accepted
---

# Zenoh liveliness ends the presence of a lost host

The owner accepted this decision on 2026-12-25, for
[#1284](https://github.com/phynics/axoloty/issues/1284) in release 1.7.0. It adds a second, faster signal to
[ADR 0015](./0015-axoloty-1-soft-state-presence.md) and changes a non-goal of
[epic #796](https://github.com/phynics/axoloty/issues/796), which kept liveliness out
of the first version. No accepted ADR is superseded.

## Context

A host that dies stops renewing its presence lease. The others notice after 35 to
45 seconds. Zenoh knows it much earlier: a session can declare a liveliness token,
and every subscriber learns when the token appears and when it goes away.

We measured this on Linux with the pinned `zenoh-c` 1.10.0. Each host was a container
on a private network, so this is not evidence for real networks. Each row is one
run. The times are until all other hosts saw the change:

| Situation | Token |
|---|---|
| Process killed, four peers | gone within 0.1 s |
| Process killed, two networks joined by two entry points | gone within 0.1 s, on both networks |
| Host vanishes silently | gone after 10 s |
| Entry point killed, its clients move to a second one | gone, and back after 0.04 s |
| Connection of a client reset | gone, and back after 0.02 s |
| Connections of a peer reset | gone, and back after 1.8 s |
| Network of a peer lost for 1.5 s and for 4 s | not gone |

So a token that goes away can mean that the host is dead, or that a connection was
replaced. Only waiting tells them apart.

## Decision

1. **A runtime with presence declares one token** when its session opens, before it
   announces its objects. A runtime without presence declares none and ignores the
   tokens of others.
2. **The token names the host and its start.** Its key is
   `axoloty/1-live/<namespace>/<sourceId>/<ownerEpoch>`. The epoch is the one of the
   leases. A token of an earlier start therefore cannot end the presence of a host
   that has already started again. No event route matches this key, and no frame
   changes.
3. **The runtime waits 2.5 seconds** after a token went away. If the token does not
   come back, it ends the leases of this host and epoch. The application sees the same
   as after the end of a lease: one entry in `presenceExpiries()` for each object.
4. **The lease stays.** It is the only signal for a host without a token, such as
   firmware or a release before 1.7.0. The runtime never concludes that a host is
   dead because it has not seen a token.
5. **A runtime that lost its own router does not judge others.** While it is
   `reconnecting`, tokens have no effect, as leases have none today. After the
   recovery the leases decide.
6. **A peer without any link does judge.** It cannot reach anybody. In a network of
   two hosts this is how it notices that the other one died.
7. **A mistake heals itself.** If a host was only cut off, its link comes back. It
   then announces its objects again
   ([ADR 0022](./0022-zenoh-without-a-central-router.md)), and the application sees
   them as new.
8. **The queue of token changes is bounded.** If it overflows, the runtime drops what
   it knows about tokens and relies on the leases.

There is no new public API and no setting.

## Consequences

- A killed host is reported after about 3 seconds in every mode, instead of 35 to 45.
- A host that vanishes silently is reported after about 13 seconds. Zenoh needs 10 of
  them. A shorter link lease would make this faster, but a busy host could then lose
  its links.
- The C façade gets calls to declare a token and to read token changes.
  `phynics/axoloty-embedded` follows this change. Firmware can declare a token later.
- `AxolotyProtocol` gets an internal function that ends the leases of one source and
  epoch.

## Alternatives

- **Wait 1 second.** A killed host is reported within 2 seconds. After a connection
  reset, a living peer would lose its objects for about a second.
- **No wait.** Each change of the entry point would remove and announce all objects.
- **Ask Zenoh which tokens exist** before ending the presence. Such a query can miss
  living tokens (zenoh 2958 and 2969).
- **A shorter presence lease.** It costs traffic that grows with the square of the
  number of hosts, and lost refreshes end the presence of living hosts.
