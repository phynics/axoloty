# How to qualify Zenoh on two real networks

[#1286](https://github.com/phynics/axoloty/issues/1286) tracks this plan. It
defines the layouts, the deadlines, the faults, the measurements and the probe
for the runs that are still open. The owner approved the deadlines on 2027-01-02 and
provides the machines before the first run. Nothing here changes the product.

The [first run](../dependencies/zenoh.md#two-networks-for-1286) used containers
on two Linux machines and an overlay network. It read its counters only at the
end, and its probe was not kept. This plan removes those three limits.

## What a run must decide

A layout is **qualified** when every pair of healthy hosts meets its deadline
during every fault, every host recovers without a restart, and no message
arrives damaged or on the wrong Channel. A layout that misses one of these is
documented as **not supported**, even if all connections recover.

The first run would not have passed: a silent link between the networks delayed
messages inside each network by up to 12.5 s. The runs below therefore measure
each fault by itself.

## Layouts

Each LAN needs two physical machines at least, so that multicast scouting runs
on a real network. A container on the same machine does not count as a second
host.

| Layout | Hosts | Question |
|---|---|---|
| L1 | LAN A: entry point `ea`, peer `a1`. LAN B: entry point `eb`, peer `b1`. `eb` connects to `ea` | Do two physical LANs behave like the first run? |
| L2 | L1, with a macOS host as `a1` or as a further peer `a2` | Does a macOS peer discover, recover and report like a Linux peer? |
| L3 | L1, and a client `c` outside both LANs that knows both entry points | Does the client move between entry points, and what does it miss? |
| L4 | L1, and a laptop `m` that leaves LAN A and joins LAN B during a stream | Does a host that changes networks recover without a restart? |

Entry points use router mode with a fixed listen endpoint. Peers use multicast
scouting without gossip. Only one side of each pair of hosts connects to the
other ([ADR 0022](../adr/0022-zenoh-without-a-central-router.md)). No layout has
more than two entry points.

## Traffic

Every host sends 10 numbered messages per second on its own Channel and reads
the Channels of all other hosts. One peer of each LAN sends 30 KB payloads; all
others send 200 bytes. Each payload holds the name of its sender, its sequence
number, the send time of the sender and a checksum over all of it.

## Deadlines

The owner approved these values on 2027-01-02 for all runs of this plan. The
dry run and the first run both exceeded the 2 s of a healthy pair in a layout
with two entry points. Such a layout is then listed as not supported for local
traffic that needs this deadline; the deadline does not move.
A pair is **local** when both hosts are on one LAN and **remote** otherwise.
A pair is **healthy** during a fault when the fault touches neither host and
no link that their messages need.

| Pair and situation | Deadline |
|---|---|
| Healthy local pair, during any fault | No message lost, none later than 2 s |
| Healthy remote pair, during a fault that does not touch the link between the LANs | No message lost, none later than 2 s |
| Remote pair, after the link between the LANs carries packets again | A fresh message within 10 s |
| Any pair with a host that was killed or stopped, after it runs again | A fresh message within 10 s |
| Client `c`, after its entry point is lost | A fresh message from the other LAN within 5 s |
| Remote pair behind a killed entry point, after it runs again | A fresh message within 10 s |
| Client `c` and a host of the other LAN, during a drop between the LANs | As a remote pair |
| Laptop `m`, after it has an address on the new LAN | A fresh message from every host within 15 s |

## Faults

Each fault runs three times per layout. Between two faults, all pairs must meet
the healthy deadline for 60 s.

| Fault | How |
|---|---|
| Drop all packets between the LANs for 3 s, 12 s and 60 s | A packet filter rule on one entry point, in both directions |
| Kill an entry point for 20 s | `SIGKILL`, then start the process again |
| Kill and restart a host at once, 50 times, one every 15 s | `SIGKILL` and start; peers and entry points in turn. The pause is longer than the 10 s deadline, so that each restart is judged by itself |
| Stop a receiver for 12 s while others send 30 KB | `SIGSTOP`, then `SIGCONT` |
| Move the laptop to the other LAN during a stream (L4) | The operator changes the network by hand and marks the time |

The packet filter is `nftables` on Linux and `pf` on macOS. Both need
administrator rights on that machine for the length of the run. The runs change
no other network setting and remove their rules at the end, also after a failure.

## Measurements

The probe writes one record per second for each sender that it reads, and the
controller marks the start and the end of each fault. The analysis reports for
each fault and each pair:

- the longest silence, and the time from the end of the fault to the first
  fresh message;
- missing messages, and messages later than the deadline of the pair;
- loss without a report: for each sender, the missing messages at all its
  receivers, minus the messages that its runtime refused and the
  `possiblyLostFrames` that it counted in the same window. The counter is per
  host, not per pair, and it does not see loss at an entry point on the way. A
  result above zero proves unreported loss; zero does not prove that every loss
  was reported;
- messages with a wrong checksum, and messages whose payload names another
  Channel than the one they arrived on;
- hosts that needed a restart, and pairs with one silent direction after the
  recovery time.

The last two items are how a run would show the upstream bugs that
[#1292](https://github.com/phynics/axoloty/issues/1292) tracks: a damaged payload
after a blocked send (2880), a sample on the wrong key after a reconnect (2882),
a session that stays split when both sides connect (2806), and a mesh that loses
declarations or stops forwarding (2874, 2718).

Lateness uses the send time in the payload, so the clocks of the hosts must
agree. Each host records its clock offset at the start and at the end of a run.
A run with an offset above 50 ms reports silence and loss only. The probe reports
once per second, so a time to the first fresh message can read up to 1 s too high.

## The probe

The probe is an example package, `Examples/ZenohFaultProbe`, next to
`Examples/ZenohHost`. It uses only the public API: `AxolotyRuntime`,
`ZenohBinding`, Channel events and `diagnosticsSnapshot()`. It is not a product
and no tier depends on it.

- **One program, three roles:** entry point, peer or client, chosen by arguments
  with the endpoints and the payload size.
- **Output:** JSON lines on standard output. One line per second and sender with
  the first and last sequence number, the counts of received, missing, late,
  damaged and misrouted messages, and the longest gap. One line per second with
  the own counters, `possiblyLostFrames` among them. One line for each change of
  the runtime state.
- **Bounded:** it keeps counters and the last sequence number per sender, and no
  message.
- **A controller script** starts the hosts, applies each fault, writes the marks
  and collects the logs. **An analysis script** turns the logs and the marks into
  the table above and a pass or fail for each deadline.

A dry run on one machine, with containers as in the first run, proves the probe,
the controller and the analysis. It is not evidence for a layout.
[`Tests/Support/zenoh-faults`](../../Tests/Support/zenoh-faults/README.md) has the
commands. The real runs still need two additions to the controller: commands over
`ssh`, and packet rules with `pf` on macOS. The controller reads the current entry
point of the client from `/proc/net/tcp`, which works only on Linux.

## Decision that the runs inform

A receiver cannot refuse a frame that arrived on the wrong key, because a frame
does not repeat its route. If a run shows a misrouted message, the owner decides
whether `axoloty/1` frames must carry their route. That is a change of the wire
profile and needs its own ADR.

## What the owner provides

- Two machines on each of two LANs, one of them a Mac, and the address of each
  entry point. A client machine outside both LANs. A laptop for L4.
- Administrator rights for the packet filter on one entry point of each LAN.
- A time window in which the machines run nothing else that loads the network.

## Done when

- `docs/transports/zenoh.md` lists each layout as qualified or not supported,
  with its evidence in `docs/dependencies/zenoh.md`.
- The probe, the controller and the analysis are in the repository, so that a
  run can be repeated from a clean clone.
