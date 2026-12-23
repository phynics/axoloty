---
status: accepted
---

# Hosted frames stay at 8 MiB

The owner accepted this decision on 2026-12-23, after release 1.3.0. It
supersedes the 64 MiB hosted target in
[ADR 0017](0017-configurable-payload-limits.md). The frame definition, the
memory budgets, the traffic isolation and the transport rules in ADR 0017 stay
in force. So does the API in [ADR 0019](0019-small-payload-limit-api.md).

## Context

ADR 0017 set 64 MiB as the hosted target and 8 MiB as the first step. Release
1.3.0 ships 8 MiB as an opt-in for host runtimes over MQTT and over the
experimental Zenoh binding. The question in
[#1085](https://github.com/phynics/axoloty/issues/1085) was whether to offer
64 MiB as well.

- **No known application needs it.** Gnostic, the consumer that asked for larger
  frames, plans prompts of up to 64 KiB. It plans references for very large data
  ([phynics/Gnostic#751](https://github.com/phynics/Gnostic/issues/751)).
- **The memory budget fits only two such frames.** The runtime holds at most
  128 MiB for each direction. If an application leaves two received 64 MiB
  frames unread, the next frame of any size ends the runtime. With 8 MiB frames
  this takes sixteen unread frames.
- **A large frame delays the keepalive.** With the default timeout of 10
  seconds, a ping behind a 64 MiB frame needs a link of about 54 Mbit/s. On a
  slower link the runtime reports a healthy connection as lost. An 8 MiB frame
  needs about 7 Mbit/s.
- **The evidence is incomplete.** Tests cover 64 MiB frames in the codec, the
  runtime, an in-process MQTT broker and a live Zenoh router. They do not cover
  Mosquitto, slow links, two full frames in one direction, a Zenoh router
  restart, namespace isolation or CoatyJS at that size.

## Decision

The public limit for hosted frames is 8 MiB, for the runtime, the MQTT binding
and the Zenoh binding. 64 MiB is no longer a target. The qualification rules in
ADR 0017 that name 64 MiB no longer apply to the hosted limit.

The internal tests at 64 MiB stay. They exercise the size arithmetic and the
budgets far above the public limit.

Send larger data as several application messages, or send a reference to data
that another service stores.

## When to reconsider

Open a new issue when a real application has measured encoded frames above
8 MiB and cannot split the data or send a reference to it. The issue names the
application, the frame sizes, the transport and the link speed. Before a higher
limit ships, the missing evidence above is required for that transport.

## Alternatives

- **Offer 64 MiB now.** The API could stay as it is, because only the accepted
  maximum changes. But the limit can go up in a minor release and down only in a
  major release, and nobody needs it yet.
- **Offer a value in between.** No application gives a reason for a specific
  value.

## Consequences

- Applications keep the limits of 1.3.0. No code changes.
- Device evidence for frames above 2,048 bytes stays with
  [axoloty-embedded#154](https://github.com/phynics/axoloty-embedded/issues/154).
