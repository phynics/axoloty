# Use Zenoh with Axoloty

This guide connects two Axoloty host runtimes through `zenohd`. It uses the
experimental `AxolotyZenoh` adapter and does not require calls to Zenoh's C API.

## Keep the three layers separate

Axoloty protocol semantics, the Axoloty Zenoh binding, and Zenoh network
configuration have separate owners. The protocol creates and interprets Coaty
operations. The binding carries resolved routes and bytes. Zenoh routes those
bytes between sessions.

```mermaid
flowchart LR
    subgraph hostA["Axoloty host A"]
        appA["Application"] --> protocolA["AxolotyProtocol\nCoaty operations and routes"]
        protocolA --> bindingA["AxolotyZenoh\nRuntime transport binding"]
    end
    subgraph network["Zenoh network"]
        bindingA -->|"route and payload"| router["zenohd\nclient router"]
        router -->|"route and payload"| bindingB
    end
    subgraph hostB["Axoloty host B"]
        bindingB["AxolotyZenoh\nRuntime transport binding"] --> protocolB["AxolotyProtocol\nCoaty operations and routes"]
        protocolB --> appB["Application"]
    end
    config["Zenoh network configuration\nlistener and connect endpoint"] -. configures .-> router
    config -. configures .-> bindingA
    config -. configures .-> bindingB
```

### Axoloty protocol semantics

