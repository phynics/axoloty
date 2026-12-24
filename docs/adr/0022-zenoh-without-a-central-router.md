---
status: accepted
---

# Zenoh networks without a central router

The owner accepted this decision on 2026-12-24, after release 1.5.0. It is the
design for [epic #1281](https://github.com/phynics/axoloty/issues/1281) in
release 1.6.0. It changes a non-goal of
[epic #796](https://github.com/phynics/axoloty/issues/796), which kept peer mode
out of the first version. No accepted ADR is superseded.

## Context

The qualified Zenoh layout is a client of one `zenohd`. If that process stops,
the network stops. Applications need hosts that find each other, and hosts that
join networks which cannot reach each other.

The binding already has a peer mode. A peer finds others by multicast, but it has
no fixed address, dials at most one other host, and says that it started before it
has a link to anyone.

We measured the layouts on Linux with the pinned `zenoh-c` 1.10.0. Each host was a
container on a private network, so this is not evidence for real networks:

| Situation | Result |
|---|---|
| Four peers, multicast, gossip on or off | all linked within 0.1 s |
| Two networks with one entry point each, gossip off | everyone reached everyone |
| Entry point killed, client knows two | client moved on after 3 ms |
| Entry point restarted about 80 times | all subscriptions worked afterwards |
| Host vanishes silently | the others notice after 10 s |
| Network lost for 15 s, same address | linked again 2 to 7 s after the network came back |
| Network lost, then a new address: multicast peer | **not linked again** within 30 s, 3 of 3 runs |
| Two hosts vanish silently | messages of healthy hosts came **up to 10 s late**, 8 of 8 runs |

On one Mac, most runs with gossip on needed 9 to 12 seconds until all peers were
linked ([#1280](https://github.com/phynics/axoloty/issues/1280)). With gossip off,
they were linked within 2 seconds.

## Decision

### Layout

1. **Hosts on one network are peers.** They find each other by multicast.
2. **An entry point is a runtime in router mode** with a fixed listen address. It
   needs no separate `zenohd`. Entry points link networks to each other.
3. **A host that nobody can dial is a client.** It gets the addresses of the entry
   points, uses one, and moves to another when that one is lost. It must not be a
   peer, because a Zenoh session does not forward between two of its own peers.
4. **At most two entry points are supported** until a test covers more.
5. **Only one side of each pair dials.** If both do, a Zenoh bug (zenoh 2806) can
   leave one direction silent. The binding refuses a configuration that dials its
   own listen address. It cannot see the settings of the other host, so the
   documentation states the rule.
6. **Networks must be trusted.** This release has no encryption and no check of who
   connects. [#1285](https://github.com/phynics/axoloty/issues/1285) adds both.

Client mode with a central `zenohd` stays supported and behaves as before.

### Settings

7. `connectEndpoints` and `listenEndpoints` are lists of up to four addresses each.
   They replace `connectEndpoint`. This breaks source code, which the experimental
   status of `AxolotyZenoh` allows.
8. Gossip is off by default, and a setting turns it on. Peers then find each other
   by multicast or by configured addresses only.

### Links

9. **A link is an open Zenoh connection to another host.** The runtime reports the
   number of its links in `diagnosticsSnapshot()`, and each change in a stream. The
   number is `nil` for a transport that does not report links, such as MQTT. A link
   says nothing about hosts behind an entry point.
10. **A peer or router without links stays `running`.** Being alone is normal there.
    A message that it sends meanwhile reaches nobody and is not kept. A client that
    lost its router goes to `reconnecting`, as before.
11. **A new link repeats what the other host missed.** The runtime announces its
    objects again and sends its open Discover requests again. Links that appear
    close together cause one repetition, and there is a limit on how often it
    happens. Other messages are not repeated.
12. **The requester gets each object of a Discover once.** Hosts that were already
    linked answer a repeated request again. The runtime drops an answer if the same
    host already sent the same object for this request. The handler of a responder
    can run twice.
13. **A lost link reports possible loss** in every mode. The number stays an upper
    limit.
14. **A multicast host without links opens its Zenoh session again** after 30
    seconds, and at most once every 30 seconds. Zenoh binds multicast to the
    addresses that exist when a session opens, so this is how a laptop comes back
    after it changed networks. The runtime stays `running`.

The runtime does not check subscriptions after a reconnect, and does not declare
them again. A check would need a new message on the wire, and 80 restarts lost no
subscription. A live test repeats this.

The wire format does not change.

### Receive threads

15. **The application sets the number of receive threads, not the library.** Zenoh
    has two by default, and links to vanished hosts block them. This causes the late
    messages in the table. With `ZENOH_RUNTIME="(rx: (worker_threads: 8))"` there
    was no delay in 3 of 3 runs. Zenoh reads only this environment variable. A
    library that changes the environment can crash another thread that reads it, so
    the documentation tells the operator to set it before the process starts.

## Consequences

- An application can tell "nobody is there" from "still connecting".
- One lost entry point no longer stops a network that has two. If an entry point
  vanishes silently, its clients still need more than 10 seconds to move.
  [#1284](https://github.com/phynics/axoloty/issues/1284) makes this shorter.
- A lone multicast host opens a new session every 30 seconds.
- Zenoh stays experimental. Release 1.6.0 breaks its API, so it cannot be the minor
  release without a breaking change that
  [#1278](https://github.com/phynics/axoloty/issues/1278) asks for.
- `phynics/axoloty-embedded` follows the change of the C façade. Firmware stays a
  client.
- Real networks are tested in
  [#1286](https://github.com/phynics/axoloty/issues/1286).

## Alternatives

- **Two or more `zenohd` routers.** This removes the single point of failure, but
  hosts still do not find each other, and every site has to run a router.
- **`reconnecting` for a host without links.** The first host of a network would
  never run, and its open requests would end with an error.
- **A fixed delay at the start.** It slows every start and misses every later link.
- **Report links only on the Zenoh binding.** Applications work with the runtime and
  would need the binding as well.
- **Keep `connectEndpoint` beside the lists.** Two settings for one thing would stay
  in the API.
