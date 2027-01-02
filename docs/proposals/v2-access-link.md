# Access link design (later work)

**Not part of v2.** On 2 January 2027 the owner moved the iPhone, the access
link, forwarding between transports and Bluetooth out of v2. This page keeps
what the design council wrote about them on the same day, so that later work can
start from it. The text of the council is unchanged below the first three
sections. The [v2 specification](./v2-spec.md#133-the-door-for-the-access-link)
keeps three things in `axoloty/2` for this design.

## Why it moved

The owner checked two facts on 2 January 2027 and then dropped the iPhone from
v2.

- An iPhone app can serve requests only in the foreground. About 30 seconds
  after a lock or an app switch, iOS suspends the app and ends its connections.
  The other side hears nothing unless it sends. Apple documents one exception in
  iOS 26: a task that the user starts on the phone and that reports progress.
- Upstream Zenoh publishes no iOS build and tests none. A `zenoh-pico` client
  runs in one App Store app over plain TCP. Nobody has shown an encrypted link,
  multicast scouting or a suspended app.

## What the owner decided for later

- A phone does not join the core network. It finds one node and sends its
  requests through that node.
- A phone serves only in the foreground. When the app leaves the foreground, it
  withdraws its objects, and each open Call to it ends with a stated outcome.
- The access link depends only on a reliable ordered byte stream, so that
  Bluetooth can carry it. Embedded devices and phones can then join through a
  relay where Wi-Fi does not reach.
- A participant of the size of a device must fit the link.
- The phone application is Gnostic.

## What a later review found

One council seat reviewed the v2 specification on 2 January 2027 against this
design. Three points matter here.

- A leaf that advertises nothing must still bound its replies. The specification
  now permits the receive limits on a request.
- The loss of a link must end the open Calls to that participant, and not only
  its objects. The specification has that rule for a lost Zenoh token. Rules L17
  and L18 below need the same addition.
- The identity model must permit a forwarder. The specification requires that
  of the identity ADR.

## How the names differ

The council text says attachment generation. The specification says session
number. Both name the second field of the header. The council text also numbers
the goals in the earlier order, in which protected links are goal 6.

| Term of the council | Meaning |
| --- | --- |
| Mesh participant | A participant with a link to the Zenoh network. |
| Leaf | A participant with one access link to one access node. |
| Access node | A host that accepts access links and forwards for its leaves. It can have a Zenoh session. |
| Interest | An expression that states which frames a participant wants. |

## Rules that left the specification

These rules of the council draft mention a leaf or an access node. Their numbers
are free in the specification.

- **L13.** An access node with a Zenoh session MUST declare one such token for
  each accepted leaf. The key MUST hold the source, epoch and attachment of the
  hello. The node MUST declare it before it forwards a frame of that leaf. It
  MUST release that token alone. Without a free token it MUST refuse the leaf.
- **L15.** An access node MUST then send a `loss` record to each affected leaf.
- **L17.** When an access link ends, the node MUST release the token of that
  attachment. If it holds no newer attachment, it MUST send a `loss` record to its
  other leaves and end the objects for its application.
- **L18.** A leaf MUST apply a `loss` record at once, unless it saw a higher
  attachment of that source and epoch. A lower epoch has no effect.
- **Q6.** An access link has no delivery sequence. A node that drops frames MUST
  send a gap record.
- **C8.** An access node MUST accept the largest frame that its namespace admits.
- **Z4.** An access node MUST check the attachment before it forwards to a leaf.
  It MUST add one when it publishes a frame of a leaf. Access links carry none.

A leaf that needs a loss report at its peers MUST advertise one object. One seat.

Rule L13 needs a change of the Zenoh façade. Today a session has one token, and a
second declaration returns `CAPACITY_EXCEEDED`.

**Dissent (K9).** Astra says that a closed access attachment does not prove that
the participant has no other path, for example during a move.

**Dissent (rule L17).** Fable wants the node to wait 2.5 seconds for a new
attachment before it reports the loss.

**Dissent (rule L12).** Astra wants a level in the key that separates a session
token from a proxy token.

**Dissent (K10).** Neon wants an optional delivery sequence for each attachment,
so that a leaf can detect shedding in a uniform way.

| Resource | Value | When it is full |
| --- | --- | --- |
| Leaves of one node | 64 | Refuse the hello |
| Interests of one leaf | 16 | Refuse the set |
| Send queue of one leaf (D6) | 256 frames and 1 MiB, at least the largest admitted frame | Rule A15 |
| Queued leaf data of one node | 128 MiB | Refuse or close the slow leaf |
| Control record payload | 4,096 bytes | Close |
| Retired attachments for echo | 128 for 5 seconds | Report lost echo discrimination |
| Incomplete handshakes of a node | 16 | Refuse the connection |
| Handshake step | 5 seconds | Close |
| Ping period and silence limit | 5 and 15 seconds | Close |
| Configured endpoints of a leaf | 0 to 4 | Configuration error |
| Source IDs of one credential | 1 to 4 | Refuse the credential |

**Dissent (rows of this table).** Astra wants 8 leaves and 4 handshakes for the
first fixture.

**Dissent (D6).** Astra wants 32 records and 16 MiB for each leaf.

The council also asked for a test of an access link on the ESP32-C6.

1. The device firmware stays on Zenoh until a test shows a better carrier.
2. Test an access link on the ESP32-C6 against the current Zenoh path, with the
   same application, limits and faults. Measure TLS on both paths, and a
   pre-shared key as a fallback.
4. The test also records reconnect time, failover, Wi-Fi retention, a boot with no
   wall clock, and the node cost at 200 device links. The 200 links need their own
   declared budgets and promise no support.
5. The test has a budget of one week. During that week only the rewrite of the
   `zenoh-pico` recovery code waits. If the week ends without a result, that work
   resumes. Work that does not depend on the carrier continues, such as the
   refusal reasons of
   [Embedded #220](https://github.com/phynics/axoloty-embedded/issues/220).

## 13. Access links

**Council.** The first iPhone role is an access client. A device can use an
access link too (section 17). Nobody qualified Zenoh on iOS.

### 13.1 Records (D3)

- **A1.** A record MUST be `type` (1 byte), `routeLength` (2 bytes),
  `payloadLength` (4 bytes), route and payload, in network byte order. A receiver
  MUST check type, state, lengths and reserved space before it copies.
- **A2.** A control record MUST have no route, and its payload MUST be one CBOR
  item. A data record has a nonempty route and payload.

| Type | Name | Direction | Body |
| --- | --- | --- | --- |
| 1 | HELLO | Leaf to node | `[2, namespace, sourceID, epoch, attachment, capabilities, routeMax, payloadMax]` |
| 2 | WELCOME | Node to leaf | `[2, namespace, nodeID, nodeEpoch, nodeAttachment, capabilities, routeMax, payloadMax]` |
| 3 | INTEREST | Leaf to node | `[generation, [interest, …]]` |
| 4 | ACCEPT | Node to leaf | `[generation]` |
| 5 | DATA | Both | Route and unchanged payload |
| 6 | PING | Both | `[]` |
| 7 | LOSS | Node to leaf | `[sourceID, epoch, attachment, reason]` |
| 8 | GAP | Node to leaf | `[generation, scope, reason]` |
| 9 | CLOSE | Both | `[reason]` |
| 10 | REFUSE | Node to leaf | `[phase, generation, reason]` |

- **A3.** Capability bit 0 means heartbeat reporting. Bit 1 means a working mesh
  path and appears only in WELCOME. Other bits MUST be 0.
- **A4.** An interest is `[target, event, filter, source]`. A null matches a whole
  level. A filter that is not null needs an exact event. A set holds 0 to 16
  distinct interests, and its generation starts at 1.
- **A5.** An ordinary leaf MUST select only `all` and its own ID as target. An
  authorized observer MAY use a null target in its namespaces.
- **A6.** LOSS reason 1 means an ended attachment, and reason 2 a lost mesh token.
  GAP scope 1 means all selected data, 2 mesh evidence and 3 a request to
  announce objects again. REFUSE phase 1 means hello and phase 2 interest.

### 13.2 States

- **A7.** A leaf MUST have at most one active attachment. It forwards nothing and
  accepts no connection.
- **A8.** A node MUST check the hello and reserve the queue, the interest space
  and the token before WELCOME. It MUST refuse a lower or equal generation of the
  same epoch.
- **A9.** A successful hello with a higher generation or epoch MUST retire the
  older attachment at that node, without a loss signal. The node MUST declare the
  new token before it releases the old one. A failed new attachment follows rule
  L17.
- **A10.** No data moves before the node accepts the first interest set. Each
  ACCEPT marks the boundary: old selections come before it or get a gap. A refused
  replacement MUST keep the active set.
- **A11.** The node MUST admit a data record only if namespace, source, epoch and
  generation match the hello. Otherwise it MUST close the link.
- **A12.** Each side MUST send a PING in each period. Any valid record restarts
  the silence timer. A side MUST close after the silence limit. A transport
  keepalive does not count.
- **A13.** A resumed or moved leaf MUST start a new attachment and a new
  observation generation, restore its interests and announce its objects. It MUST
  try another endpoint after it loses its node. It MUST NOT send an admitted
  request again. An interrupted record MUST NOT resume on another attachment.

### 13.3 Forwarding

| Input | Node application | Other leaves | Zenoh network |
| --- | --- | --- | --- |
| Publication of the node application | Local publication rules | Each matching leaf one time | One time, if available |
| Frame of a leaf | Deliver if it matches | Each matching leaf one time | One time, if available |
| Frame from the Zenoh network | Deliver if it matches | Each matching leaf one time | Never |
| Echo of a frame that the node published | Suppress | Suppress | Never |

- **A14.** The node MUST suppress a mesh frame as its own only in one of two ways.
  One is an exclusion at the source. The other is a match of source, epoch and
  generation against its own session, active links or retired links. It MUST NOT
  suppress by source ID alone.
- **A15.** On a full leaf queue, the node MUST drop droppable frames first and
  send a GAP from reserved space. If other work cannot queue, it MUST close that
  link only.
- **A16.** The node MUST forward route and payload bytes without a change. It MUST
  NOT send a frame back to its origin. It MUST NOT send a leaf a frame above the
  limits of its hello. It MUST drop, count and report it with a GAP.
- **A17.** The node MUST forward a well-formed frame with an unknown event code or
  even extension key, if an interest matches. One seat.
- **A18.** A lost or full mesh session MUST reach each affected leaf as a GAP.
- **A19.** An access node without a mesh link is legal.

The façade exposes no origin of a received sample today.

### 13.4 Discovery

- **A20.** The node announces the DNS-SD service `_axoloty2._tcp`.

| TXT key | Value |
| --- | --- |
| `v` | `2` |
| `i` | Node ID |
| `s` | `mtls`, `server` or `trusted`, as configured |
| `c`, `r`, `p` | Capabilities, route limit, payload limit |
| `n` | Namespace, only when `s` is `trusted` |

- **A21.** A leaf MUST treat a record as an address only, and MUST bound what it
  accepts. A record holds no secret and no trust anchor. A leaf that requires a
  protected link MUST NOT connect to an unprotected one.
- **A22.** A leaf MAY hold up to 4 configured endpoints. With none, it uses
  discovery alone. It tries one candidate at a time, configured ones first. It
  retries after 1, 2, 4, 8, 16 and then 30 seconds (P).
- **A23.** The listener is its own opt-in product. The iPhone client uses the
  system network framework and links no SwiftNIO module.

The record protocol does not depend on a listener library. SwiftNIO is the
proposed listener on Linux. **Pending.** [`AGENTS.md`](../../AGENTS.md) permits
NIO only in `AxolotyMQTT` today.

Bridging of two shared networks and translation between profiles are not part of
this design. Two Zenoh networks join with entry points, as today.

**Problem solved.** A phone gets access through one node, and local delivery
survives a lost Zenoh link. **Cost.** The node is a point of trust and of
failure. It needs an echo rule, a listener on Linux and a second binding to
qualify.

**Dissent (K15).** Astra wants a comparison with WebSocket on a real iPhone
before every supported access client commits to this framing.

**Dissent (rule A9).** Astra wants the older link to stay until the node accepts
the first interest set of the new one.

**Dissent (D3).** Neon wants CBOR maps in control records, which grow without
moving positions.

**Dissent (rule A20).** Astra wants the service name `_axoloty._tcp`.

## Security rules of the council

**Council.** Goal 6 ships when its measures pass. Core 2.0 reserves its settings
now, and extension keys can carry later fields.

| Link | Protected | Trusted network |
| --- | --- | --- |
| Access link | TLS 1.3, rules S2 to S4 | Plain TCP is legal, rule S5 |
| Zenoh, each link | Not available in Core 2.0, rule S7 | As today, rule S8 |

- **S1.** The configuration MUST state for each link whether it is protected. A
  protected link MUST NOT fall back.
- **S2.** On a protected access link, the leaf MUST verify the node certificate
  against the deployment authority only and MUST reject public roots.
- **S3.** The leaf MUST check that the certificate names the node, its namespace
  and the right to forward.
- **S4.** What the node verifies of the leaf in Core 2.0 is the owner decision 12
  of the table below. The council recommends
  mutual certificates. Goal 6 requires certificates on both sides.
- **S5.** A trusted-network link has no proof of identity. The node MUST still
  apply rules A5 and A11. The listener MUST bind only configured interfaces.
- **S6.** A credential names 1 to 4 source IDs, its namespaces and a set of
  privileges: participant, forwarder, observer.
- **S7.** A runtime MUST refuse a request for a protected Zenoh link. This lasts
  until an ADR supersedes ADR 0025, the pin has fixes for 2910 and 2711, and a
  test shows them.
- **S8.** On a trusted Zenoh link no node verifies a source. No document MAY claim
  source verification there.
- **S9.** For verified source authorization, a node permits a participant to
  publish and declare tokens only for its own sources. It permits subscriptions
  only for `all` and own targets.
- **S10.** A forwarder MAY subscribe to transit traffic of its namespaces. It MAY
  publish and declare tokens for the leaves that it admitted itself. No other node
  can verify this.
- **S11.** An observer MAY subscribe to other targets. It publishes only its own
  source. The default of a node is no observer.
- **S12.** Enforcement comes in this order: admission, then rule S9 on access
  links, then rule S9 on Zenoh. The last step needs a test of the pinned release
  with routers, clients and multicast peers.
- **S13.** A deployment MUST NOT be called protected unless each of its links is
  protected. Each unqualified protection MUST be documented.
- **S14.** The successor of ADR 0025 states enrollment, revocation, credential and
  authority replacement, and trusted time.
- **S15.** A deployment that claims service during certificate replacement MUST
  show failover.

Core 2.0 trusts a forwarder. End-to-end signatures wait for a consumer that states
which frames need them.

**Problem solved.** Each link has one stated guarantee, and no document claims
more than a test shows. **Cost.** In Core 2.0, a deployment with a Zenoh link
cannot be called protected.

The council left one decision about this link to the owner.

12. **Access link in Core 2.0.** What does a protected access link verify?
    Recommendation: mutual certificates, plus an explicit trusted-network mode, 2
    of 3.

| Option | Seats | Cost |
| --- | --- | --- |
| Mutual certificates, plus an explicit trusted-network mode | Astra, Fable | Enrollment of each phone joins the first release with a protected access link |
| Trusted network only in Core 2.0. Keep the settings for goal 6 | Neon | Phone traffic crosses Wi-Fi without encryption until goal 6 |
| Certificate of the node only | None in round 5 | The node cannot verify the source of a leaf |