`AxolotyProtocol` decides what a Coaty operation means, validates its route and
payload, and produces transport actions. Zenoh does not change those rules.
[ADR 0009](../adr/0009-zenoh-carries-only-axoloty-1.md) makes the `axoloty/1`
CBOR profile the only wire format on Zenoh. Profile routes such as
`axoloty/1/<namespace>/<event>/<sourceId>[/<correlationId>]` become Zenoh key expressions
unchanged, and the binding publishes every payload with the
`application/cbor` Zenoh encoding. MQTT keeps the sealed `coaty/3` JSON
profile. Zenoh `Encoding` is advisory: the binding admits every inbound sample
and decodes it by route. A sample whose label is not `application/cbor` is
delivered like any other. The C façade counts the divergent label and reports
it once as a diagnostic; the Swift binding does not expose that count
([#1062](https://github.com/phynics/axoloty/issues/1062)). A
profile-route payload that is not valid CBOR fails later as a structured
rejection. Peers built before the `axoloty/1` switch carried `coaty/3` JSON on
Zenoh and do not interoperate with this binding.

### Axoloty Zenoh binding

The `AxolotyZenoh` Swift library implements the host runtime transport. It opens
a Zenoh client session, declares profile and exact external-route
subscriptions, publishes resolved route and payload pairs, and polls bounded
receive queues. The C façade owns Zenoh's C values and their lifetimes. Swift
consumers use `ZenohBinding` and `ZenohBindingConfiguration` instead.

The host binding supports client mode with a router connect endpoint and peer
mode without a router. In client mode the binding connects to `zenohd` and
tracks router presence. In peer mode the binding connects directly to other
peers, discovers them through multicast scouting by default, and does not treat
router presence as a connectivity signal. In router mode the application is
itself an entry point that forwards between hosts, see
[Join networks without a central router](#join-networks-without-a-central-router).

Each session open is bounded by a fixed 5-second unicast link-open timeout set
inside the façade
([`axoloty_zenoh_session.c`](../../Packages/AxolotyZenoh/Sources/CAxolotyZenoh/axoloty_zenoh_session.c)).
The binding exposes no setting for it.

Each `ZenohBinding` runs its lifecycle (`start`, `stop`), subscription updates and
publications in order on a serial queue of its own. A per-instance lock protects
the state that these share with the receive-queue drains. A publication does not
hold that lock while it waits for a slow router, so the binding goes on
receiving. Process-wide C session-registry slot reservation and
release use C11 atomics in `axoloty_zenoh_session.c` (`reserved` claimed before
`z_open()`, `open` cleared before `reserved` after `z_session_drop()`), and
`zenoh-c` opens distinct sessions concurrently, so a slow or blocked session
open on one binding never stalls publish, subscription changes, or receive
drains on other bindings in the same process. One process can hold at most four
open Zenoh sessions. A fifth `start` fails with the runtime error code
`capacityExceeded`.

The binding's receive queues hold up to 1,024 frames per subscription and 128 MiB
of payload per session. These are fixed façade bounds and cannot be configured.
See [Bursts and full queues](#bursts-and-full-queues). The binding accepts keys up to 256 UTF-8
bytes and defaults to 2,048-byte payloads to match the common communication
environment. On host platforms, opt-in configurations may set
`ZenohBindingConfiguration.maximumPayloadBytes` up to 8 MiB (`8_388_608` bytes;
with an internal 64 MiB qualification reference ceiling from
[ADR 0017](../adr/0017-configurable-payload-limits.md)):

- **Actual-length owned C sample storage**: On host builds, the C façade replaces
  fixed 2,048-byte slot arrays with actual-length heap allocations copied in the
  `zenoh-c` receive callback (`z_bytes_reader_read`), releasing Zenoh's internal
  receive and defragmentation storage before the callback returns and freeing each
  sample atomically on poll, `axoloty_zenoh_sample_release`, `unsubscribe`, or
  `close`.
- **Reliable host publishing**: Every payload publishes with
  `Z_CONGESTION_CONTROL_BLOCK`. A full TX queue makes the sender wait. The Zenoh
  default drops the message and reports success.
- **Pre-startup capacity enforcement**: `AxolotyRuntime.start()` rejects a composition
  whose protocol limit exceeds `ZenohBindingConfiguration.maximumPayloadBytes` or
  `receivePayloadCapacity` before connecting.
- **Independent storage accounting and fairness**: Ready-sample queues inside the
  C façade (`peakReadySampleFrames` / `peakReadySampleBytes`) and in-flight
  receive-pump batches (`pollBatchFrames` / `pollBatchBytes`, bounded
  independently of `RuntimeFrameBudget`) are tracked via
  `ZenohBinding.retentionSnapshot()`. The receive pump drains active
  subscriptions round-robin and yields after hitting its batch byte limit so
  small control traffic makes progress alongside large transfers.

Configuration can lower `receiveKeyCapacity` (1 to 256 bytes) and
`receivePayloadCapacity` (1 byte to `maximumPayloadBytes`). The C façade drops a
frame above 256 key bytes or above `maximumPayloadBytes` before it allocates a
sample buffer. The binding drops a frame above a lower receive limit after the
façade copied it. Both cases count in `oversizedSamples`. To limit the memory
that one sample can allocate, lower `maximumPayloadBytes`. Zenoh `Encoding` is advisory, so a sample whose label is not
`application/cbor` is still admitted and decoded by route; the binding does not
count the label divergence and never treats it as a drop. External routes admit
any encoding, because the route prefix is the authoritative profile signal and
external payloads are application-defined. The façade reserves two of eight
subscriber slots for profile subscriptions, so the binding supports at most six
exact external routes. A route containing `*` is not exact and is rejected.

#### Bursts and full queues

All profile messages of a namespace arrive on two subscriptions. Every 10 ms the
binding empties the receive queues into the runtime. It takes only as many
messages as the runtime has room for, so a burst waits in the receive queue and
does not end the runtime.

A receive queue is full when it holds 1,024 messages, or when the queues of the
session hold 128 MiB of payload together. Zenoh then drops the newest messages.
When the binding finds this:

1. It delivers the messages that arrived before the gap.
2. It adds one to `receiveDrops`. For a full queue, this is one step and not the
   number of lost messages.
3. It reports a transport failure with the code `capacityExceeded`. The runtime
   goes to `.reconnecting`.

`withRunning` then reconnects by itself, unless you pass `reconnect: .manual`.
With `start()` or `run()`, call `reconnect()`. The lost messages are not sent again, so request current state
with a Discover or Query after the reconnect.

Two other limits can lose messages in a burst:

- An event stream buffers at most 64 events. If the application reads it too
  slowly, its [buffering policy](../API.md#queue-limits) applies.
- A publisher waits up to 5 seconds when the network is congested. After that,
  Zenoh closes the connection and messages can be lost. The runtime
  [reports how many](#a-router-that-stalls-or-restarts).

#### A router that stalls or restarts

A router can stop reading while its connections stay open, or it can end and
start again. The runtime then goes to `.reconnecting` and recovers by itself when
the router returns.

- **Finding the loss takes time.** An idle runtime reported a stalled router
  after 11 seconds. While it sent payloads of 64 KiB and 512 KiB, the report took
  9 to 24 seconds.
- **A send can block.** Zenoh waits up to 5 seconds for the router. Later
  messages wait behind it, but the runtime goes on receiving. Then Zenoh closes the connection and drops messages
  until it has a new one.
- **`stop()` can take longer than over MQTT.** With a blocked send it returned
  after 14 to 19 seconds.
- **Messages from before the loss can be lost.** This includes messages that
  wait in the runtime, because Zenoh accepts them without a router. The runtime
  does not send them again. `possiblyLostFrames` in `diagnosticsSnapshot()` says
  how many there can be, and the `transportFailed` diagnostic names the number.
  See [Messages lost with the connection](../API.md#messages-lost-with-the-connection).
- **A short stall loses nothing.** In a stall of 2 seconds, all 1,412 messages of
  2,000 bytes arrived.
- **A router that returns quickly gives no `transportFailed`.** In two
  stalls of 8 seconds, 74 of 1,436 and 7,487 of 8,000 messages were lost. The
  runtime stayed `.running`, and only the counter reported them. Its upper limits
  were 1,407 and 8,003.
- **`stop()` during a stall can lose messages without a report** if the binding
  has not found the loss yet.
- **Messages that you publish during `.reconnecting` wait** and are sent once
  after the recovery. A receiver that has not reconnected yet still misses them.
- **An open Call ends with `.disconnected`** and is never sent again. The error
  does not say whether the Call ran.

If a message must arrive, use a Call and wait for its Return. After a reconnect,
request the current state with a Discover or Query.

The times come from the tests in `ZenohRouterFaultTests` with the pinned router
on one Linux host. They are not guarantees.

#### Damaged messages

After a send has waited 5 seconds, Zenoh closes the connection. With the pinned
version, a message of that moment can then arrive with other bytes in its
content. In tests with a router that stopped again and again for 8 seconds, 20
waits gave 8 damaged messages of 800 or 4,000 bytes. Others also report messages
on the wrong key between peers. Our tests have not shown that.

The binding therefore sends a
[checksum](../protocol/axoloty-1.md#checksum-on-zenoh) with each message, and
drops a message that does not match. In the same tests it dropped all 8, and no
damaged message reached the application.

- Each dropped message adds one to `receiveDrops`. The runtime stays `.running`.
- A message from a peer without the checksum is accepted, damaged or not. This
  includes Axoloty 1.4.0 and earlier. Update all peers to get the protection.
- An application that publishes on an `axoloty/1/` route with its own Zenoh
  client must not add another attachment.

#### Namespace isolation

Profile interest on Zenoh is namespace-scoped:
`axoloty/1/<namespace>/*/*` and `axoloty/1/<namespace>/*/*/*`. A binding
activates interest only for the runtime's immutable namespace, so a Zenoh
router never delivers profile samples from another namespace to a constrained
subscriber, even when that subscriber uses `axoloty/1/<namespace>/**` or
`DSC/*/*` wildcards. Constrained receivers still reject oversized payloads
defensively: `ZenohBinding` drops samples above its limits and increments
`oversizedSamples`, while `StaticRuntime` and
`StaticFramedRuntime` return `.rejected(.capacityExceeded)` without state
change. `AxolotyRuntime.receive(.externalIo(...))` rejects payloads above the
protocol limit the same way.

Exact external routes are not namespace-scoped. Distinct exact routes such as
`external/common/sensor` and `external/hosted/blob` isolate because each
binding subscribes only to its associated routes. Reusing one exact route name
in both namespaces deliberately bypasses profile namespace isolation at
`zenohd`; the constrained binding still rejects an oversized value before C
allocation. Applications must choose distinct exact external route names when
isolation is required. Zenoh keeps the 256-byte key bound and the six exact
external route limit per session.

The live qualification
`ZenohLiveIntegrationTests/topologyANamespaceIsolationBeforeAndAfterRouterRestart`
runs two independent host runtimes (`common` at 2,048 bytes, `hosted` at
8 MiB) plus a constrained observer against a dedicated `zenohd`, stops and
restarts the router with `SIGKILL`, and verifies that hosted 8 MiB traffic
never matches the constrained namespace wildcards before or after recovery.
The offline `ZenohBindingTests/topologyAKeyExpressionAndRouteAudit` audits key
expression matching, namespace validation, and external route classification.
Reproduce with `make test-tier TIER=zenoh-offline` and
`CONTAINER_NETWORK=host make test-tier TIER=zenoh-live`. See
[Topology A qualification](../performance-budgets.md#common-and-hosted-namespace-isolation-qualification-1124)
for the complete evidence and the MQTT counterpart.

Note that the `AxolotyZenoh` binding remains **experimental** in this release;
see [ADR 0017](../adr/0017-configurable-payload-limits.md),
[#1093](https://github.com/phynics/axoloty/issues/1093), and
[#1124](https://github.com/phynics/axoloty/issues/1124) for qualification scope
and [`docs/performance-budgets.md`](../performance-budgets.md#zenoh-hosted-sample-qualification)
for measured memory and latency behavior.

The binding has no lifecycle last will. The runtime passes an MQTT-compatible
last will: the identity's Deadvertise on its `DAD` route. `ZenohBinding`
accepts this value and discards it, because Zenoh has no broker that could publish
it. A graceful runtime stop still publishes Deadvertise before
it stops the binding; `ZenohBinding.stop()` publishes nothing. After an
unclean disconnect, peers receive no Deadvertise for the lost node.
[Soft-state presence](../API.md#soft-state-presence) closes that gap.

#### When a host is lost

Turn on presence in all hosts. The runtime then uses two signals:

- **Zenoh liveliness.** Each host declares that it is alive. Zenoh tells the others
  when it is gone. If it does not come back within 2.5 seconds, the runtime ends its
  presence, and `presenceExpiries()` returns one entry for each object.
- **The lease.** It ends the presence of a host that declares nothing, for example
  firmware or a release before 1.7.0. With the default lease this takes 35 to 45
  seconds.

| Situation | Others see it after about |
|---|---|
| The process ends or crashes | 3 seconds |
| The computer loses its power or its network | 13 seconds, because Zenoh waits 10 of them |
| A connection is replaced, or a client moves to another entry point | Not at all |

A client that lost its own router does not judge other hosts. After it is connected
again, the leases decide. A peer without any link does judge, so it reports all other
hosts as lost. When a link comes back, their objects appear again. There is
nothing to configure. The reasons are in
[ADR 0024](../adr/0024-zenoh-liveliness.md), and the keys are in the
[protocol](../protocol/axoloty-1.md#liveliness-on-zenoh).

### Peer mode

Peer mode connects host runtimes without a router. Each binding listens on an
ephemeral port and discovers other peers through multicast scouting. Coaty
routes and payloads are unchanged; only the topology differs.

```mermaid
flowchart LR
    subgraph hostA["Axoloty host A"]
        appA["Application"] --> protocolA["AxolotyProtocol"]
        protocolA --> bindingA["AxolotyZenoh\npeer mode"]
    end
    subgraph hostB["Axoloty host B"]
        bindingB["AxolotyZenoh\npeer mode"] --> protocolB["AxolotyProtocol"]
        protocolB --> appB["Application"]
    end
    bindingA <-->|multicast scouting| bindingB
```

Use peer mode when a router is not available:

```swift
let binding = try ZenohBinding(mode: .peer)
```

`ZenohBinding(mode: .peer)` has no connect endpoint and enables multicast
scouting. To connect to known hosts, also pass `connectEndpoints`, for example
`["tcp/192.168.1.10:7447"]`. Set `multicastScoutingEnabled` to `false` when
scouting is not wanted. With `listenEndpoints`, a peer accepts connections on a
fixed address.

A started peer can have no links yet. `start()` returns when the local session
is open, and the links to other peers follow. A message that a peer sends before
a link exists does not reach the other side. Read `linkCounts()` to learn when
others are there. For a new link, the runtime announces its objects again and
repeats its open Discover requests. See
[Links to other hosts](../API.md#links-to-other-hosts).

Zenoh binds multicast to the network addresses that exist when a session opens. A
laptop that moves to another network would thus find nobody. A host in peer or
router mode with multicast scouting therefore opens a new session after 30
seconds without a link, and then every 30 seconds until it has one. The runtime
stays `.running`, and `transportReconnects` counts the new sessions. If a new
session does not open, for example because the address of a listen endpoint is
gone, the host is still alone and tries again 30 seconds later. `sessionFailures`
counts these attempts.

Peers do not tell each other about further peers (gossip) by default. With both
multicast scouting and gossip, four peers on one Mac needed up to 10 seconds
until all were linked (#1280). Set `gossipScoutingEnabled` to `true` only if
peers must learn addresses from each other and multicast does not reach them.

If a peer disappears without closing its connections, Zenoh can block a receive
thread for up to 10 seconds. With the default of two receive threads, two such
peers delay messages from healthy peers. The application can set more threads
before it opens the first session. The setting applies to the whole process, so
Axoloty does not change it:

```sh
export ZENOH_RUNTIME="(rx: (worker_threads: 8))"
```

Peer mode does not synthesize a `brokerUnavailable` transport failure from
router presence, because a peer topology has no router and a peer leaving is
not itself a transport failure. The runtime stays `.running` with a `linkCount`
of 0. Concrete operation failures, such as a closed
session or an invalid argument, still surface as transport failures. Client
mode keeps the one-second debounced router-loss and recovery behavior.

### Join networks without a central router

One network works with peers only. To join hosts that multicast does not
connect, give one or two hosts a fixed address and run them in router mode. Such
a host is an entry point. It is a normal Axoloty runtime, and it also forwards
messages between the hosts that connect to it. You need no `zenohd`.

```mermaid
flowchart LR
    subgraph lanA["Network A"]
        peerA["Peer"] <--> entryA["Entry point\nrouter mode"]
    end
    subgraph lanB["Network B"]
        entryB["Entry point\nrouter mode"] <--> peerB["Peer"]
    end
    entryB -->|connects| entryA
    client["Client\nnobody can connect to it"] --> entryA
    client -.->|if A is lost| entryB
```

| The host | Mode | Settings |
|---|---|---|
| shares a network with multicast | `.peer` | none |
| has a fixed address that others can connect to | `.router` | `listenEndpoints`, and `connectEndpoints` with the other entry point |
| cannot be reached, such as behind NAT | `.client` | `connectEndpoints` with all entry points |

```swift
let entryPoint = try ZenohBinding(
    mode: .router,
    connectEndpoints: ["tcp/entry-a.example:7447"],
    listenEndpoints: ["tcp/0.0.0.0:7447"]
)
let client = try ZenohBinding(
    connectEndpoints: ["tcp/entry-a.example:7447", "tcp/entry-b.example:7447"]
)
```

Follow these rules:

- **Use `tcp/` only in networks that you trust.** It has no encryption and no check of
  who connects. For all others, see
  [Connect over networks that you do not trust](#connect-over-networks-that-you-do-not-trust).
- **Let one side of each pair connect.** If entry point B connects to A, then A
  must not have B in `connectEndpoints`. If both connect, a Zenoh bug can leave one
  direction silent (zenoh 2806). The binding refuses a configuration that connects
  to its own listen endpoint, but it cannot see the settings of the other host.
- **Do not use peer mode for a host that others cannot reach.** A peer does not
  forward between two other peers, so such a host reaches only the hosts that it
  connects to itself. A client reaches everyone behind its entry point.
- **Use at most two entry points.** We tested no more.

A client uses one entry point. When it is lost, the client moves to another one
from its list. It does this at once if the connection closes, and after about 10
seconds if the entry point vanishes silently. The runtime reports a lost
connection in the same way as with `zenohd`, see
[A router that stalls or restarts](#a-router-that-stalls-or-restarts).

An entry point starts even if it cannot reach the other entry point, and it tries
again in the background. If a listen address is not available, `start()` fails.

Each list holds up to four endpoints.
[ADR 0022](../adr/0022-zenoh-without-a-central-router.md) has the measurements and
the reasons.

### Connect over networks that you do not trust

Use `quic/` endpoints with certificates. The links are then encrypted, and both sides
must show a certificate of your private authority.

```swift
let security = ZenohLinkSecurity(
    authorityFile: "/etc/axoloty/ca.pem",
    certificateFile: "/etc/axoloty/entry-a.pem",
    privateKeyFile: "/etc/axoloty/entry-a.key"
)
let entryPoint = try ZenohBinding(
    mode: .router,
    listenEndpoints: ["quic/[::]:7447", "tcp/192.168.1.10:7447"],
    security: security
)
```

This entry point accepts hosts with a certificate from everywhere, and hosts without one
at its address in the local network. With certificates, a `tcp/` endpoint must have
`localhost` or a literal private address. Every other one is an error.

A host outside connects with a certificate of its own:

```swift
let client = try ZenohBinding(
    connectEndpoints: ["quic/entry-a.example:7447", "quic/entry-b.example:7447"],
    security: ZenohLinkSecurity(
        authorityFile: "/etc/axoloty/ca.pem",
        certificateFile: "/etc/axoloty/laptop.pem",
        privateKeyFile: "/etc/axoloty/laptop.key",
        allowedNames: ["entry-a", "entry-b"]
    )
)
```

Use a name or an IPv4 address in a `quic/` connect endpoint. Zenoh cannot connect to a
literal IPv6 address with QUIC.

Peers can also use certificates. They find each other by multicast, as without them, but
they need `allowedNames` and cannot have a `tcp/` endpoint.

**Create the certificates** with your own authority. `openssl` 3 can do it. Create the
authority once, and keep `ca.key` away from the hosts:

```sh
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -subj "/CN=my axoloty authority" -days 3650 -keyout ca.key -out ca.pem
```

Then create a certificate for each host:

```sh
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -subj "/CN=entry-a" -keyout entry-a.key -out entry-a.csr
printf 'basicConstraints=CA:FALSE\nsubjectAltName=DNS:entry-a.example\n' > entry-a.ext
openssl x509 -req -in entry-a.csr -CA ca.pem -CAkey ca.key -CAcreateserial \
  -days 90 -extfile entry-a.ext -out entry-a.pem
```

- `subjectAltName` must have the name or address that others use in `connectEndpoints`.
  For an address, write `IP:192.0.2.10`. A host that nobody connects to needs none.
- The name after `CN=` identifies the host in `allowedNames`.
- Peers that find each other by multicast connect by address, so their certificates need
  the IP addresses of the host.

**Allow only some hosts** with `allowedNames`, for example
`allowedNames: ["entry-b", "laptop"]`. An entry point must also list the other entry
points. A host with another name can still connect, but no message passes, and it cannot
see why. On a host that connects, always list the names of its entry points. The reason
is the first limit below.

There is no list of revoked certificates. To shut out a host before its certificate
expires, leave its name out and start the entry points again. Do not rely on the end of
its certificate alone, because a running link can outlive it.

**Replace a certificate** by replacing its files before the old one expires. A host that
connects uses the new files for its next link. A host that listens, such as an entry
point, must start again. When the certificate of the other host expires, Zenoh closes the
link, and the client connects again with its current files. Messages in between can be
lost, as with every lost connection.

**Find out why a host is refused.** `start()` of a client fails and names the reason if
Zenoh gives one. A peer or an entry point starts without a link. There, and on a host
that accepts connections, read `ZenohBinding.certificateRefusals()`. It has the number of
refusals in this process and the last reason. For this, Axoloty takes over the log of
`zenoh-c` when the first binding with certificates starts.

Know these limits:

- **Zenoh also trusts the public certificate authorities when it connects** (zenoh 2711).
  Somebody with a public certificate for the name of your entry point could pose as it.
  `allowedNames` prevents this if the names in your certificates are ones that no public
  authority issues, such as `entry-a` and not `entry-a.example.com`. For hosts that
  connect to you, only your own authority counts.
- **A link can outlive a certificate.** In a test on one machine, 3 of 10 links to an
  entry point with an expired certificate stayed open. New links were refused.
- **`tls/` is refused.** The pinned Zenoh can crash with it (zenoh 2910).
- **A public address without encryption is refused** in `listenEndpoints`. Axoloty cannot
  see this for a wildcard such as `0.0.0.0` or for a name. Check these yourself.

[ADR 0025](../adr/0025-encrypted-zenoh-links.md) has the measurements and the reasons.

### Host qualification levels

The experimental host adapter's qualified topology is client mode connected
to a Zenoh router. On Linux x86_64, the pinned `zenoh-live` run exercises two
Axoloty clients, an independent C client in each direction, actual native
receive-queue overflow and oversized-sample rejection, graceful cleanup, and
the production runtime's CBOR `QRY` and `CHN` paths across a `zenohd`
disconnect and restart. The recovery case observes one Query with a fixed
correlation before restart and asserts that it is not replayed after recovery.
Another case runs an application written only on typed contracts: a Call, an
Advertise and a Channel publication between two runtimes.
The corresponding offline run exercises the native façade contract and
receive-buffer bounds without starting a router. Exact artifact hashes and
run evidence are recorded in
[`docs/dependencies/zenoh.md`](../dependencies/zenoh.md#host-linux-x86-64-swift-64-core-v010-candidate).

Peer mode is a separate optional level. The Linux `zenoh-live` tier starts
three host bindings with local multicast scouting and no router, exchanges an
external route, then verifies delivery after one peer stops. It also starts four peers
and checks that one message from each reaches the other three. It also runs entry
points in router mode: clients that move to a second one, two joined groups of
peers, and five restarts. For QUIC, it checks the exchange of messages, refused
certificates, allowed names and a replaced certificate. This only
qualifies that local host scenario. It does not qualify peer-mode router-loss
recovery, networks outside the test host, embedded peer mode, or device
behavior. Client-mode router detection and recovery claims do not apply to
peer mode.

Both remain experimental qualification levels under the Zenoh products,
outside the six stable Core products. Host consumers of `AxolotyZenoh` must
provision the pinned native `zenoh-c` archive.
Profile traffic in the host evidence uses only `axoloty/1` CBOR; Coaty
`coaty/3` remains the MQTT JSON profile. Sample `Encoding` metadata is
diagnostic only and does not select a second Zenoh profile.

### Zenoh network configuration

`zenohd` owns network listening and routing. Start it with a listener endpoint.
Point each host binding at a reachable connect endpoint. The router does not
interpret Coaty operations or payloads.

The Linux example in [Run the host example](#run-the-host-example) starts the
router on all interfaces at `tcp/0.0.0.0:7447`. The macOS example listens on
loopback only. Both clients use `tcp/127.0.0.1:7447`. Use the router's reachable
address when the clients run on other hosts.

## Add Zenoh to a Swift package

Use the existing Axoloty Git URL with a release that contains the root
`AxolotyZenoh` product. Set `axolotyVersion` to that release in your manifest
and request the `Zenoh` trait on the dependency.

```swift
.package(
    url: "https://github.com/phynics/axoloty.git",
    exact: axolotyVersion,
    traits: ["Zenoh"]
)
```

Add `.product(name: "AxolotyZenoh", package: "axoloty")` to the target that
imports `AxolotyZenoh`. Provision the [pinned host SDK](../dependencies/zenoh.md#host-artifacts)
and set `PKG_CONFIG_PATH` to its `lib/pkgconfig` directory before building.
Use the runtime library path for your platform when running the executable.

If your host manifest already points at a local Axoloty checkout, keep one
path dependency on the checkout root and add `traits: ["Zenoh"]` to it.
Select the `AxolotyZenoh` product from that root dependency and remove the
dependency on `Packages/AxolotyZenoh`. When updating its Core pin to this
version, the Axoloty Embedded host interop runner also stops setting
`AXOLOTY_ZENOH_PACKAGE_DIR`. The nested package still supplies
`AxolotyZenohCore` for firmware.

From an Axoloty checkout, build the enabled product with
`swift build --product AxolotyZenoh --traits Zenoh` in the pinned development
container. The default trait set leaves the Zenoh implementation disabled.
Swift Build 6.4 may report a missing `zenohc.pc` while planning a default root
build. The default build requires neither the SDK headers nor the shared
library.

## Run the host example

The standalone package at [`Examples/ZenohHost`](../../Examples/ZenohHost)
enables the `Zenoh` trait on its local Axoloty dependency and uses the root
`AxolotyZenoh` product.

The steps below use the pinned Linux container. On macOS arm64, see
[Run the host example natively on macOS](#run-the-host-example-natively-on-macos).

First run the live tier. It downloads the pinned `zenohd` and
`zenoh-c` archives, verifies their SHA-256 checksums, and runs the binding's
live integration suite. It also runs an opt-in routerless peer scenario in the
same tier:

```sh
CONTAINER_NETWORK=host make test-tier TIER=zenoh-live BUILD_DIR=.build
```

The tier stores the verified router under
`.build/zenoh-live/dependencies/router/unpacked`. Start that binary in the
pinned container. The fallback locates `zenohd` if a later archive changes its
directory layout:

```sh
CONTAINER_NETWORK=host .devcontainer/run.sh sh -c 'router=/workspace/.build/zenoh-live/dependencies/router/unpacked/zenohd; if [ ! -x "$router" ]; then router=$(find /workspace/.build/zenoh-live/dependencies/router/unpacked -type f -name zenohd -print -quit); fi; test -n "$router"; exec "$router" -l tcp/0.0.0.0:7447'
```

In a second terminal, start the subscriber in the pinned development container:

```sh
CONTAINER_NETWORK=host \
CONTAINER_ENV_VARS='PKG_CONFIG_PATH LD_LIBRARY_PATH' \
PKG_CONFIG_PATH=/workspace/.build/zenoh-live/dependencies/zenoh-c/unpacked/lib/pkgconfig \
LD_LIBRARY_PATH=/workspace/.build/zenoh-live/dependencies/zenoh-c/unpacked/lib \
.devcontainer/run.sh swift run --package-path Examples/ZenohHost ZenohHost listen tcp/127.0.0.1:7447 demo
```

The subscriber prints `LISTENING channel=demo` when its runtime starts. In a
third terminal, send one message through a second host runtime:

```sh
CONTAINER_NETWORK=host \
CONTAINER_ENV_VARS='PKG_CONFIG_PATH LD_LIBRARY_PATH' \
PKG_CONFIG_PATH=/workspace/.build/zenoh-live/dependencies/zenoh-c/unpacked/lib/pkgconfig \
LD_LIBRARY_PATH=/workspace/.build/zenoh-live/dependencies/zenoh-c/unpacked/lib \
.devcontainer/run.sh swift run --package-path Examples/ZenohHost ZenohHost send tcp/127.0.0.1:7447 demo '{"privateData":{"message":"hello from host B"}}'
```

The payload is JSON text. `ZenohHost` encodes it as deterministic `axoloty/1`
CBOR before it publishes, because `axoloty/1` carries CBOR on the wire. The
subscriber prints the received CBOR bytes:

```text
RECEIVED channel=demo bytes=40 hex=a16b7072697661746544617461a1676d6573736167657168656c6c6f2066726f6d20686f73742042
```

Stop the subscriber and router with Ctrl-C. `PUBLISHED` means the Zenoh
session accepted the publication. It does not confirm delivery to the
subscriber.
See [`docs/dependencies/zenoh.md`](../dependencies/zenoh.md) for the pinned
versions, artifacts, and live-tier details.

Use the command form `ZenohHost <mode> <endpoint> <channel> [payload]`. The
endpoint follows the mode. Use a valid Coaty Channel JSON payload with `send`;
the example encodes it as `axoloty/1` CBOR before publishing.
`ZenohBindingConfiguration` defaults to `tcp/127.0.0.1:7447` in client mode,
but this example passes the endpoint explicitly. Both processes must use the same namespace and
channel identifier. The example uses namespace `zenoh-example`.

### Run the host example natively on macOS

On macOS arm64, the live tier runs with the native toolchain. It provisions the
pinned `aarch64-apple-darwin` archives under the same `.build/zenoh-live`
directory:

```sh
swift run --package-path Tools axoloty-tool test-tier zenoh-live
```

Start the verified router:

```sh
.build/zenoh-live/dependencies/router/unpacked/zenohd -l tcp/127.0.0.1:7447
```

The example reads `zenohc.pc` through `PKG_CONFIG_PATH`. SwiftPM drops the
runtime search path from pkg-config output, so pass it to the linker. In a
second terminal, start the subscriber:

```sh
ZC="$PWD/.build/zenoh-live/dependencies/zenoh-c/unpacked/lib"
PKG_CONFIG_PATH="$ZC/pkgconfig" swift run --package-path Examples/ZenohHost -Xlinker -rpath -Xlinker "$ZC" ZenohHost listen tcp/127.0.0.1:7447 demo
```

In a third terminal, send one message:

```sh
ZC="$PWD/.build/zenoh-live/dependencies/zenoh-c/unpacked/lib"
PKG_CONFIG_PATH="$ZC/pkgconfig" swift run --package-path Examples/ZenohHost -Xlinker -rpath -Xlinker "$ZC" ZenohHost send tcp/127.0.0.1:7447 demo '{"privateData":{"message":"hello from host B"}}'
```

The subscriber prints the same `RECEIVED` line as on Linux.

## Embedded smoke scenario

The embedded Zenoh implementation and its smoke scenario live in
[`phynics/axoloty-embedded`](https://github.com/phynics/axoloty-embedded).
See that repository for current scope and setup. This repository does not contain
firmware instructions or device credentials.

## Troubleshooting

Work from the outside in: confirm that the package builds and loads `zenoh-c`,
then that a session opens, then that frames move, and finally that the runtime
accepts them.

### Build and load failures

| Symptom | Cause and fix |
|---|---|
| SwiftPM cannot find the `zenohc` pkg-config package, or `zenoh_commons.h` is missing | `CZenohC` resolves `zenoh-c` only through pkg-config. Point `PKG_CONFIG_PATH` at the `lib/pkgconfig` directory of the pinned archive, as the example commands above do. An archive unpacked outside `/usr/local` needs its `zenohc.pc` `prefix` line rewritten; see [`docs/dependencies/zenoh.md`](../dependencies/zenoh.md). Default Core builds run without `zenoh-c`. |
| Linux: `libzenohc.so: cannot open shared object file` at launch | The library linked but is not on the loader path. Set `LD_LIBRARY_PATH` to the archive's `lib` directory. |
| macOS: `Library not loaded: @rpath/libzenohc.dylib` at launch | SwiftPM drops the runtime search path from pkg-config output. Pass `-Xlinker -rpath -Xlinker <zenoh-c>/lib`, as in [the macOS steps](#run-the-host-example-natively-on-macos). |
| The session opens but behavior differs from these docs | Use the pinned versions from [`docs/dependencies/zenoh.md`](../dependencies/zenoh.md) for both `zenohd` and `zenoh-c`. Other versions and other host architectures are not qualified. |

### Sessions open but nothing arrives

| Symptom | Cause and fix |
|---|---|
| `publishedFrames` rises on the sender but `receivedFrames` stays at zero on the receiver | Routes include the namespace and the channel or object identifier, so both runtimes must use the same namespace and identifier. Separate namespaces are intentionally isolated and require separate discovery and lifecycle. Zenoh v1 keeps no history: a subscriber that starts after a publication never receives it, and `PUBLISHED` confirms only that the local session accepted the frame. |
| `receivedFrames` rises but the application sees no event | `malformedFrames` counts inbound routes the runtime could not parse, and each one emits a `malformedFrame` diagnostic. Payloads that are not valid for their operation family are rejected by the protocol processor and reported as a rejected transition, not delivered to handlers. Validate the payload against the Coaty operation, for example a Channel payload with `privateData`. |
| An MQTT agent, such as CoatyJS, never sees Zenoh traffic | Axoloty does not bridge transports. A runtime receives only what its own binding carries, so MQTT peers and Zenoh peers do not see each other's traffic. |

### Read diagnostics

Call `await runtime.diagnosticsSnapshot()` on the host runtime. The snapshot
includes transport counters and runtime lifecycle counters. Read router logs
when the binding counters show a session failure but do not explain why the
router rejected or lost a connection.

| Symptom | Inspect |
|---|---|
| Router is not reachable | Check that `zenohd` is running and that its listener matches the binding endpoint. Inspect `sessionOpens` and `sessionFailures`, but do not treat a successful session open as proof of a router connection. Check router logs and network reachability. After an established connection drops, inspect `transportFailures` and `reconnects`. |
| An endpoint is refused | `ZenohBindingConfiguration` throws a `ZenohBindingConfigurationError`, and `ZenohBinding` maps it to `AxolotyError.invalidConfiguration`. An endpoint must not be empty or longer than 512 bytes, and must not contain whitespace, quotes, backslashes or non-ASCII bytes. Client mode needs a connect endpoint and refuses listen endpoints. Router mode needs a listen endpoint. |
| An entry point does not start | Another process may use the port of `listenEndpoints`. |
| Peers do not discover each other | Peer mode listens on an ephemeral port, so a fixed connect endpoint is not a discovery address. Confirm that multicast scouting is enabled, or pass the peer's actual reachable endpoint. Check that the network forwards multicast traffic. |
| A host runs, but nobody gets its messages | `linkCount` in `diagnosticsSnapshot()` is 0 while no other host is connected. |
| Peers need about 10 seconds until messages arrive | `gossipScoutingEnabled` is on together with multicast scouting. Leave it off, or wait before the first message. |
| Oversized frames | Inspect `oversizedSamples` for keys or payloads above configured limits. `receivedFrames` counts frames admitted to the runtime callback. |
| The runtime goes to `.reconnecting` with `capacityExceeded` and `receiveDrops` increases | A receive queue was full and messages were lost. See [Bursts and full queues](#bursts-and-full-queues). |
| `receiveDrops` increases and the runtime stays `.running` | A message was dropped because its checksum did not match, or because its route was not valid. See [Damaged messages](#damaged-messages). |
| External route subscription is rejected | The host binding accepts at most six exact external routes per session. Routes containing `*` are not exact Zenoh key expressions. Exact external routes are not namespace-scoped: use distinct route names per namespace to isolate external IO. See the [documented MQTT and Zenoh route difference](../../Packages/AxolotyZenoh/CONFORMANCE.md#mqtt-and-zenoh-protocol-trace-parity-811). |
| Router loss and recovery debounce | The binding reports loss only after all connected routers remain absent for one second. Inspect `sessionFailures`, runtime state, `transportFailures`, `reconnects`, and `transportReconnects`. A short router interruption can end before the debounce and produce no reconnect. `possiblyLostFrames` also counts the messages of such an interruption. Peer and router mode never report router loss. They lower `linkCount`, and `possiblyLostFrames` counts the messages of the last 30 seconds. |
| Live tier does not run | `zenoh-live` requires Linux x86_64 with host container networking, or macOS arm64 with the native toolchain. Check the tier output and `.build/zenoh-live` logs. The tier provisions pinned artifacts and verifies their checksums. |

For the full transport boundary, fixed capacities, and conformance rules, see
[`Packages/AxolotyZenoh/CONFORMANCE.md`](../../Packages/AxolotyZenoh/CONFORMANCE.md).
For the rationale behind the package boundary and host artifacts, see
[ADR 0007](../adr/0007-zenoh-adapter-package-boundary.md) and
[ADR 0006](../adr/0006-zenoh-host-dependency-packaging.md).
