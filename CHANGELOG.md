# Changelog

All notable changes to Axoloty are documented in this file.

Axoloty is a modernized fork of
[CoatySwift](https://github.com/coatyio/coaty-swift). Releases made before the
fork, through CoatySwift 2.4.0, remain documented in the
[upstream changelog](https://github.com/coatyio/coaty-swift/blob/master/CHANGELOG.md).

## [Unreleased]

## [1.11.1] - 2027-01-02

### Fixed

- With presence enabled, a peer Advertise that the runtime received before an
  expiry and processed after it now wins the time comparison against it. The
  host raises older Advertise timestamps to the last peer expiry time across
  the runtime, and keeps a queued Deadvertise later than the Advertise before
  it. This keeps a tracked object visible even when later renewals are silent
  (#1416).
- `TestMQTTBroker.stop()` no longer blocks a thread of the Swift concurrency
  pool until the event loops have ended. It returns when the listener and the
  client connections are closed, so tests that stop several brokers in
  parallel cannot block each other (#1418).
- Creating a host runtime needs less stack in a debug build: the request
  ledger is initialized in place. On macOS arm64 the creation now stays below
  the 400 KiB limit of its test (#1418).
- The test suite passes natively on macOS 27 with Xcode 27.3, and the Zenoh
  tests compile there again. The changes are in the tests (#1418).

### Changed

- `docs/testing.md` states what a TLS connection to an untrusted broker reports
  on macOS: the connection is refused, but the error can be `brokerUnavailable`
  after the connection deadline, without the certificate as the cause (#1418).

## [1.11.0] - 2027-01-02

### Added

- `RuntimeEventContext.reportsExpiry` says for each peer Advertise whether
  `presenceExpiries()` will report the end of its lease (#1371).
- `AxolotyRuntime.replace(objectID:object:leaseMS:waitingAtMost:)` changes the
  bytes of an advertised object. It queues the Deadvertise and the new
  Advertise together or refuses both, with or without a lease (#1409).
- `AxolotyRuntime.start(reconnect:)` starts a runtime that restores a lost
  connection itself, as `withRunning` does. `AxolotyRuntime.states()` reports
  the lifecycle state and each change as a stream (#1409).
- `RuntimeEnvelopeCodec` converts a JSON event envelope or object to the
  payload of the transport. For `axoloty/1` it writes deterministic CBOR and
  makes UUIDs only of the identifier fields of the event schema (#1409).

### Deprecated

- `AxolotyRuntime.lifecycleState()`: use `state()`, which also reports a
  runtime that was never started.
- `RuntimeOneWayOperation.associate(_:)` and
  `RuntimeRequest.call(correlationID:payload:timeoutMS:)`. The runtime always
  refused them. Use `.associateInContext(contextName:payload:)` and
  `.call(correlationID:operation:payload:timeoutMS:)` (#1409).
- Four cases that the runtime never produces: `RuntimeObservation.lifecycle`,
  `RuntimeObservation.capabilities`, `RuntimeRejection.staleTransport` and
  `RuntimeEventProvenance.replay`. A `switch` that names them still compiles
  without a warning. Only code that creates one gets the warning.

### Changed

- On `axoloty/1` with presence, a host runtime now reports the end of a peer
  object that has no slot in its object table. It keeps up to 4,096 such leases.
  Before, a peer that was lost while it had no slot ended without a report, also
  when an object of the runtime had taken its slot. An application that reads
  `presenceExpiries()` can get reports that it did not get before. An
  experimental ordered reader gets the end of such an object as `.removed`.
  Static runtimes do not change (#1371, ADR 0028).

- Experimental ordered readers can wait until a commit deadline without
  detaching. They report early departures for an exact source and object,
  deliver new readings while blocking stale answers, and report full repeat
  caches and suppressed answers. Host tests can supply the clock and inspect
  retained reader state (#1408).
- After a reconnect, a leased object whose first Advertise was never sent goes
  out at the first presence tick. Before, it waited for its next refresh, up
  to two ninths of the lease. A leased replacement needs this, because its
  withdrawal is sent again after the reconnect (#1409).

### Fixed

- On macOS, a refused MQTT connection over plain TCP now fails at once with
  its cause. Before, it waited 10 seconds for the binding deadline and reported
  a timeout. Plain TCP on macOS now uses SwiftNIO sockets. TLS on macOS and
  every connection on iOS still use Network.framework (#1411).

## [1.10.0] - 2026-12-31

### Changed

- A runtime with hosted limits no longer copies a payload that has no excess
  capacity when it admits the payload. This makes large messages cheaper (#1403).

### Added

- `AssociateWireData` and `OwnedAssociateWireData` expose the full millisecond
  interval as `updateRateMS: UInt32?`. The owned initializer accepts the same
  label. Use it when constructing or copying rates on 32-bit targets (#1385).
- Experimental, behind `@_spi(AxolotyExperimental)`: `ProtocolDiscoverMatch` compares the
  object types of a Discover exactly, on hosts and devices. `TopicBuilder` can write the
  matching subscription with `writeDiscoverInterest(for:namespace:)` (#1379).
- Experimental: `ProtocolRouteBudget` and `enforcingPublicationLimits()` refuse a
  publication whose route does not fit, before any state changes (#1380).
- Experimental: `withOrderedReader` delivers peer changes in one order across reconnects
  and reports when it loses one (#1382).
- Experimental: `peerTrackingSnapshot()` returns the peer objects that a running host
  tracks (#1371).

### Fixed

- On 32-bit targets, Associate messages with an `updateRate` from 2,147,483,648
  through 4,294,967,295 ms now reach observers and can change local IO routing.
  The existing `updateRate: Int?` returns `nil` for these values on 32-bit
  targets. See the [migration guidance](docs/wire-compatibility.md#associate-update-rate-on-32-bit-targets).

### Documentation

- `docs/protocol/axoloty-1.md` states the rules that an independent peer could not find in
  it (#1386).
- `docs/API.md` describes when others notice a lost MQTT host (#1373) and how to run MQTT
  and Zenoh in one process (#1374).

### Removed

- The automatic macOS check. macOS stays best effort, with a manual procedure (#1401).

## [1.9.0] - 2026-12-27

### Added

- `RuntimeEventContext.isTracked` says if the runtime tracks the peer object of an
  Advertise (#1371). It is `false` when the object table is full. The runtime then cannot
  report that the object expired, see [Object limits](docs/API.md#object-limits).

### Changed

- The static runtime needs less stack on embedded targets (#1367, #1370). For
  `StaticRuntime<2, 512>` on RISC-V, the deepest direct call chain decreases from 20,816
  to 11,312 bytes for `receive`, from 20,976 to 13,392 bytes for `send` and from 16,000
  to 13,696 bytes for `drain`. The API and the behavior do not change. The stack values
  in the 1.8.0 notes were too large, because the check counted unused copies of
  functions. See
  [the corrected values](docs/performance-budgets.md#static-receive-path-stack).

## [1.8.0] - 2026-12-26

Read [Before you upgrade](docs/releases/1.8.0.md#before-you-upgrade) first.

### Changed

- **Breaking for the experimental Zenoh products.** `AxolotyZenoh` and
  `AxolotyZenohCore` publish only what applications and firmware need (#1278). The
  behavior with the default settings does not change. See
  [ADR 0026](docs/adr/0026-smaller-zenoh-api.md).

  | Removed from `AxolotyZenoh` | Use instead |
  |---|---|
  | `ZenohBinding(mode:connectEndpoints:...)` | `ZenohBinding(configuration: try ZenohBindingConfiguration(mode:connectEndpoints:...))` |
  | `ZenohBindingConfigurationError` | `AxolotyError.invalidConfiguration(option:reason:)`, which `ZenohBindingConfiguration` now throws |
  | The setting `receivePayloadCapacity` | `maximumPayloadBytes`, which limits both directions |
  | The settings `maximumProfileKeyBytes`, `receiveKeyCapacity` and `maximumExternalRoutes` | Nothing. The binding always uses the maximum of 256 bytes, 256 bytes and six routes. |
  | `retentionSnapshot()` and `ZenohBindingRetentionSnapshot` | Nothing |
  | `ZenohBindingConfiguration.defaultClientConnectEndpoint` | `"tcp/127.0.0.1:7447"`, which is still the default in client mode |

  `AxolotyZenohCore` no longer publishes the link status, the liveliness functions, the
  allocation statistics, `lostRouterCount()`, `maximumSubscriberCount`, the lists of
  further endpoints, and these members of `ZenohFrameStorage`: `takePayloadBytes()`,
  `release()`, `storedKeyLength`, `storedPayloadLength` and
  `hostedReferencePayloadCapacity`. The C façade does not change.

### Fixed

- The static runtime needs less stack on embedded targets (#1359). In 1.7.0 the
  receive path copied the storage for pending actions to the stack several times. For
  `StaticRuntime<2, 512>` on RISC-V, the deepest receive path decreases from 42,704 to
  25,984 bytes, and it was 28,240 bytes in 1.0.1. The behavior does not change.

## [1.7.0] - 2026-12-25

Read [Before you upgrade](docs/releases/1.7.0.md#before-you-upgrade) first.

### Added

- On Zenoh, a runtime with presence notices after about 3 seconds that a host
  crashed or was stopped by force, instead of after 35 to 45 seconds (#1284). A host
  that loses its power or its network is noticed after about 13 seconds. The
  application sees it in `presenceExpiries()`, as before. All hosts need this
  release. For others the lease still decides. See
  [When a host is lost](docs/transports/zenoh.md#when-a-host-is-lost).
- A publication can wait for room when the queue for outgoing messages is full
  (#1352): `await runtime.publish(message, waitingAtMost: .seconds(5))`. This works
  for one-way operations and typed publications. Until now an application had to try
  again in a loop. See [Wait for room to publish](docs/API.md#wait-for-room-to-publish).

### Changed

- A typed value on `coaty/3` can have up to 256 top-level fields (#1340). The limit
  was 24. This applies to `json()`, `encoded` and `init(encode:decode:)` of
  `RuntimeValueCodec`, in both directions. `object` codecs and every codec on
  `axoloty/1` keep 24. Axoloty 1.6.1 and earlier cannot read a larger typed
  value. See [Limits of fields by role](docs/wire-compatibility.md#limits-of-fields-by-role).
- The protocol core reads the payload of an Advertise once instead of 7 to 10 times
  (#1315). In a release build on x86-64 Linux, an inbound message of 8 MiB takes
  4.8 ms instead of 80 ms in JSON, and 1.0 ms instead of 4.1 ms in CBOR. For the
  default limit of 2 KiB, JSON takes 5 µs instead of 22 µs. Results and errors are
  the same.
- Experimental Zenoh: the pinned `zenoh-c` is 1.10.2 instead of 1.10.0 (#1285).
  Install the new archive on your build machines. The names and checksums are in
  [Host artifacts](docs/dependencies/zenoh.md#host-artifacts).

### Fixed

- The reply of a handler is no longer discarded when the queue for outgoing messages
  is full (#1351). The requester then waited for its deadline. Each handler that runs
  now keeps a place for its reply, in addition to `dispatch`. See
  [Replies when the queue is full](docs/API.md#replies-when-the-queue-is-full).
- The SensorThings registry reports an object above 24 fields or 2,048 bytes as
  `capacityExceeded`, not as `malformedPayload`. It no longer reports large objects
  that are not SensorThings objects (#1340).
- Stopping a runtime while it connects over MQTT no longer waits up to 10 seconds
  (`operationTimeoutMS`) for a broker that accepts the TCP connection and does not
  answer (#1345).

## [1.6.1] - 2026-12-25

### Fixed

- A running host runtime no longer copies its table of 256 objects to the stack
  (#1342). In 1.6.0, one function used up to 1.2 MB of stack in a debug build and
  209 KB in a release build. The threads that run Swift actors on macOS have
  512 KB, so a debug build could crash there at the start or when the connection
  was lost.

## [1.6.0] - 2026-12-25

Read [Before you upgrade](docs/releases/1.6.0.md#before-you-upgrade) first.

### Security

- One crafted message could use up the stack or the processor time of a receiver
  ([GHSA-h552-mqrx-hqr2](https://github.com/phynics/axoloty/security/advisories/GHSA-h552-mqrx-hqr2)).
  - Comparing deeply nested arrays or objects in an object filter needs up to 10 KB
    of stack instead of up to 519 KB.
  - The work limit for unsorted CBOR keys applies to the whole message, and no longer
    to each field.
  - Comparing the root keys of a message has a work limit. 24 keys of up to 3,700
    bytes always fit. A message above the limit is refused.

### Added

- Experimental Zenoh: `gossipScoutingEnabled` sets whether peers tell each other
  about further peers (#1280).
- Experimental Zenoh: `ZenohBindingMode.router` makes an application an entry
  point for other networks, without a separate `zenohd` (#1282).
  `listenEndpoints` gives a host fixed addresses. See
  [Join networks without a central router](docs/transports/zenoh.md#join-networks-without-a-central-router).
- A host runtime reports how many other hosts it is connected to (#1283).
  `linkCount` of `diagnosticsSnapshot()` is the current number, and
  `linkCounts()` streams each change. Only Zenoh reports links. Over MQTT the
  number is `nil`. See [Links to other hosts](docs/API.md#links-to-other-hosts).

### Changed

- **Breaking, experimental Zenoh:** `connectEndpoints` replaces
  `connectEndpoint` (#1282). It is a list of up to four addresses. A client uses
  one and moves to another when it is lost. Write `connectEndpoints: ["…"]`
  instead of `connectEndpoint: "…"`. `ZenohBindingMode` and
  `ZenohBindingConfigurationError` have new cases.
- Experimental Zenoh: gossip between peers is now off by default (#1280). With
  gossip and multicast scouting together, peers on one Mac needed up to 10
  seconds until all were linked. A setup in which peers learn addresses only from
  each other must set `gossipScoutingEnabled` to `true`.
- Experimental Zenoh: for each new link, a runtime announces its objects again
  and repeats its open Discover requests (#1283). A host that joins later sees
  both from each host with a direct link to it, but not from hosts behind an entry
  point. A responder can run twice for one request. The requester still gets
  each object once per host.
- Experimental Zenoh: a peer without a link opens a new session every 30 seconds
  (#1283). It finds other hosts again after its network address changed.
- Experimental Zenoh: `possiblyLostFrames` also counts messages in peer mode when
  a link is lost (#1283).

### Fixed

- Experimental Zenoh: a full receive queue is reported also while messages keep
  arriving (#1301). Before, the runtime could go on for a long time with messages
  missing. It now reports the loss before it delivers any later message.
- A runtime on `axoloty/1` starts with an identity and 24 or more IO endpoints
  (#1300). An array on this profile could not hold more than 24 items.
- `BoundedCBORObject` holds objects up to its `byteCapacity` (#1308). It refused
  objects above 2,048 bytes as invalid, also with a larger capacity.
- A SensorThings `Sensor` can hold an `ObservedProperty` and a
  `UnitOfMeasurement` with texts of full length (#1304). Encoding failed with
  `capacityExceeded` above about 212 bytes for the three texts together. Encoding
  one needs 768 bytes more stack.
- `stop()` during `start()` no longer leaves a task of IO routing or SensorThings
  running (#1305). `start()` then throws, as it does when it is stopped earlier.
- The SensorThings registry handles messages in the order in which they arrive
  (#1303). A sensor that was withdrawn and advertised again at once could be
  missing afterwards. The registry also uses three event streams fewer.
- A session that is lost and recovered again while the runtime still recovers from
  an earlier loss gets all announcements again (#1306). Peers could miss the
  runtime until its next reconnect. With a custom transport for `coaty/3`, the
  runtime could also stay in `.reconnecting` if this happened while IO routing or
  SensorThings started again.
- An object filter on a property name with a backslash, a quote or a control
  character matches (#1309). It never matched, and encoding it again changed the
  name.
- A typed object with many empty optional fields can be created (#1310). It failed
  with `capacityExceeded` because each empty field took one of the 24 places.
- A runtime that sends an `Associate` for one of its own endpoints now acts on it
  (#1302). Before, its association streams did not report the change, and it did
  not subscribe to an external route. With `basicIoRouting`, an actor thus got no
  values from an external source in the same runtime. Applications see more
  changes on the association streams. Handlers for `Associate` on the static
  runtime now also run for one that the runtime sends. Such an `Associate` takes
  up to three places in the dispatch queue instead of one. See
  [Typed IO endpoints](docs/API.md#typed-io-endpoints).
- A host runtime with a payload limit above 64 KiB no longer clears a buffer of
  that size for each typed value (#1313). On Linux, a small value with a limit of
  8 MiB cost about 0.5 ms or more for the buffer, and now costs a few
  microseconds. A value of several MiB can take a few milliseconds longer.
- A runtime on `axoloty/1` handles an Advertise of an application type once
  (#1311). Such a message arrives on two routes. When the object table was full,
  the application got it twice. Otherwise `events()` reported the second one as
  `duplicate`, or as `accepted` with presence. It now reports `ignored`, as on
  `coaty/3`.
- An Advertise is accepted when its object has more than 24 properties (#1307).
  It was refused as `malformedPayload`. `ownedEvent()`, the owned event types and
  `WireWriter.writeRawField` accept such an object too. Typed contracts, IO
  routing and SensorThings still read at most 24 fields. A typed observer now
  gets `undecodable` for such an object, and no longer nothing. A repeated
  property is still refused. Very large objects with many properties are refused
  too. See
  [Reader structure limits](docs/wire-compatibility.md#reader-structure-limits).

## [1.5.0] - 2026-12-24

Read [Before you upgrade](docs/releases/1.5.0.md#before-you-upgrade) first.

### Added

- A host runtime reports messages that a lost connection may have taken with it
  (#1276). `possiblyLostFrames` of `diagnosticsSnapshot()` counts them, and the
  `transportFailed` diagnostic names the number. It is an upper limit, and the
  runtime does not send these messages again. A transport of your own reports
  them with `RuntimeTransportDiagnostics.recordPossibleLoss(_:)`. See
  [Messages lost with the connection](docs/API.md#messages-lost-with-the-connection).

### Changed

- Over Zenoh, each message carries a checksum of its route and payload as the
  Zenoh attachment (#1291). It adds about 10 bytes. Older peers ignore it, and
  their messages are still accepted. `ZenohResult` has the new case
  `damagedFrame`.
- Over Zenoh, a payload up to 2,048 bytes now waits when the router is slow
  (#1276). Before, Zenoh dropped it and reported success. Larger payloads
  already waited.
- A host runtime tracks 256 objects and queues 256 received messages (#1274).
  Both limits were 64. The defaults of `RuntimeCapacities` rise too, so you
  change nothing. Pass `ingress: 64` or `protocolMaximumObjects: 64` to keep the
  old limits. A hosted runtime holds 320 payloads in each direction instead of
  64, and still at most 128 MiB. A host runtime needs about 80 KB more memory.
  Static runtimes and firmware keep their limits.
- On `axoloty/1`, a full object table no longer refuses objects (#1275). This
  includes static runtimes and firmware. An Advertise of a peer that cannot be
  tracked is delivered, and with presence it is delivered again with each
  refresh. A new object of the runtime itself takes the slot of a peer object.
  `coaty/3` already worked this way. There is no `capacityExceeded` diagnostic
  for a peer object any more: compare `activeObjects` with
  `capabilities.maximumObjects`. See
  [Object limits](docs/API.md#object-limits) and
  [ADR 0021](docs/adr/0021-untracked-objects-on-axoloty-1.md).

### Fixed

- Over Zenoh, a message that was damaged on the way no longer reaches the
  application (#1291). Zenoh can damage a message when a slow router makes a send
  wait for 5 seconds. In 1.4.0 this was possible above 2,048 bytes. The runtime
  drops the message and counts it in `receiveDrops`. Both peers need this
  version. See [Damaged messages](docs/transports/zenoh.md#damaged-messages).
- Over Zenoh, a send that waits for a slow router no longer stops the runtime
  from receiving (#1290). In 1.4.0 this happened with payloads above 2,048 bytes,
  for up to 5 seconds. Such a send also no longer blocks a thread of Swift
  Concurrency.
- A burst of received MQTT messages no longer ends a runtime that takes them
  more slowly than they arrive (#1277). The binding stops reading for a short
  time, and the broker keeps the messages. The limits are in
  [Queue limits](docs/API.md#queue-limits).
- An unread `dropOldest` stream no longer ends a hosted runtime (#1273). Unread
  events used up the 64 payloads that the runtime can hold for received
  messages. They now have a budget of their own, so a hosted runtime with unread
  streams can hold up to 128 MiB more.
- A broker that keeps the connection open but reads nothing no longer holds up
  `reconnect()` and the automatic reconnect of `withRunning` over MQTT (#1249).
  Before, both waited for the message that was being sent, without a limit. Now
  the runtime closes the lost connection after a further `operationTimeoutMS`
  and sends a one-way message again on the new connection. If you send large
  payloads over a slow link, check the
  [time that each message has](docs/API.md#reconnecting).

## [1.4.0] - 2026-12-24

Read [Before you upgrade](docs/releases/1.4.0.md#before-you-upgrade) first.

### Added

- `RuntimeObjectContract.deadvertisement(objectID:)` withdraws an advertised
  object (#1213). You no longer write the Deadvertise payload for the wire
  profile yourself. `publish` throws `RuntimePublicationError.notAdmitted` for
  an object that the runtime does not advertise.
- `AxolotyRuntime.observeDepartures` reports withdrawn objects and peers that
  leave (#1214). Each Deadvertise gives one `RuntimeDeparture` with its
  `objectIDs`; the sender is `context.sourceID`. The peer itself left when
  `objectIDs` contains its source ID. This covers a graceful stop and an MQTT
  last will, and both need a peer built with `identity:`. See
  [Departures](docs/API.md#departures).
- `RuntimeValueCodec.json()` is a codec for `Codable` types on `coaty/3`
  (#1216). On `axoloty/1` it refuses every value with a reason that names the
  profile, so write a codec by hand for that profile. `Codable` drops unknown
  fields and the exact text of numbers: to change an object that another
  application owns, use `encoded`. `Date` properties, NaN and infinity are
  refused. See [Typed contracts](docs/API.md#typed-contracts).
- `UUID16` is `Codable` as lowercase text in host builds (#1216).
  `UUID16(uuid)` and `UUID(uuid16)` convert to and from Foundation's `UUID`. If
  your application already declares `UUID16: Codable`, remove that declaration.
- `RuntimeBuilder.respondToDiscovery(of:)` and `respondToQuery(of:)` answer
  Discover and Query requests for one object type (#1215). The runtime runs the
  first registration that matches, so responders for different types can share
  one runtime. Return `nil` to send no reply. A Discover with only an `objectId`
  names no type, so the runtime asks the typed Discover responders in turn until
  one replies. Requests with `externalId`, `coreTypes`, a filter or a join still
  need a raw handler; register it after the typed responders. See
  [Object responders](docs/API.md#object-responders).

### Fixed

- The object filter operators `contains` and `notContains` now give the results
  of CoatyJS (#1204). **Check your filters before you upgrade:**
  - `contains` no longer looks for a part of a string. `contains "ell"` does not
    match `"hello"` any more, and `notContains "ell"` now does. Use `like` with
    `%ell%` instead.
  - Arrays are compared on all levels: `[{"a":1,"b":2}]` now contains
    `[{"a":1}]`.
  - An object as the operand no longer matches an array. Write `[{"a":1}]`
    instead of `{"a":1}`.
  - Strings above 512 characters are compared too.
  - Very large nested values can exceed a new work limit. Then neither operator
    matches. See [Object filters](docs/protocol/coaty-core-3.md#object-filters).
- `AxolotyRuntime.io.publish` returns `.notAssociated` while the runtime is not
  running, for example during a reconnect (#1186). Before, it returned
  `.rejected(.malformedPayload)` although the value was fine. Read
  `AxolotyRuntime.state()` to tell "not running" from "no association". A handle
  from another runtime is now `.rejected(.invalidEndpoint)` in every state.
- MQTT: a runtime now notices a broker that vanished without closing the
  connection, for example after a power loss (#1203). It pings the broker every
  25 seconds, also during other traffic, and goes to `.reconnecting` if no
  answer arrives within `operationTimeoutMS`. Before, an idle runtime could stay
  in `.running` until TCP gave up. If you send large payloads over a slow link,
  use a larger `operationTimeoutMS`, because a ping can wait behind them.
- MQTT: `stop()` and `close()` now return when the broker keeps the connection
  open but reads nothing (#1248). Before, a stuck publication could hold them up
  without a limit, although 5 seconds are documented. After these 5 seconds the
  DISCONNECT now gets one more second, and then the connection closes without
  it. The broker publishes the last will in that case.
- A decimal number in a `coaty/3` object now decodes to the nearest `Double`
  (#1205). Before, some ordinary decimals decoded to a neighbouring value, for
  example `1.14` to `1.1400000000000001`. A decoded value can therefore change in
  its last digits. `JSONNumberView.doubleValue` documents the exact range, which
  covers up to 17 significant digits between 1e-15 and 1e44. `axoloty/1` is not
  affected.
- The runtime handles connection losses and recoveries in the order in which the
  transport reports them (#1206). Before, a runtime that had already recovered
  once could stay in `.reconnecting` although its transport was healthy again,
  and an extra recovery notice could hide the next loss. This affected only
  transports that report recoveries, such as experimental Zenoh, and not MQTT. A
  custom transport must report a loss before its recovery.
- The reason in `notEncodable(reason:)` now names the error that a
  `RuntimeValueCodec` threw. Before, the reason could end after "the value codec
  failed:".
- Experimental Zenoh: a receive error at the moment when the router returns no
  longer puts the runtime back in `.running` without a receive loop (#1237). The
  runtime stays in `.reconnecting`, so a reconnect restores the connection.
- Experimental Zenoh: a host no longer loses messages when more than four arrive
  within 10 ms (#1255). The receive queue of a subscription now holds 1,024
  frames instead of 4, and the runtime takes them as fast as it can process
  them. If the queue is full, the runtime now goes to `.reconnecting` with the
  code `capacityExceeded`; before, it only counted a `receiveDrops`. See
  [Bursts and full queues](docs/transports/zenoh.md#bursts-and-full-queues).

## [1.3.0] - 2026-12-23

Read [Before you upgrade](docs/releases/1.3.0.md#before-you-upgrade) first.
Applications that talk to CoatyJS or to older Axoloty peers also need the
[CoatyJS migration guide](docs/migration/coaty-parity.md).

### Added

- Scoped requests and observations for the host runtime (#1128).
  `AxolotyRuntime.withRunning` starts a runtime and closes it on every exit.
  `first` and `collect` send one request and return its replies by a deadline.
  A scoped `observe` streams events while a closure runs.
  `RuntimeReceipt.requireAdmission()` throws when the runtime refused an
  operation. See
  [Scoped requests and observations](docs/API.md#scoped-requests-and-observations).
- `withRunning` reconnects by itself after a lost connection, with growing waits
  from 500 ms to 30 s. Pass `reconnect: .manual` to turn this off. Applications
  that use `start()` or `run()` must still call `reconnect()`. See
  [Reconnecting](docs/API.md#reconnecting).
- Typed contracts for Calls, objects and Channels: `RuntimeCallContract`,
  `RuntimeObjectContract`, `RuntimeChannelContract` and `RuntimeValueCodec`
  (#1128). They work with typed requests, `RuntimeBuilder.respond(to:)`, a typed
  `publish(_:)` and a typed `observe`, on both wire profiles. See
  [Typed contracts](docs/API.md#typed-contracts).
- Opt-in payloads above 2,048 bytes for host runtimes, up to 8 MiB, with
  `RuntimeHostedLimits(maximumPayloadBytes:)` (#1090). Give the transport the
  same limit: `MQTTBindingConfiguration(maximumPayloadBytes:base:)` (#1091), or
  `ZenohBindingConfiguration.maximumPayloadBytes` for experimental Zenoh
  (#1093). A custom transport states its limit in
  `AxolotyRuntimeTransport.maximumPayloadBytes`. All defaults stay at 2,048
  bytes. See [Hosted frame admission](docs/API.md#hosted-frame-admission).
- An explicit frame limit for the portable codec and processor (#1089). See
  [Configuring a portable frame bound](docs/API.md#configuring-a-portable-frame-bound).
- `StaticRuntime.receive(externalRoute:payload:nowMS:)` accepts external IO
  values, with an optional route classifier and route byte limit (#1104).
- Experimental: `StaticFramedRuntime` sets the frame size and the IO value size
  of a static runtime independently (#1094). Import it with
  `@_spi(AxolotyExperimental)`. It can change in any release.
- Experimental: `ZenohBinding.retentionSnapshot()` reports the received samples
  that the binding holds (#1093).
- `TestMQTTBroker.Configuration.deniedFilters` makes the test broker refuse chosen
  subscriptions.
- Common and hosted runtimes are tested side by side in one process, over MQTT
  and Zenoh (#1124). See
  [Namespace isolation](docs/API.md#namespace-isolation).

### Changed

- `AxolotyRuntime.start()` over MQTT fails when the broker refuses one of the
  runtime's own subscriptions. The error names the refused filter. Before, the
  runtime started and received nothing.
- `start()` fails when the connection is lost, or when more messages arrive than
  the ingress queue holds, before the runtime runs. A reconnect attempt fails in
  the same way and can be repeated. Before, the runtime could report `.running`
  without a connection or lose messages silently.
- `stop()` sends accepted messages before it closes the transport. This can take
  up to 5 seconds. A diagnostic reports messages that were not sent.
- A Complete or Return no longer closes its request, so later replies also
  arrive (#1098). Cancel the correlation after you choose a reply. When the
  request table is full, a new request first expires requests past their
  deadline and then frees the oldest answered Call or Update (#1180).
- An Update whose object type is not its core type's own uses two requests, as in
  CoatyJS. A handler can run twice for it (#1098).
- A runtime ignores its own Discover, Query, Update and Call events when the
  broker sends them back, so its own responders do not run for them (#1098).
- An Advertise or Update whose object type is not its core type's own needs two
  action slots. One-slot runtimes refuse it with `capacityExceeded`.
- A Query stays open when it receives a Complete, as in CoatyJS (#1101).
- Repeated Advertise events from a peer, and those of peers beyond the tracking
  capacity, reach `coaty/3` observers (#1096).
- IO endpoint Advertise and Deadvertise events use the runtime's identity as
  their source. The object ID in the payload identifies the endpoint. The MQTT
  last will names the identity and its endpoints, and `start()` fails if they do
  not fit in one message (#1103). See the
  [mixed-fleet guidance](docs/wire-compatibility.md#io-lifecycle-ownership-and-migration).
- IO values on profile routes reach only profile associations. External values
  must enter through the external API. An IO value that matches no local
  association is ignored, and associations between other participants no longer
  use local routing slots (#1104). See
  [IO routing](docs/wire-compatibility.md#io-association-scope-and-routing).
- Topics are checked against the CoatyJS grammar in both directions (#1102).
  Advertise, Update, Channel, Call and Associate topics need an event filter.
  Other events must not have one. A trailing separator is refused, and so is a
  name that contains `^` or `@` or starts with `:`. The runtime refuses
  `.associate(_:)`, which has no context name, and a raw `.call` without an
  operation.
- `MQTTBindingConfiguration.maximumProfileTopicBytes` defaults to 256 instead of
  512. It still accepts `1...65536`, but a value above 256, the limit of the
  protocol, is stored as 256 (#1109).
- The runtime can call a transport's `stop()` while `perform(_:)` or
  `deactivateProfileInterest(namespace:)` is still running. Closing the
  connection must end that call.
- The JSON reader needs a parser workspace of 32 bytes instead of 2,056.
- A handler reply that is empty, too large, malformed or refused raises one
  `handlerFailed` diagnostic.
- The MQTT `connectionTimeoutMS` setting also limits the TCP connect.
- A runtime with `AxolotyIoRouting` or `AxolotySensorThings` refuses to start on
  `axoloty/1`, which these modules do not support.
- The minimum versions are swift-nio 2.106.0 and swift-nio-ssl 2.37.2, the first
  releases that fix GHSA-f9ww-2gg7-g965, GHSA-jxv2-8c92-h44j and
  GHSA-xfxg-9975-pc2j. Any swift-syntax 604 release and any ErrorKit 1.x release
  from 1.2.1 can be used, so an application can choose a compatible version.
- Experimental: `ZenohFrameStorage` in `AxolotyZenohCore` is noncopyable (#1093).

### Removed

- The package no longer publishes the products
  `AxolotyTransportContractTestSupport` and `AxolotyProtocolTraceTestSupport`.
  They held test code for this repository. `AxolotyTestBroker` stays.

### Fixed

- Reading an `axoloty/1` number with a magnitude below 1.0, such as `0.5`, no
  longer stops the process. The problem affected half and single precision
  values in every earlier release.
- Object filters order every JSON number exactly. Zero sorted above a fraction
  smaller than `0.1`, so `value > 0` did not match `0.05`, and some numbers with
  an exponent of two or more digits were ordered wrongly. A peer could also stop
  a process that evaluates a numeric filter by sending an exponent longer than
  512 digits. The comparison now takes linear time.
- More object filter fixes: a path in array form can contain an empty property
  name, `between` and `notBetween` work on strings, and a `%` wildcard matches
  text that itself contains `%`. Equality has no length limit for strings. A
  value of another type matches neither `between` nor `notBetween`, because
  Axoloty does not convert types as CoatyJS does. When Axoloty cannot decide an
  operation because a value is too large, its negation does not match either.
- An external IO route that the transport refuses no longer counts as a lost
  connection. The session continues, and later publications still go out. The
  runtime ends the association, so the application sees the actor as not
  associated, and tries the route again when a peer repeats the Associate.
  `transportFailed` diagnostics report these failures, at most one every ten
  seconds.
- `MQTTBinding` and `ZenohBinding` accept an external IO route only if they can
  subscribe to it. An Associate with any other route creates no association. See the
  [route rules](docs/wire-compatibility.md#decision-axoloty-256-byte-topic-ceiling).
- A full outbound queue no longer drops incoming messages. A refused incoming
  message raises a `capacityExceeded` diagnostic.
- Messages that arrive while the runtime starts or reconnects are delivered once
  it runs.
- Withdrawals no longer overlap an advertisement that is still being sent.
- A recovery that arrives while a reconnect attempt fails starts a new attempt.
- An object type that is not its core type's own is advertised on the CoatyJS
  double-colon topic for every core type. One publication gives one local
  delivery (#1097).
- An incoming Deadvertise that names a local object no longer removes the local
  record or its IO associations (#1111).
- Withdrawals release IO associations in host and static runtimes, and a peer
  that leaves a shared external route no longer unsubscribes the local actor.
  Static runtimes use more memory for this (#1095). See the
  [measured sizes](docs/performance-budgets.md#static-association-release-storage).
- A correlation ID cannot be used again while the runtime still holds its
  record, and request timeouts must be in `1...Int32.max` milliseconds (#1101).
- A message whose topic belongs to the other wire profile is refused.
- JSON and CBOR both accept 32 nesting levels, counted from the root (#1106).
  JSON accepted 8 before.
- The `axoloty/1` reader compares map keys byte by byte, including backslashes,
  and the writer refuses tags that the profile does not allow. A map with many
  unsorted keys fails with `payloadExceedsLimit` after a fixed amount of work.
  Axoloty writes sorted maps.
- Raw IO values can start with a byte that looks like JSON (#1105).
- Static typed IO registration on `axoloty/1` fails with
  `unsupportedCapability` before it changes state (#1107).
- External IO routes above the topic limit, external IO values above the payload
  limit, and Associate routes that are too long are refused as
  `capacityExceeded` with a diagnostic. Some were reported as
  `malformedPayload`.
- `ObjectEditor` refuses string content that is not one complete JSON string,
  such as content with an unescaped quote, which could add fields. Edits find
  keys that the source writes with escapes, and the last edit of a new key wins.
- `BoundedDynamicObject` and `ObjectEnvelope` accept objects above 2,048 bytes
  when their declared capacity allows it.
- `AxolotyIoRouting` and `AxolotySensorThings` read payloads up to the runtime's
  limit, also when that limit is above 2,048 bytes.
- `AxolotyIoRouting` releases associations when a peer withdraws an endpoint,
  reports payloads that it cannot decode, and applies
  `IoRoutingLimits.maximumAssociations` to all value types together.
- `ExactProtocolRouteClassifier` classifies empty routes and routes above the
  topic limit as `unrelated` (#1109).
- `MQTTBinding` counts topics above 256 bytes in `oversizedSamples` (#1109).
- Experimental: a slow Zenoh connection no longer blocks other `ZenohBinding`
  values in the process.

## [1.2.0] - 2026-12-03

### Added

- The root SwiftPM package publishes the experimental `AxolotyZenoh` product
  under the opt-in `Zenoh` trait. See [ADR 0018](docs/adr/0018-opt-in-root-zenoh-product.md)
  and the [1.2.0 release notes](docs/releases/1.2.0.md) (#1122).

### Fixed

- The `axoloty/1` event decoders enforce documented field types and reject an
  Advertise with a missing or malformed object UUID before changing state (#1099).

- `WireReader.isValidJSONValue` no longer copies an unaligned input into a
  fixed 512-byte stack value. An unaligned value between 513 and 2,048 bytes
  could overwrite the stack in release builds. It now uses the reader's
  alignment and guard-byte handling for every input, with regression tests at
  600 bytes and at the 2,048-byte bound (#1088).

## [1.1.0] - 2026-11-27

Axoloty 1.1.0 is a minor release of the frozen Core products. It adds the
soft-state presence API and the optional `axoloty/1` lease fields. `coaty/3`
bytes and field presence are unchanged. See `docs/releases/1.1.0.md`.

### Added

- Host-runtime soft-state presence on `axoloty/1` for #1060.
  `RuntimePresenceConfiguration` leases the runtime identity and typed IO
  endpoints, and `AxolotyRuntime.advertise(objectID:object:leaseMS:)` leases an
  application object. One bounded timer refreshes retained envelopes with a
  per-object phase, and `presenceExpiries()` reports peer removals through a
  bounded additive stream. Each runtime instance carries its own owner epoch.
  `coaty/3` wire bytes are unchanged; presence stays off there and enabling it
  fails before the transport opens. Graceful stop now aborts a failing
  withdrawal sequence at the first transport error on every profile. See the
  amendment to ADR 0015.

## [1.0.1] - 2026-11-02

Axoloty 1.0.1 is a patch release. It changes no wire bytes and no public
declaration. See `docs/releases/1.0.1.md`.

### Fixed

- A runtime that connected after a peer advertised never learned the peer was
  gone, including from the broker last will, because `ProtocolProcessor`
  rejected an inbound Deadvertise unless its object table already held an
  entry. An inbound, well-formed Deadvertise is now delivered whether or not it
  matches, on both `coaty/3` and `axoloty/1`, as pinned CoatyJS 2.4.0 does
  (`src/com/deadvertise.ts`, `src/model/types.ts` at 4a77168). Well-formed means
  `objectIds` is an array of non-empty strings, so an empty array, an unknown
  identifier, and a string that is not a UUID are delivered. A missing field, a
  non-array, an empty string, and a non-string element are still rejected. A
  delivery creates nothing and removes only entries its own source owns. A
  repeated Deadvertise is delivered each time. A local Deadvertise stays strict:
  UUIDs only, naming at least one announced local object (#1067, #1068, #1071).

### Changed

- The live wire scripts under `Tests/Support/WireCompatibility` now fail on a
  nonzero container exit status. `podman wait` exits 0 whatever the status, so
  a failed Swift test could print `PASS`. This changes no shipped code
  (#1070, #1072, #1073).

## [1.0.0] - 2026-11-01

Axoloty 1.0.0 freezes the six Core products (`Axoloty`, `AxolotyWire`,
`AxolotyProtocol`, `AxolotyObjectModel`, `AxolotyStaticRuntime`, and
`AxolotyMQTT`) under the [versioning and deprecation
policy](docs/versioning.md). It adds no public API over 0.10.0. See
`docs/releases/1.0.0.md`.

### Added

- Behavioral proof of the CBOR-only portable Core consumer surface: Advertise,
  Discover, Resolve, Deadvertise, Channel, Update, and Complete round-trip
  through the static runtime and its owning action sink, with correlation
  checks. Predicates, filters, and the JSON-only object-model APIs
  (`ObjectEnvelope` decoding, `ObjectFieldDecoder`, `ObjectPredicate`,
  `CoatyFilterAdapter`) are absent at compile time, and the Core gate probes
  each absence. The hardware-free gate now also compiles the CBOR-only graph in
  Embedded Swift mode for the host and executes the full Core consumer
  fixture, and checks both artifacts for `_JSONCore` symbols. RISC-V execution
  is still not claimed (#1063, closes #1057).

### Changed

- In a build without `_JSONCore`, selecting the `coaty/3` JSON codec for
  decoding no longer traps. A JSON reader records
  `WireDecodeError(.invalidValue)` that its validation and the wire DTO
  decoders throw, `WireCodec.isValidBareValue(_:)` returns `false`, and
  JSON `ObjectEnvelope` decoding throws `ObjectError(.invalidEnvelope)`. A
  build with `_JSONCore` is unchanged, and no public declaration changes
  (#1063).
- The Zenoh binding does not count a sample whose `Encoding` label diverges
  from `application/cbor`. The documents previously said it did. No counter is
  added and behavior is unchanged (#1064, closes #1062).
- `ProtocolTraceRuntimeReplay.seedObject` uses the selected profile writer, so
  it is no longer JSON-only (#1063).
- `VERSION` is `1.0.0`. Support levels do not widen: Linux is validated, macOS
  is best effort, iOS is experimental and unvalidated, Zenoh and the
  ESP32-C6 `axoloty/1` CBOR path are experimental, and CoatyJS stays pinned at
  2.4.0.

### Security

- Updated `brace-expansion` in the CoatyJS reference agent lockfile. The
  package is used only by the wire-compatibility test harness and is not part
  of any shipped product (#1065).

### Documentation

- Device evidence trails the Core tag. `esp32c6-zenoh` and `esp32c6-mqtt` are
  certified in `phynics/axoloty-embedded` at `0.10.0-embedded.2` on Core
  v0.10.0. No device certificate names Core 1.0.0 yet; requalification on 1.0
  is tracked in
  [phynics/axoloty-embedded#73](https://github.com/phynics/axoloty-embedded/issues/73).
- `SECURITY.md` now states that security fixes follow the stable-major policy
  and that `0.x` releases receive none.

## [0.10.0] - 2026-10-29

Axoloty 0.10.0 adds the `axoloty/1` CBOR wire profile, makes it the only Zenoh
encoding, audits and freezes the candidate Core 1.0 surface, and moves the
runtime and debug products to `phynics/axoloty-debug`. See
`docs/releases/0.10.0.md`.

### Added

- The `axoloty/1` CBOR wire profile. `AxolotyWire` ships a bounded
  deterministic CBOR reader and writer, `axoloty/1` routes, and the
  format-neutral `WireCodec` facade that selects a profile at composition time
  ([ADR 0011](docs/adr/0011-codec-format-seam.md)). Every wire DTO decodes and
  encodes both profiles from one implementation, and no protocol rule branches
  on the active profile. `coaty/3` field presence and bytes are unchanged. See
  [docs/protocol/axoloty-1.md](docs/protocol/axoloty-1.md).
- A frozen `coaty/3` JSON and `axoloty/1` CBOR golden corpus that covers every
  event family and field-presence variant, with an independent `cbor-x` decode
  of every CBOR golden. Regenerate it only in a dedicated reviewed wire change.
- Owned raw and custom fields retain the exact bytes of the profile that
  produced them and are tagged with that profile. A cross-profile re-encode is
  rejected as `WireEncodeError.profileMismatch` instead of transcoded. See
  [docs/wire-value-mapping.md](docs/wire-value-mapping.md).
- The `axoloty/1`-only lexical kinds — floating point, byte strings, and
  semantic tags — are reachable from the `WireCodec` facade through
  `WireReader.readFloat(_:)`, `WireReader.readByteString(_:)`,
  `WireReader.readTag(_:)` and the matching `WireWriter` accessors.
  `IoValueWireData` consumes the readers through its real `payload` field, and
  `OwnedIoValueWireData(cborFloat:)`, `(cborByteString:)`, and
  `(cborTag:taggedItem:)` consume the standalone writers; see
  [docs/protocol/axoloty-1.md](docs/protocol/axoloty-1.md).
- The Zenoh binding carries only the `axoloty/1` CBOR profile. It subscribes to
  `axoloty/1/<namespace>/*/*`, labels every profile payload with the
  `application/cbor` Zenoh encoding, and admits every sample by its validated
  route: a non-CBOR label is reported once as an advisory diagnostic that never
  gates delivery
  ([ADR 0009](docs/adr/0009-zenoh-carries-only-axoloty-1.md)). MQTT keeps the
  sealed `coaty/3` JSON profile.
- A CBOR-only portable Core consumer path. `embedded consumer prepare
  --profile axoloty1CBOR` selects all five portable modules without
  `_JSONCore`. The RISC-V gate compiles and partially links that graph;
  it does not execute the Core fixture. `BoundedCBORObject` owns bounded CBOR
  object bytes and lends encoded field values through synchronous callbacks.
  JSON-only object APIs remain restricted, and full operation coverage is
  tracked in [#1057](https://github.com/phynics/axoloty/issues/1057). See
  [the consumer contract](docs/embedded-consumer-contract.md) (#1056).
- The `wire-cbor` tier replays the same canonical protocol traces through the
  host `coaty/3` JSON path and the static `axoloty/1` CBOR path, then compares
  normalized operations, state, and structured rejections. The host and static
  runtimes select a profile through `WireCodec` at composition time; no
  protocol rule branches on the active profile.
- Typed, owned runtime observations. `RuntimeDiagnostics` events gain a
  monotonic sequence, a runtime timestamp, and an optional typed observation
  for reconnects, admission and saturation, request outcomes, observable
  presence, transport failures, and supported capabilities. The stream keeps
  the oldest buffered values and counts every dropped offer in
  `diagnosticsDropped`, so sequence gaps expose loss. Observations carry no
  payload bytes (#1048).
- `make api-baseline` verifies the checked-in Core public-symbol baseline for
  the six frozen products against SwiftPM symbol graphs. The audit and
  baseline are in `docs/api/` (#1049).
- External-consumer evidence. The checkpoint validates a fresh consumer of the
  six Core products at an exact public revision and records provenance, and
  forwards the consumer revision through `make checkpoint` (#1050, #1053).
- Host Zenoh qualification evidence: native queue saturation, oversized-sample
  rejection, router-restart recovery without replaying a correlated request,
  and external consumption. The package stays experimental and separate from
  the six root products (#1045, #1051, #1055).

### Changed

- Reconnect replays only one-way publications. An accepted request whose send
  failed is dropped rather than replayed, because the reset pending-correlation
  ledger would make a late response ambiguous (#1047).
- The `AxolotyWire` reader builds its field index in place with compact
  storage, removing a copy per reader construction and bounding index writes
  by storage capacity (#1017, #1033).
- The canonical check runner schedules independent nodes concurrently within a
  CPU and memory budget. Only nodes marked parallel-safe overlap, and
  `AXOLOTY_CHECK_CONCURRENCY=1` forces serial execution. `make test-tier`
  accepts `NODE=<id>` to run one node (#1037).
- Zenoh admission is decided only by the validated route. The Zenoh
  `Encoding` label is advisory and reported once as a diagnostic.
- `make checkpoint` no longer requires evidence bundles for the `wire` and
  `zenoh-live` tiers, which nothing produced (#991). Both tiers are now
  non-required checkpoint inputs; the certificate records them as
  `covered-by-ci` with their CI workflow and, when `AXOLOTY_CI_RUN_URL_<GATE>`
  is set, the CI run link. A bundle that is supplied is still validated and
  still fails the gate when invalid.
- Zenoh carries only the `axoloty/1` CBOR profile, and MQTT keeps `coaty/3`
  JSON ([ADR 0009](docs/adr/0009-zenoh-carries-only-axoloty-1.md)). The
  experimental 0.9 Zenoh encoding does not interoperate with 1.0 Zenoh peers.
  See `docs/transports/zenoh.md`.
- Device performance budgets are per profile. The manifest records
  `esp32c6-mqtt` from production Embedded Swift measurements
  (`embedded-swift-smoke-v2`, 2026-10-10), retains the C surrogate from #302
  only as historical evidence, and marks `esp32c6-zenoh` `pending-baseline`
  until the CBOR decision (#977). The Phase 4 `min-heap-stack-headroom` gate
  is re-derived from the production `esp32c6-mqtt` heap and stack floors
  (#987). See [docs/performance-budgets.md](docs/performance-budgets.md).

### Removed

- `axoloty-inspect`, `axoloty-mcp`, `AxolotyInspectorCore`, `AxolotyInspectorRuntime`,
  `AxolotyMCP`, and the `serve mqtt|mcp|dev` command moved to
  [`phynics/axoloty-debug`](https://github.com/phynics/axoloty-debug). This
  repository's `Tools` package is a library-free harness and no longer
  publishes `AxolotyTooling` or `AxolotyVersion` as library products
  (#1020).

### Migration

- **Zenoh 0.9.x peers do not interoperate with 1.0 peers.** The 0.9 Zenoh
  encoding carried the `coaty/3` JSON routes; 1.0 Zenoh carries only the
  `axoloty/1` CBOR profile
  ([ADR 0009](docs/adr/0009-zenoh-carries-only-axoloty-1.md)). MQTT is
  unchanged and keeps the sealed `coaty/3` JSON profile. See
  [docs/protocol/axoloty-1.md](docs/protocol/axoloty-1.md).

### Documentation

- The support matrix lists the `AxolotyZenohCore` Embedded-Swift compile gate
  as an experimental Zenoh row, and the README links the Zenoh encoding
  decision (ADR 0009) instead of only the earlier ADR 0008 note.

### Fixed

- The module policy rejects a portable target that imports a host target
  without a `portableInterface` declaration. `AxolotyZenohCore` keeps its
  adapter/portable classification because its only C dependency,
  `CAxolotyZenoh`, declares its public ABI portable while its implementation
  stays host. The process-global session registry therefore cannot leak into
  the portable classification (#1002).

## [0.9.0] - 2026-10-08

Axoloty 0.9.0 requires Swift 6.4, completes the embedded firmware split, and
adds an experimental Zenoh transport. See `docs/releases/0.9.0.md`.

### Added

- An experimental Zenoh transport. The separate `Packages/AxolotyZenoh`
  package provides `AxolotyZenoh`, a host `AxolotyRuntimeTransport` over the
  pinned `zenoh-c` 1.10.0 archive, and `AxolotyZenohCore`, an Embedded-Swift
  core over an Axoloty-owned C façade. Coaty routes become Zenoh key
  expressions unchanged. The binding opens client sessions to `zenohd`,
  publishes resolved routes, polls bounded receive queues (four frames per
  subscription, 256-byte keys, 2,048-byte payloads, at most six exact
  external routes), and recovers from router loss with a one-second
  debounce. `RuntimeDiagnostics` gains transport-neutral session, frame,
  drop, and reconnect counters that MQTT also reports. The `zenoh-offline`
  and `zenoh-live` tiers cover it in CI. The package is consumed from a
  checkout (path dependency, ADR 0007), and its wire encoding may move to the
  `axoloty/1` CBOR profile (ADR 0008). See `docs/transports/zenoh.md`.
- The embedded consumer contract reports the Zenoh core artifacts, so
  firmware can compile `AxolotyZenohCore` and the C façade header from a
  locked Core checkout.
- The host Zenoh binding supports peer mode. `ZenohBindingMode.peer` opens a
  routerless session, `multicastScoutingEnabled` controls peer discovery, and
  peer mode does not report router loss as a transport failure. The opt-in
  `zenoh-live` tier also runs a routerless peer scenario.
- The `zenoh-offline` and `zenoh-live` host tiers run natively on macOS arm64
  through `swift run --package-path Tools axoloty-tool test-tier`. Provisioning
  pins and checksum-verifies the `aarch64-apple-darwin` 1.10.0 archives,
  relocates the Darwin `libzenohc.dylib` install name, and passes an explicit
  runtime search path to `swift test`. `zenoh-core-embedded` stays Linux-only.
- Test failures show bounded hex/text mirrors for `ByteSlice` and `TopicView`.
  `make test-one` accepts `REPEAT` and `REPEAT_UNTIL` to reproduce intermittent
  failures with Swift Testing 6.4.
- The development and CI toolchain now uses Swift 6.4. All current package
  manifests require Swift tools version 6.4, and canonical Linux builds use the
  Swift Build default. CI caches Swift Build intermediates without final
  products.
- `ByteSlice.ownedBytes()` copies a borrowed slice into an owned `[UInt8]`,
  the copy the borrowed-value lifetime rules require before a suspension
  point. It replaces four private copies across `AxolotyWire`,
  `AxolotyProtocol`, and `AxolotySensorThings`.

### Changed

- The Swift progress parser recognizes Swift Build's whitespace-padded
  step counters. Optional existential types use the Swift 6.4 `any X?` syntax.
- SwiftSyntax is pinned to 604.0.0 to match the Swift 6.4 toolchain and report
  macro-test failures through Swift Testing.

- Ordinary verification no longer builds every public product in debug and
  release. The release checkpoint still does.
- `AxolotyZenohCore` is classified as a portable adapter in the module policy.

### Removed

- The `axoloty-tool measure timing`, `test offline`, and `test integration`
  commands. `measure timing` was an unused one-off build measurement, `test
  offline` duplicated `check`, and `test integration` only reported a retired
  tier. They now parse as unsupported.
- Thirteen canonical test nodes that no longer guarded anything: checks of
  deleted files and retired 0.6-era symbols, a duplicate node, and their shell
  self-tests. The module policy enforces the import boundaries they covered.

### Fixed

- Runtime, MCP HTTP, and inspector shutdown run their asynchronous cleanup
  under a task cancellation shield, so a cancelled caller still deadvertises,
  unsubscribes, and closes its transport. `AxolotyRuntime.run()` uses an
  asynchronous `defer` to guarantee that shutdown on every exit.
- The root package and the MCP app build and launch on macOS 26 again. Swift
  6.4 strong-links the cancellation-shield runtime entry points even behind
  `#available`, so Darwin builds run runtime and MCP HTTP shutdown in an
  awaited task that does not inherit the caller's cancellation. Linux keeps
  the shield.
- The lifecycle matrix's monotonic millisecond clock no longer clamps
  after 24 days of host uptime. The old `awk` format stopped deadlines from
  advancing on long-running hosts.
- `AxolotyInspectorSession` no longer traps on the first Advertise,
  Deadvertise, or Resolve it receives. Its private source-ID formatter indexed
  past the end of its hex array; the session now uses
  `CoatyRoute.uuidString`, the same formatter as the runtime.
- SensorThings saturation tests assert the bounded-capacity diagnostic without
  requiring an unrelated runtime lifecycle transition.
- The tooling signal-multiplexer test suite runs serially because the test
  changes process-wide `SIGINT` and `SIGTERM` dispositions.

## [0.8.2] - 2026-09-18

Axoloty 0.8.2 fixes embedded consumer preparation from a working directory
under `/tmp` on macOS. There is no public API change. It is the revision
`phynics/axoloty-embedded` locks against.

### Fixed

- Artifact paths are normalized lexically instead of being resolved against
  the filesystem. Foundation rewrites an existing `/private/tmp` path to
  `/tmp`, which is a symbolic link, so deriving the artifact root from the
  working directory introduced a symbolic link the caller never named and
  root validation refused to run any command. `getcwd` had already returned
  the real path. The same rewrite made containment inconsistent, because it
  applies to a path that exists but not to one that does not, so a
  not-yet-created child appeared to escape its own root. A root that
  genuinely is a symbolic link is still rejected (#885).
- `axoloty-tool embedded consumer prepare` reports the underlying error when
  git cannot start, instead of reporting that `AXOLOTY_SOURCE_DIR` is not the
  canonical checkout root. The old message blamed the selected checkout for
  an environment failure.

## [0.8.1] - 2026-09-18

Axoloty 0.8.1 makes macOS a working host for embedded consumer preparation.
There is no public API change. It is the revision `phynics/axoloty-embedded`
locks against.

### Fixed

- The five standalone portable packages declare the same `.macOS("26.0")` /
  `.iOS("26.0")` floor as the root package. They declared no platforms, so
  SwiftPM defaulted them to macOS 12 while their sources use `InlineArray`,
  which needs the 26.0 SDKs. Building any of them natively on an Apple host
  failed, and so did `axoloty-tool embedded consumer prepare`, because it
  builds the standalone `AxolotyStaticRuntime` package. Linux and Embedded
  Swift targets resolve no Apple platform version and are unaffected.
- Consumer preparation accepts either macro executable spelling. SwiftPM's
  native build system emits `AxolotyStaticRuntimeMacrosImplementation-tool`,
  the name the contract declares, while Swift Build, the default on an Apple
  host from Swift 6.4, emits the bare target name. Preparation previously
  failed on macOS with a misleading scratch-containment error. The contract
  document is unchanged and the report still carries the resolved absolute
  path.

### Removed

- `Packages/AxolotyWire/Package.resolved`, committed by accident in #880. It
  pinned swift-nio 2.103.0 and swift-system 1.8.1 where every other
  standalone portable package pins 2.101.3 and 1.7.5.

### Documentation

- `docs/embedded-consumer-contract.md` records the supported preparation
  hosts: Linux in the pinned container is the reference host and the one
  required CI uses, and macOS is supported for local firmware development.
  A macOS host still cannot run the firmware build, which needs ESP-IDF.

## [0.8.0] - 2026-09-17

Axoloty 0.8.0 is a source-breaking release. It is the exact Core revision that
the embedded firmware split (epic #845) locks against. It is still pre-1.0 and
its public API may change.

### Added

- A versioned embedded consumer contract,
  `docs/embedded-consumer-contract.json`, naming the five portable packages
  (`AxolotyWire`, `AxolotyObjectModel`, `AxolotyProtocol`,
  `AxolotyCoatyModels`, `AxolotyStaticRuntime`), their required Swift 6,
  Embedded, and Lifetimes flags, the `StaticIoActor` macro plugin inputs, and
  the pinned `swift-json` identity. `axoloty-tool repository validate
  --embedded-consumer-contract` checks it against the package manifests and
  locks, and `axoloty-tool embedded consumer prepare` prepares a consumer in
  caller-owned scratch space.
- `AXOLOTY_SOURCE_DIR` as the single explicit override that selects the Core
  checkout for firmware builds. Build diagnostics report the selected commit
  and whether that checkout is dirty.
- A required, firmware-independent CI gate
  (`make check-embedded-core-consumer`) that compiles the portable packages for
  riscv32 Embedded Swift, expands the production `StaticIoActor` macro,
  compiles an external consumer fixture, and partially links the result.
- `RuntimeTransportFailure`, the owned `Sendable` value a transport passes to
  the runtime failure callback.
- `RuntimeTransportLastWill` and
  `MQTTBinding.start(receive:lastWill:)`. The host runtime installs its
  identity deadvertisement as a non-retained QoS 0 MQTT last will and reuses
  it on reconnect.
- Optional `maximumObjects` and `maximumPendingCorrelations` limits on
  `StaticRuntimeDefinition`, forwarded to the protocol processor.
- A `ci`-tier gate (`g6-unused-product-deps`) that fails when a target
  declares a SwiftPM product dependency no source in it imports. It caught
  a real instance on introduction: `AxolotyTests` declared `IkigaJSON`
  (from `swift-json`) without importing it, now removed.
- A manifest-driven quarantine ledger for known-flaky Swift Testing names.
  `Tests/Support/test-tiers.json` declares owned, expiring, evidenced
  quarantine entries (matching the existing `flakePolicy` contract); a node
  whose only failures match an unexpired entry is reported passed, with its
  real exit code, output, and failed-test list preserved verbatim in the
  artifact. The five known host-flaky families
  (`commandRunner*`/`projectCommand*`/`mqttService*`/`devService*`/
  `mcpService*`) are registered to `phynics` with a 2026-10-18 deadline.

### Changed

- **Breaking:** `AxolotyRuntimeTransport.setFailureHandler(_:)` takes a
  `(RuntimeTransportFailure) -> Void` handler instead of `(Error) -> Void`.
  Custom transports must update the signature and wrap foreign errors before
  invoking it. A transport that keeps the 0.7 signature still compiles but
  never receives the handler.
- **Breaking:** `StaticRuntimeDefinition.init` and `StaticRuntime.init`
  throw `ProtocolCapacityError` for an invalid payload, object, or
  correlation capacity instead of trapping.
- A failed static-runtime action batch rolls back its sink slots and byte
  arenas, so a rejected operation leaves no partial state.
- `AxolotyRuntime.state()` reports a normally closed runtime as `.stopped`;
  `.failed` is reserved for actual failures.
- `AxolotyRuntime.run()` wakes from an executor-owned termination signal on
  stop, close, or failure instead of polling every 25 ms, and handles
  cancellation during startup and graceful shutdown.
- MQTT profile subscription install and removal failures map to
  `AxolotyError.network` and clear the failed subscription state.
- Embedded entry points no longer discover Core through parent directories or
  a root `.build` path. Firmware-mediated build, link, and evidence nodes are
  no longer required CI nodes; explicit release commands still run them.

### Removed

- **Breaking:** `WireBufferConfig.maxSubscribers`,
  `WireBufferConfig.maxFamilyEntries`, and
  `WireBufferConfig.maxFamilySubscribers`. Nothing enforced them; protocol
  capacities are owned by `AxolotyProtocol`.
- `AxolotyTests`'s unused `IkigaJSON` product dependency.

### Fixed

- `Examples/Package.swift` resolves the root package by an explicit name, so
  it builds from a checkout whose directory is not named `workspace`.

## [0.7.0] - 2026-09-06

Axoloty 0.7.0 is a source-breaking architecture-stabilization release. It is
still pre-1.0 and its public API may change.

### Added

- Thing-driven SensorThings observation backed by a bounded registry that
  performs exact Thing discovery and a parent-filtered Sensor query, and
  returns catalogue-change and relationship-checked observation streams.
- `RuntimeEventContext.channelIdentifier`, the copied semantic Channel
  identifier for Channel events.
- Attested test categories: a category declares whether it is executed or
  proved from recorded evidence, so the release checkpoint no longer tries to
  run nodes that need a context it cannot provide.
- Stage-aware compiler output for `axoloty-tool`: build and test commands
  render live per-file compile progress and structured diagnostics instead of
  raw, unbuffered SwiftPM/Swift Testing output.

### Changed

- **Breaking:** `RuntimeBuilder` owns a finite transactional registration
  draft and `RuntimeDefinition` is the immutable value produced by
  `finish()`. Runtime and SensorThings registration failures are atomic.
- **Breaking:** the runtime component SPI is renamed to a module SPI, and
  first-party modules register under stable internal keys.
- Typed IO state is concentrated behind the executor that owns it.
- The canonical test taxonomy is four categories (`ci`, `wire`, `embedded`,
  `release`) rather than eleven tiers and nine named plans.
- `Tests/Support`, `Tools/AxolotyTooling`, and the host runtime sources are
  grouped into purpose directories. Module names are unchanged.
- `AxolotyVersion.current` resolves the checkout version by searching upward
  from its own source file instead of expanding `#filePath` at the call site
  and assuming a fixed directory depth.
- **Breaking:** MQTT is an adapter product, `AxolotyMQTT`, rather than part of
  the runtime. Applications that construct a transport add the product and
  import it; the `Axoloty` target links no MQTT or SwiftNIO code.
- **Breaking:** the transport port carries a finished route and payload.
  `RuntimeTransportEffect.publish` takes `RuntimeOutboundMessage`, and
  `perform` no longer takes a namespace.
- **Breaking:** `ExternalIoRoute` replaces `MQTTExternalIoRoute`, and
  `RuntimeInboundFrame.profile` takes `route:` rather than `topic:`.
- **Breaking:** first-party runtime module registration is `package`-scoped
  rather than public behind `@_spi(AxolotyRuntimeAdapter)`.
- **Breaking:** SensorThings schemas moved to the portable
  `AxolotySensorThingsModel` product.
- **Breaking:** the root package declares no executable products. The
  orchestration harness is the `Tools` package and the developer applications
  are the `Apps` package.
- `docs/module-policy.yml` declares every target's role, platform class, and
  permitted imports, enforced by `axoloty-tool repository validate`.

### Removed

- **Breaking:** `SealedRuntimeDefinition`, `RuntimeDefinition.Builder`,
  `RuntimeDefinition.seal()`, and the mutable registration methods on
  `RuntimeDefinition`.
- **Breaking:** `SensorThingsSourceConfiguration`,
  `SensorThingsObserverConfiguration`, and their free-function registration
  entry points, without aliases.
- The `checkpoint-benchmark-size`/`support-benchmark-size` test-tier nodes,
  the `make benchmark-size` target, and the committed
  `Benchmarks/Baselines/size-baseline.json` it compared against. The
  baseline recorded exact binary sizes for the release consumers and had
  to be manually refreshed after nearly every change that touched the
  runtime, which made it a persistent source of stale-gate failures
  rather than a useful regression signal.

### Validation boundary

Static gates, harness self-tests, and the repository authority pass on the
release tree, and the `ci` and `wire` categories run in CI. The `embedded`
category and `make checkpoint` require a Linux host with an attached
ESP32-C6 and are recorded separately.

## [0.6.2] - 2026-08-28

Axoloty 0.6.2 is a wire-topic capacity hotfix for application routes that
contain several UUIDs.

### Changed

- Raise the host and Embedded Swift MQTT topic ceiling from 128 bytes to 256
  bytes. Topics of 257 bytes remain a structured boundary failure.
- Allow runtime namespaces of up to 64 UTF-8 bytes. The largest generated
  filtered Coaty Core 3 topic occupies 243 bytes.
- Store retained static-runtime routes in one deduplicating 2 KiB arena rather
  than reserving one maximum-size route for every action slot.
- Keep the 2,048-byte payload ceiling introduced in 0.6.1 and document both
  finite wire limits as intentional Axoloty constraints.

### Validation boundary

The ordinary verification suite and focused 256/257-byte topic tests pass.
Live external-IO flows pass in both Axoloty-to-CoatyJS and CoatyJS-to-Axoloty
directions. A production Embedded Swift run on ESP32-C6 passed all 315 records,
including the 256/257-byte topic and 2,048/2,049-byte payload boundaries.

## [0.6.1] - 2026-08-28

Axoloty 0.6.1 is a wire-capacity hotfix for larger application objects.

### Changed

- Raise the Axoloty wire payload ceiling from 512 bytes to 2,048 bytes on the
  host and Embedded Swift profiles.
- Store retained static-runtime action payloads in one bounded arena instead
  of duplicating a 2 KiB buffer in every action slot.
- Record the 2 KiB ceiling as an intentional divergence from Coaty, which does
  not define the same payload limit.

### Validation boundary

The ordinary verification suite and focused boundary tests pass. A production
Embedded Swift run on ESP32-C6 passed all 314 records with zero hot-path
allocations. The run accepted a 2,048-byte payload and rejected a 2,049-byte
payload.

## [0.6.0] - 2026-08-28

Axoloty 0.6.0 is a source-breaking architecture-alignment release. It is
still pre-1.0 and its public API may change.

### Added

- A shared `AxolotyWire` and `AxolotyProtocol` critical path for host and
  Embedded Swift profiles, with bounded state and structured saturation.
- The `AxolotyRuntime` lifecycle and static runtime integration used by the
  release checkpoint.
- Typed IO routing and optional `AxolotyIoRouting`, `AxolotySensorThings`, and
  Coaty model products.
- Exact-commit release evidence tooling, live CoatyJS capture validation, and
  production ESP32-C6 smoke validation.

### Changed

- **Breaking:** the 0.6 runtime and package boundaries replace the inherited
  controller-oriented architecture. See the migration documentation and
  `ARCHITECTURE.md` for the supported transition.
- Public package examples now build from checked-in source targets.
- Host and embedded verification use deterministic, bounded release records.

### Validation boundary

The release candidate was validated locally with the canonical ordinary
checks, live CoatyJS 2.4.0 interoperability, and two independent production
Embedded Swift ESP32-C6 runs. The raw run artifacts are retained with the
release worktree; CI and external provenance remain separate evidence paths.

## [0.5.1] - 2026-08-16

Axoloty 0.5.1 is a patch release.

### Fixed

- Fix a Darwin-only compile error in the Bonjour broker resolver: the warning
  callback passed a `String` where swift-log's `Logger.Message` requires a
  string literal, so the file failed to compile on native macOS builds (the
  Linux CI container never compiles the `#if canImport(Darwin)` path). The
  dynamic warning text now travels in `metadata` with a stable literal message.

## [0.5.0] - 2026-08-15

Axoloty 0.5.0 is a development checkpoint and is not API-stable.

### Added

- CI enforces live wire compatibility for protocol-affecting changes: the
  `Live CoatyJS compatibility gate` required check now runs the containerized
  CoatyJS capture and its verifier whenever a change set touches protocol-
  affecting paths, and uploads the capture and verifier evidence. Unrelated
  changes stay on the fast path, and an explicit reviewed exemption
  (`live-wire-exemption` label with a recorded rationale/expiry reference)
  waives only the capture.
- Bounded MQTT ingress delivery queue: inbound message delivery sheds
  newest excess jobs once the queue fills, reports overload through
  rate-limited logging, and preserves arrival order of retained messages.

### Fixed

- Return a structured ``AxolotyError`` instead of terminating the process
  when mDNS/Bonjour broker discovery is requested on a platform without a
  ``ServiceDiscovery`` implementation (e.g. Linux). The error now propagates
  from client/manager/container construction instead of crashing via
  `try!`.
- Release SensorThings responder tasks after the final sensor unregister:
  removing the last registration now cancels and releases the shared
  Discover/Query responder tasks, so a drained `SensorSourceController` no
  longer stays retained (and its stream subscriptions stay live) for the rest
  of the controller lifetime.
- Allow MQTT restart after stopping during connection setup: stopping while a
  connect attempt is unresolved now fully retires the attempt — a late
  completion cannot transition the stopped client online, its socket is
  closed, and a later `start()` connects normally instead of being blocked.
- Synchronized public lifecycle documentation with the executable API
  signatures: separated synchronous start
  (`Container.resolve`, `CommunicationManager.start()`) from asynchronous
  readiness waiting (`Container.startAndWaitUntilReady()`), and removed the
  obsolete `observeAdvertiseStream(for:)` argument label in favor of
  `withObjectType:` / `withCoreType:`.
- Made best-effort publication failures diagnosable (#456): object
  advertisement, IO-context publication/update, IO-node advertisement, and
  IO-value publication that previously swallowed failures via `try?` now log
  a structured ``AxolotyError`` chain instead of silently discarding the
  operation, so loss is observable and root-causable.
- Route externally received IO values to the actors associated on their
  source route (#473): ``IoActorController/observeIoValue(actor:)`` now
  delivers values through the active association registry instead of returning
  the global IO value stream, so each actor receives only the values for
  sources it is associated with, covering association, disassociation, and
  restart behavior.
- Validate public wire and routing bounds without trapping (#492):
  ``StaticDispatchTable``, ``StaticFamilyTable``, ``EmbeddedMessageRouter``,
  and ``StaticIoEndpoints`` now throw a structured ``WireCapacityError``
  when a caller-controlled capacity, count, or handler count is negative,
  exceeds its configured maximum, or is mismatched, instead of falling into
  an unchecked `precondition` trap or unsafe fixed-size state. ``WireWriter``
  overflow checks now reject a negative requested advance instead of
  trapping, and ``TopicView``/``ByteSlice`` construction clamps negative
  lengths to zero so parsing cannot iterate a negative range.

### Performance

- Aligned the documented wire allocation contract with the implementation
  (issue #490): the borrowed decode + static-route steady state performs zero
  per-message heap allocation. Clarified that the resolve/decode reader uses a
  fixed-size inline workspace and that static dispatch/family tables allocate
  only their fixed capacity at construction. Added a repeatable host
  allocation-regression gate (`make benchmark-wire-allocation`) that profiles
  a warmed decode + `EmbeddedMessageRouter` dispatch pass under `heaptrack`
  and asserts the total allocation count does not grow with iteration count.

## [0.4.0] - 2026-08-14

Axoloty 0.4.0 is a development checkpoint and is not API-stable.

### Added

- Public Discover responder registration, decoded Coaty object access, join
  condition state, and configurable association update rates.
- A canonical typed test driver with bounded process ownership and shared,
  process-aware device leases.
- Stable embedded runtime identities and stage-rich evidence schema v2.

### Changed

- **Breaking:** Owned `AxolotyWire` raw-JSON initializers and
  `BorrowedWireEvent.owned()` now throw `WireDecodeError` after validating JSON
  syntax and the required wire shape. Add `try` and handle malformed input.
- Inspector `json` output now emits one complete JSON array; `ndjson` remains
  the streaming one-record-per-line format. Resolve discovery now preserves
  related objects, and private payloads require both `--full` and
  `--include-private-data`.
- Build and test compilation now treats Swift warnings as errors.

### Fixed

- Hardened malformed wire, model-filter, IoState, SensorThings, and
  distribution-boundary handling.
- Corrected MQTT QoS, subscription reset, Bonjour retry, Call correlation,
  runtime state-stream, and publication-completion behavior.
- Stabilized embedded linking, callback synchronization, test process
  isolation, development-image reuse, and warning-free firmware/test builds.
- Distinguished MCP stream exhaustion from deadline timeout and bounded MCP
  HTTP request bodies.

## [0.3.0] - 2026-08-04

### Added

- Generic unary Call/Return client APIs and generic Call handler registration.
- Static bounded embedded IoSource and IoActor endpoint support.

### Changed

- Host communication traffic uses `AxolotyWire`.
- **Breaking:** Renamed the public Coaty task model from `Task` to `CoatyTask`
  to avoid conflict with Swift Concurrency's `Task`. The wire-level core and
  object type names remain unchanged.

### Fixed

- MCP HTTP shutdown lifecycle cleanup.

## [0.2.0] - 2026-07-31

Development checkpoint establishing the Swift 6 host safety boundary, the
Foundation-free `AxolotyWire` package boundary, ESP32-C6 Embedded Swift
Advertise/Deadvertise and Discover/Resolve support, typed repository tooling,
and reproducible compatibility and resource evidence.

## [0.1.0] - 2026-07-13

Initial Axoloty prerelease as an independently maintained, modernized fork of
CoatySwift.

[Unreleased]: https://github.com/phynics/axoloty/compare/v1.11.1...HEAD
[1.11.1]: https://github.com/phynics/axoloty/compare/v1.11.0...v1.11.1
[1.11.0]: https://github.com/phynics/axoloty/compare/v1.10.0...v1.11.0
[1.10.0]: https://github.com/phynics/axoloty/compare/v1.9.0...v1.10.0
[1.9.0]: https://github.com/phynics/axoloty/compare/v1.8.0...v1.9.0
[1.8.0]: https://github.com/phynics/axoloty/compare/v1.7.0...v1.8.0
[1.7.0]: https://github.com/phynics/axoloty/compare/v1.6.1...v1.7.0
[1.6.1]: https://github.com/phynics/axoloty/compare/v1.6.0...v1.6.1
[1.6.0]: https://github.com/phynics/axoloty/compare/v1.5.0...v1.6.0
[1.5.0]: https://github.com/phynics/axoloty/compare/v1.4.0...v1.5.0
[1.4.0]: https://github.com/phynics/axoloty/compare/v1.3.0...v1.4.0
[1.3.0]: https://github.com/phynics/axoloty/compare/v1.2.0...v1.3.0
[1.2.0]: https://github.com/phynics/axoloty/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/phynics/axoloty/compare/v1.0.1...v1.1.0
[1.0.1]: https://github.com/phynics/axoloty/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/phynics/axoloty/compare/v0.10.0...v1.0.0
[0.10.0]: https://github.com/phynics/axoloty/compare/v0.9.0...v0.10.0
[0.9.0]: https://github.com/phynics/axoloty/compare/v0.8.2...v0.9.0
[0.8.2]: https://github.com/phynics/axoloty/compare/v0.8.1...v0.8.2
[0.8.1]: https://github.com/phynics/axoloty/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/phynics/axoloty/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/phynics/axoloty/compare/v0.6.2...v0.7.0
[0.6.2]: https://github.com/phynics/axoloty/compare/v0.6.1...v0.6.2
[0.6.1]: https://github.com/phynics/axoloty/compare/v0.6.0...v0.6.1
[0.6.0]: https://github.com/phynics/axoloty/compare/v0.5.1...v0.6.0
[0.5.1]: https://github.com/phynics/axoloty/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/phynics/axoloty/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/phynics/axoloty/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/phynics/axoloty/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/phynics/axoloty/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/phynics/axoloty/releases/tag/v0.1.0
