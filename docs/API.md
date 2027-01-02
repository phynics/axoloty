# Axoloty API

This document describes the current host and portable APIs. The exact public
declarations of the frozen Core products are recorded in the generated
[symbol baseline](./api/core-1.0-public-symbols.json). `VERSION` remains the
release authority. The current released API is Axoloty 1.11.1.

## Core 1.0 surface

The stability contract covers `Axoloty`, `AxolotyWire`, `AxolotyProtocol`,
`AxolotyObjectModel`, `AxolotyStaticRuntime`, and `AxolotyMQTT`. The inventory
lists each reachable public declaration and classifies every included
declaration as intentional stable API. Implementation-only Swift SPI imports
are not part of the normal-import baseline. Visibility reductions and obsolete
pre-1.0 declarations are recorded in the
[pre-1.0 migration note](./migration/pre-1.0-to-1.0.md).

## Package boundaries

| Package | Responsibility |
|---|---|
| `AxolotyWire` | Foundation-free topics, codecs, envelopes, validation, and borrowed/owned wire values. |
| `AxolotyObjectModel` | Bounded object envelopes, dynamic objects, predicates, and sealed schema registries. |
| `AxolotyProtocol` | The shared fixed-inline processor, correlations, association state, route classification, and normalized actions. |
| `Axoloty` | The host lifecycle, bounded ingress, scheduling, and handler supervision. |
| `AxolotyMQTT` | The host MQTT transport binding used to connect `AxolotyRuntime` to a broker. |
| `AxolotyStaticRuntime` | Synchronous fixed-storage composition for Embedded Swift. |
| `AxolotyIoRouting` | Optional typed routing between runtime events and fixed IO endpoints. |
| `AxolotySensorThingsModel` | Portable bounded SensorThings schemas and JSON codecs. |
| `AxolotySensorThings` | Optional bounded SensorThings source and observation workflows built on the model package. |
| `AxolotyCoatyModels` | Portable bounded schemas for the first-party Coaty object types. |
| `AxolotyZenoh` | Experimental host Zenoh binding for `axoloty/1`, behind the `Zenoh` package trait. |
| `AxolotyTestBroker` | An in-process MQTT broker for [tests](#test-an-application). |

Every host and static protocol transition enters `AxolotyProtocol`. The host
runtime owns transport and concurrency policy; the static runtime holds fixed
inline storage and receives time and transport events from the caller.

## Host runtime

Configure a runtime with ``RuntimeBuilder`` before starting it, then finish the definition:

```swift
let identity = try RuntimeIdentity(id: agentID, name: "inspector")
var builder = try RuntimeBuilder(
    sourceID: agentID,
    namespace: "building-a",
    identity: identity,
    capacities: try RuntimeCapacities()
)
let resolves = try builder.events(
    matching: .family(.resolve),
    buffering: .dropOldest(capacity: 64)
)
let definition = try builder.finish()
let runtime = AxolotyRuntime(
    definition: definition,
    transport: try MQTTBinding(configuration: configuration)
)
try await runtime.start()
```

`RuntimeBuilder` is mutable only during configuration. `RuntimeDefinition`
contains the bounded identity, capacities, event registrations, and responder
registrations used by one `AxolotyRuntime` instance. A runtime is single-use:
`start()` transitions it to `.running`, `stop()` sends the messages it already
accepted, closes the transport and leaves the runtime `.stopped`. A new instance
is required after shutdown. If a send, a withdrawal or an unsubscribe holds up
the shutdown for 5 seconds, `stop()` closes the transport without finishing
them. Over MQTT, the close can take up to 1 more second. If you call `stop()` while the runtime is reconnecting, the messages that
wait for the reconnect are not sent. In both cases a `transportFailed`
diagnostic reports how many accepted messages were not sent. `stop()` still
waits for application handlers and modules that ignore cancellation.

Over MQTT, `start()` also throws when the broker refuses one of the runtime's
own profile subscriptions, for example because of an access rule. The error
names the refused topic filter. A client that only publishes needs permission
to subscribe to `coaty/3/<namespace>/+/+` and `coaty/3/<namespace>/+/+/+`.

`state()` reports the public lifecycle states `initialized`, `starting`,
`running`, `reconnecting`, `stopping`, `stopped`, `failed`, and `closed`.
`states()` returns the present state and then each change as a stream. A slow
reader gets only the newest state. The stream ends after the first `stopped`,
`failed` or `closed`. `lifecycleState()` is deprecated since 1.11.0: it reports
a runtime that was never started as `stopped`. `run()` owns the normal long-lived lifecycle; `start()` and
`stop()` are useful for callers that own their surrounding task, and `close()`
permanently closes the instance and finishes its streams.

### Joining MQTT and Zenoh in one process

Build two `AxolotyRuntime` instances with the same `RuntimeIdentity`. Give
each its own builder and binding. Use `MQTTBinding` for `coaty/3` JSON and
the experimental [`ZenohBinding`](transports/zenoh.md) for `axoloty/1` CBOR.
Register handlers and publish objects separately on each runtime.

Axoloty forwards nothing between the networks, even when the namespace,
operation names and Channel identifiers match. Each runtime owns its requests,
peer records and subscriptions. Reconnecting or stopping one leaves the other
running. If the application combines observations, keep track of which
runtime delivered each one. A departure on one network says nothing about
the other.

In a [Linux loopback trial](https://github.com/phynics/axoloty/issues/1374#issuecomment-8216789859)
with Mosquitto 2.0.11 and zenohd 1.10.2, each peer saw only its own sensor.
Zenoh continued to deliver while the MQTT broker was down, after MQTT
reconnected and after both MQTT runtimes closed.

### Reconnecting

When a running runtime loses its connection, it goes to `.reconnecting`. It
queues up to `capacities.dispatch` one-way publications. It checks and sends
them after the reconnect. If it then refuses one, for example a duplicate
Advertise, only a diagnostic says so. Open requests end and are never sent
again. Values that you publish through [typed IO](#typed-io-endpoints) are not
queued.

Over MQTT the runtime pings the broker every 25 seconds. If the broker does not
answer within `operationTimeoutMS` of `MQTTBindingConfiguration`, the runtime
treats the connection as lost. It thus also notices a broker that vanished
without closing the connection. Use a larger timeout for large payloads on a
slow link, because a ping and its answer can wait behind them.

If the lost connection is still open after a further `operationTimeoutMS`, the
runtime closes it, so a broker that does not read cannot hold up a reconnect.
The message that was being sent fails. The runtime sends a one-way message again
after the reconnect, from its first byte. Each message must therefore fit
through the link in about 25 seconds plus two times `operationTimeoutMS`. With
the default of 10 seconds, a message of 8 MiB needs about 1.5 Mbit/s.

#### Messages lost with the connection

The runtime sends each message once and gets no receipt. It finds a lost
connection only some time later, and messages sent in between can be lost. The
runtime does not send them again. It reports how many there can be:

- `diagnosticsSnapshot().possiblyLostFrames` counts them.
- The text of the `transportFailed` diagnostic ends with "up to N sent messages
  may be lost".

The number is an upper limit. Most of the messages can have arrived:

- Over MQTT, it counts the messages since the last ping that the broker answered.
- Over Zenoh in client mode, it counts the messages of the 30 seconds before the
  router was lost, and those that Zenoh took while the router was away.
- Over Zenoh in peer and router mode, it counts the messages of the 30 seconds
  before a link was lost, also if the other hosts got them. The runtime stays
  `.running`. A message that a host sends while it has no link is not counted.

A clean `stop()` or `reconnect()` adds nothing. Sometimes only the counter
reports a loss: when the runtime had to force the MQTT connection closed, and when
Zenoh replaced its connection within a second. If a message must arrive, use a
Call and wait for its Return.

#### Automatic reconnects

`withRunning` and `start(reconnect:)` reconnect by themselves. Use
`start(reconnect:)` when the runtime lives longer than one call, for example in
a service object, and stop or close it yourself:

```swift
try await runtime.start(reconnect: .backoff())
for await state in await runtime.states() {
    showConnected(state == .running)
}
```

Both take the same policy:

- The default policy is `.backoff()`. The first wait is at most 500
  milliseconds. The wait doubles after each failed attempt, up to 30 seconds,
  and starts again after a success. Pass
  `.backoff(initial:maximum:)` to change both values.
- Pass `reconnect: .manual` to call `reconnect()` yourself.
- A transport with `.recoveryNotifications`, such as Zenoh, first gets about 10
  seconds to recover by itself. Then the runtime replaces the connection.
- A first connection that fails is thrown and not retried, as is a terminal
  failure.

`start()` without a policy and `run()` do not reconnect. Over MQTT the runtime
then stays in `.reconnecting` until you call `reconnect()`. One call makes one
attempt and does not throw. If you need your own schedule, run a loop next to
your work:

```swift
func keepConnected(_ runtime: AxolotyRuntime) async throws {
    while true {
        try await Task.sleep(for: .seconds(1))
        switch await runtime.state() {
        case .reconnecting: await runtime.reconnect()
        case .stopped, .failed, .closed: return
        default: break
        }
    }
}
```

`stop()`, `close()` and the end of `withRunning` also end an attempt that is
still connecting. They can wait for the carrier to give up its connect. Over
MQTT this takes at most about `connectionTimeoutMS` of `MQTTBindingConfiguration`,
10 seconds by default. That happens only if the TCP connection itself gets no answer.

### Links to other hosts

Over Zenoh, a host can run while nobody is connected to it. A link is an open
connection to another host or to a router. The runtime reports the number of its
links:

- `diagnosticsSnapshot().linkCount` is the current number. It is `nil` if the
  transport does not report links, as over MQTT.
- `linkCounts()` returns a stream with the current number and then each change. A
  slow reader gets only the newest number. The stream ends when the runtime
  stops, and at once if the transport does not report links.

```swift
for await count in await runtime.linkCounts() {
    print(count == 0 ? "nobody is connected" : "\(count) links")
}
```

A new link counts after 200 milliseconds, because the hosts first tell each other
what they subscribe to. A lost link stops counting at once.

A link says nothing about the hosts behind an entry point or a router. A client
has one link, no matter how many other hosts use the same router.

A new host missed everything that was sent before its link. When a link appears,
the runtimes on both sides of it therefore send these messages again:

- the objects that it announces with [presence](#soft-state-presence), or its
  identity and IO endpoints if it has no presence
- each open Discover with a payload of up to 2,048 bytes

It waits 100 milliseconds first, so that links that appear together cause one
repetition, and repeats at most once per second. Other messages are not
repeated. That includes an Advertise that you publish yourself without presence.

Only hosts with a direct link repeat. When a client joins an entry point, the
other clients of that entry point get no new link. The new client learns their
objects with its own Discover, or from the next announcement if they use presence.

A host that was already connected gets a repeated Discover too, and its responder
can run twice. The requester still gets each object once per host, for up to 256
answers per request.

## Host transport interface

`AxolotyRuntimeTransport` is the adapter interface between the host runtime and
its carrier. Implementations report one immutable `wireProfile` and
`RuntimeTransportCapabilities`, install the receive callback in
`start(receive:lastWill:)`, install the post-start failure callback with
`setFailureHandler(_:)`, apply effects with `perform(_:)`, and release
callbacks when idempotent `stop()` returns. No installed callback may run after
`stop()` returns. The pre-1.0 `start(receive:)` overload is removed.

The adapter must report every post-start failure through the required failure
handler. A recoverable failure may use the optional recovery callback when the
adapter reports `.recoveryNotifications`. Report the failure before its
recovery: a recovery has no effect while the runtime is running. Failures
thrown by `start`, `perform`, and the profile-interest methods are
`AxolotyError` values.

The runtime awaits each effect before it offers the next. Adapters must preserve
that order when applying effects to their carrier. Publication routes are
already resolved. The public `RuntimeOutboundMessage` initializer rejects an empty route, a route
longer than `WireBufferConfig.maxTopicLength`, and a payload longer than
`WireBufferConfig.maxPayloadSize`. `RuntimeTransportLastWill` applies the same
bounds to its `topic` and `payload`. `OwnedExternalRouteTransition` rejects
routes outside the protocol's fixed route capacity. Adapters that do not
report `.externalRouteSubscriptions` reject external-route effects.

| Capability | Meaning |
|---|---|
| `.lastWill` | Installs the broker-owned last will passed to `start`. |
| `.recoveryNotifications` | Calls the recovery callback after a reported recoverable failure. |
| `.activityCounters` | Updates the runtime-owned transport counter sink. |
| `.profileInterest` | Manages bounded namespace profile subscriptions. |
| `.externalRouteSubscriptions` | Manages exact external-route subscriptions. |

The default route classifier treats every nonempty route as Coaty traffic. An
adapter that advertises `.externalRouteSubscriptions` classifies as `.external`
the exact external routes that it can subscribe to. If a subscription change for
such a route fails, the session continues. A refused subscription ends the
association, and the runtime tries the route again when the Associate is
repeated. `transportFailed` diagnostics report these failures, at most one every
ten seconds. An adapter reports a lost connection through its failure handler.
The runtime includes the capability set in `RuntimeCapabilityInformation`,
alongside protocol capabilities, the selected wire profile, and finite
capacities.
Adapters must copy and bound inbound route and payload bytes before invoking
the receive callback. No borrowed wire view crosses the transport seam.

## Operations and events

The runtime exposes the thirteen closed Coaty Core families through typed
values:

- one-way operations: `advertise`, `deadvertise`, `channel`, `associate`, and
  `ioValue`;
- requests: `discover`, `query`, `update`, and `call`;
- responses: `resolve`, `retrieve`, `complete`, and `returnEvent`.

Submit these values through the matching runtime entry point: `publish(_:)`
for one-way operations, `request(_:)` for requests, and `respond(_:)` for
responses. The runtime supplies its configured source identity when it
translates each value to the shared protocol operation. Associate accepts a
context name through `.associateInContext(contextName:payload:)`. A context name
is required: the runtime rejects `.associate(_:)`, and a `call` without an
operation, with `malformedFrame`. Both forms are deprecated since 1.11.0.
Use `.associateInContext(contextName:payload:)` and
`.call(correlationID:operation:payload:timeoutMS:)`.

If you build your envelopes as JSON, `RuntimeEnvelopeCodec` gives you the
payload for either transport:

```swift
let codec = RuntimeEnvelopeCodec(profile: transport.wireProfile)
let payload = try codec.encode(Array(json), as: .advertise)
let receipt = await runtime.publish(.advertise(payload))
```

For `coaty/3` it returns the JSON. For `axoloty/1` it writes the deterministic
CBOR form of the same envelope. `encodeObject(_:)` does the same for one object,
for `advertise(objectID:object:leaseMS:)` and `replace`. The rules:

- Only the identifier fields of the event schema become CBOR UUIDs: `objectId`,
  `parentObjectId` and `locationId` of each object that the event carries, the
  `objectIds` of a Deadvertise, and `ioSourceId` and `ioActorId` of an
  Associate. Every other string stays text, also when it looks like a UUID.
  This includes the `objectId` of a Discover and objects inside `privateData`,
  `parameters` or `result`.
- A number with an integral value from -2^63 to 2^64-1 becomes a CBOR integer,
  also when it is written as `1.0` or `1e2`. Any other number becomes the
  nearest `Double`, so digits beyond its precision are lost. A number beyond
  the range of a `Double` is refused.
- Malformed JSON, a repeated key in any object, an invalid identifier and a payload above
  `maximumPayloadBytes` throw `AxolotyError.invalidArgument`. The codec does
  not check required fields. The runtime does that when you publish.

The codec is for complete envelopes. A `RuntimeValueCodec.json()` value in a
[typed contract](#typed-contracts) still works on `coaty/3` only.

`RuntimeEventValue` contains an owned payload and a `RuntimeEventContext` with
source identity, optional correlation, namespace, route classification,
monotonic receipt time, provenance, and (for Channel events) the copied
semantic `channelIdentifier`. It never exposes a raw transport topic or a
transport-owned buffer.

`AxolotyIoRouting` and `AxolotySensorThings` support only the `coaty/3` JSON
profile. A runtime that registers either module fails `start()` with
`AxolotyError.invalidConfiguration(option: "modules", …)` on a transport that
carries `axoloty/1`. Both modules read event payloads up to the runtime's
configured limit; each object inside a payload, and the property names and
operands of a Query filter, are still limited to 2,048 bytes. IO routing and the
Thing-driven Sensor registry emit a `malformedPayload` diagnostic for
advertisements, withdrawals and responses that they cannot decode. A
SensorThings source does not answer a Discover or Query that it cannot decode.

`AxolotySensorThings` adds the atomic `RuntimeBuilder.sensorThings(limits:_:)`
configuration transaction. Register sources and fixed-Sensor observation
streams through its `SensorThingsConfiguration` closure.
All typed Sensor/Thing producers and fixed-Sensor observation streams are
validated and installed as one transaction. A second transaction is rejected;
direct observation subscribes only to its configured Channel.
Thing-driven observation is a separate `observations(forSensorsOf:matching:buffering:)`
workflow. It discovers one exact Thing, queries bounded Sensors whose
`parentObjectId` matches that Thing, and reports deterministic catalogue
changes. Its observation stream accepts only the default Sensor-ID Channel
after both the Sensor and Thing are registered.

### Request delivery and migration

Discover accepts Resolve, Query accepts Retrieve, Update accepts Complete and
Call accepts Return. Each active correlation delivers every matching response,
including repeated replies from the same peer. A Complete for a Query returns
`correlationMismatch` and leaves the Query open.

A reply does not close its request, so a later matching reply is still
delivered while there is room. When a new request finds no free slot, admission
makes room in this order:

1. It expires the requests whose deadline has passed. The host reports each as
   `expire(nowMS:)` does.
2. It frees the oldest Call or Update that already received a Return or
   Complete, and repeats until the new request fits. It emits no expiry
   diagnostic, and a later reply returns `correlationMismatch`.

Admission never frees an active Discover or Query, a request without a reply,
or a request that `first` or `collect` owns before its deadline. The new
request fails with `capacityExceeded` when those hold every slot, and nothing
is freed. To close a request earlier, call `cancel(correlationID:)`.

An Update with a noncanonical `objectType` reserves two dispatch actions and
two pending correlations together. A one-slot runtime rejects it with
`capacityExceeded`. The core topic uses the supplied ID. The object-type topic
uses a distinct ID with the high bit of the first byte flipped. A collision
with either retained ID rejects the whole operation as `duplicate`. The
`correlatedResponse` selector for the supplied ID receives both sets of
Completes. The event context and static routing key retain the wire ID.
Cancelling either ID closes both. Diagnostics count one admitted request,
two pending slots and each delivered response separately.

A local request yields one local event. The processor ignores inbound request
echoes from a local source. Each peer Update copy can invoke the same handler
with its own correlation. Make side effects safe to repeat and size the handler
concurrency and event buffer for both copies. See the
[decision and capture](./wire-compatibility.md#update-and-request-delivery).

A finite `timeoutMS` must be in `1...Int32.max` milliseconds. Call
`expire(nowMS:)` at least once every `Int32.max` milliseconds while timed
correlations are outstanding. The signed comparison uses truncated monotonic
time and works across a wrap within that interval. Discover with
`timeoutMS: nil` remains active until cancellation, reconnect, or shutdown.
A correlation ID cannot be reused while its active or terminal record is
retained. Free slots are used before terminal records are reclaimed, oldest
first.
Responses for cancelled, expired or mismatched correlations are rejected
without mutation.
Reconnect restores the profile subscriptions. It advertises the runtime's
identity, its IO endpoints and the objects with a lease again. It does not
repeat an Advertise that you published without a lease, and it does not replay
accepted request commands or reopen their pending correlations.

Application event streams are registered before startup and use one bounded
`RuntimeBufferingPolicy`: `failAfterDrop` (the default), `fail`, `dropOldest`,
`dropNewest`, or `coalesceLatest`. When it is full, `failAfterDrop` keeps the
oldest events and `fail` the newest, and both fail the runtime. Transport ingress never silently discards
protocol input. If its bounded queue is full, the runtime fails rather than
continuing with a gap; see [queue limits](#queue-limits).

Frames that arrive while the runtime starts or reconnects wait in the same
queue and are processed in order once it is `.running`. If the queue fills
first, only that attempt fails: `start()` throws, and a reconnect stays in
`.reconnecting` so that you can call `reconnect()` again. The same applies when
the connection is lost before the runtime is running.

A host withdrawal or presence re-announcement can produce up to 129
synchronous actions for 64 association rows. A local Deadvertise publication
uses one ordinary dispatch slot. The outbound queue reserves up to 64
additional slots for external route deactivations from these releases.
Removing a row without a transport effect uses no queue space. If the
required slots are unavailable, the runtime rejects the operation before
changing any rows. Graceful stop drains the queue before sending its own
withdrawals directly.

### Queue limits

The received messages (`ingress`) and the
[tracked objects](#object-limits) (`protocolMaximumObjects`) are at most 256.
Every other value in `RuntimeCapacities` that counts entries is at most 64. The
defaults are the maximum, except where the table says otherwise. You can only
make a queue smaller.

| Queue | When it is full |
|---|---|
| Received messages (`ingress`) | The runtime fails with `capacityExceeded` and cannot be used again. `run()` and `withRunning` throw. |
| Messages to send (`dispatch`) | The new publication or request is refused with `capacityExceeded`. A publication can [wait for room](#wait-for-room-to-publish). The [reply of a handler](#replies-when-the-queue-is-full) is still sent. |
| Open requests (`protocolMaximumPendingCorrelations`) | See [request delivery](#request-delivery-and-migration). |
| Handlers that run (`handlersInFlight`, 16 by default) | The new message gets no handler. Replies that wait beyond `dispatch` count here for new requests. A `handlerSaturation` is counted. |
| A stream registered on the builder | Its buffering policy decides. The default, `failAfterDrop`, fails the runtime. In a hosted runtime, unread events also share a [byte budget](#memory-held-by-a-hosted-runtime). |
| A scoped observation | Its overflow policy decides. The runtime continues. |

#### Wait for room to publish

A publication can wait until the `dispatch` queue takes it. Give it the longest
time to wait:

```swift
let receipt = await runtime.publish(
    .channel(identifier: "progress", payload: payload), waitingAtMost: .seconds(5)
)
try await runtime.publish(progress.publication(value), waitingAtMost: .seconds(5))
```

- Publications that wait keep their order. A publication that does not wait can go
  before them.
- `.accepted` says that the runtime took the message. It is not sent yet.
- The result is `capacityExceeded` when there was no room in time, or when the task
  was cancelled. The message is then not sent.
- At most `dispatch` publications can wait. One more is refused at once.
- A message that can never fit is refused without the full wait. An Advertise of an
  application object takes two places, so it needs a `dispatch` of 2 or more.
- `stop()` ends the wait with `notRunning`.
- During a reconnect, the publication takes a place in the queue for that time.
- In a hosted runtime, it also waits for the [byte budget](#memory-held-by-a-hosted-runtime).
- Requests cannot wait. Their deadline starts when the runtime accepts them.

Do not use a long wait for values that get old. Publish the newest value instead.

Experimental Zenoh holds received messages back in its own queue until the
runtime has room, so a burst does not fill `ingress`. If its own queue is full,
the runtime goes to `.reconnecting`. See
[Bursts and full queues](transports/zenoh.md#bursts-and-full-queues).

Over MQTT, the binding stops reading while half of `ingress` waits, so the broker
keeps the next messages. This has limits:

- Sends and pings of this connection wait too. The binding therefore waits for 2
  seconds at most, or for half of `operationTimeoutMS` if that is shorter. A
  runtime that takes no message in this time still fails when `ingress` is full.
- A broker can drop messages for a client that reads slowly. The runtime cannot
  see that.
- If messages arrive faster than the runtime takes them for a long time, the
  answer to a ping is late. The runtime then goes to `.reconnecting`.

A large fleet that answers one Discover at the same moment sends such a burst.
Ask for one object, or divide the fleet into namespaces.

#### Read messages in bursts

Use a scoped observation for messages that can arrive in bursts. It cannot fail
the runtime. Let its body only move events into a buffer of your own, and do the
work elsewhere:

```swift
enum Input: Sendable {
    /// Events may be missing. Request the current state with a Discover or Query.
    case refresh
    case event(RuntimeEventValue)
}

struct InboxFull: Error {}

func follow(
    _ runtime: AxolotyRuntime,
    _ selector: RuntimeEventSelector,
    handle: @escaping @Sendable (Input) async throws -> Void
) async throws {
    try await runtime.withRunning { running in
        let (inputs, inbox) = AsyncStream.makeStream(
            of: Input.self, bufferingPolicy: .bufferingOldest(1_000)
        )
        async let moving: Void = moveEvents(from: running, selector, to: inbox)
        for await input in inputs { try await handle(input) }
        try await moving
    }
}

func moveEvents(
    from runtime: AxolotyRuntime,
    _ selector: RuntimeEventSelector,
    to inbox: AsyncStream<Input>.Continuation
) async throws {
    defer { inbox.finish() }
    while true {
        do {
            return try await runtime.observe(
                selector, from: .peers, overflow: .lossSensitive(capacity: 64)
            ) { events in
                inbox.yield(.refresh)
                for await event in events {
                    guard case .enqueued = inbox.yield(.event(event)) else { throw InboxFull() }
                }
            }
        } catch RuntimeObservationError.overflowed {
            continue
        }
    }
}
```

- When the observation loses an event, it ends with `overflowed`. The example
  then observes again and asks for a refresh.
- Messages that peers send while the runtime reconnects are lost too, and the
  observation does not end. Request the current state after a reconnect.
- If `withRunning` throws, the runtime cannot be used again. Build a new one.
- This does not protect the received messages (`ingress`) over MQTT. See
  [Queue limits](#queue-limits).

### Object limits

A host runtime tracks at most 256 objects. Its own advertised objects, its
identity and the objects of all its peers share this limit
(`capacities.protocolMaximumObjects`). A static runtime tracks as many as it has
slots. In a debug build, creating a host runtime needs about 350 KB of stack, and
a secondary thread on macOS has 512 KB.

| The table is full and | Result |
|---|---|
| a peer advertises a new object | The application gets the Advertise. The object is not tracked. |
| the runtime advertises a new object | It replaces a tracked peer object. If all of them are its own, the receipt is `capacityExceeded`. |

What changes for an object that is not tracked:

- With [presence](#soft-state-presence), the application gets the
  Advertise again with each refresh, by default every 10 seconds.
- When a slot is free, the next Advertise of the object is tracked again.

A host runtime still reports the end of such an object. It keeps the lease of each
peer object without a slot, up to 4,096 of them, and `presenceExpiries()` reports a
lease that ends without a refresh. This also holds when an object of the runtime
replaces a tracked peer object: beyond the 4,096 places, the runtime reserves one
place for each slot of the object table. If it still cannot keep the lease of
such an object, `diagnosticsSnapshot().presenceExpiriesDropped` counts the lost
report. A normal withdrawal arrives as before. An
[experimental ordered reader](#experimental-ordered-reader) gets the end of an
object without a slot as `.removed`, as for a tracked object.

Each Advertise of a peer has two values in its `RuntimeEventContext`. Both are `nil`
for other events and for the runtime's own Advertise.

| Value | Meaning |
|---|---|
| `isTracked` | The object has a slot. If not, each refresh delivers it again. |
| `reportsExpiry` | `presenceExpiries()` reports the end of this lease. It is `false` if the peer declared no lease, if the runtime has no presence, or if the runtime already keeps 4,096 leases. |

Give an object with `reportsExpiry == false` a deadline of your own, and extend it with
each refresh. A static runtime does not keep such leases, so a device needs that
deadline for each object with `isTracked == false`
([ADR 0028](adr/0028-host-keeps-leases-of-untracked-objects.md)). Without presence
there is no refresh and no expiry.

To see that the limit is reached, compare `activeObjects` with
`capabilities.maximumObjects` in `diagnosticsSnapshot()`. Peers cannot see it.

Release 1.4.0 and earlier track 64 objects. On `axoloty/1` they also refuse what
does not fit, and the application does not get the Advertise. If such
participants are in the fleet, keep all objects that they see at 64 or fewer,
their own included.

A hosted runtime keeps the payload of each object that it advertises with a
lease. These payloads count against the 320 that it can hold for sending. With 256
objects, 64 other messages can still wait to be sent. The 128 MiB can be used up
earlier: 256 objects of 512 KiB fill them.

#### Experimental peer tracking snapshot

With `@_spi(AxolotyExperimental) import Axoloty`, call
`await runtime.peerTrackingSnapshot()` to check the current table. This prototype
returns `nil` outside the running state, including during reconnect. A running
runtime with no tracked peers returns an empty `objects` array.

Each entry pairs `sourceID` and `objectID`. The array omits local objects and has
no defined order. `hasPresenceLease` is true only when the processor manages a
lease for that record. Reading the table does not renew a lease.

An absent object can still have a live owner. A snapshot cannot tell you why
an object lost its slot or show every change between reads. Before removing a
catalog entry, check for newer evidence and discard stale results from another
runtime or an older `transportEpoch` of this runtime.

#### Experimental ordered reader

With `@_spi(AxolotyExperimental) import Axoloty`, use
`withOrderedReader(objectTypes:sourceID:objectID:channel:limits:_:)` on a
running host runtime. The reader starts empty, observes matching peer
objects and can issue one Discover at a time. Read batches serially with
`next()`. Check `isCurrent(_:)` after asynchronous decoding. A reset
invalidates earlier work. A gap ends the reader and requires a fresh
attachment. The caller owns the runtime and any retry policy.

For a wake-up without detaching, call `next(untilMS:)` with an absolute time
on the reader's monotonic clock (`reader.nowMS`). The result is `.batch` for a
commit before that time, even if you resume later. A `.deadline` leaves any
later batch queued, including one committed at the deadline. It also leaves
the Discover open until its own deadline or completion. A terminal marker
takes precedence and the next read returns `.end`. Cancelling either form of
read ends the attachment.

With both `sourceID` and `objectID` set, a withdrawal of that object or its
provider produces `.removed` even before the first matching delivery. A
broader reader can only identify objects it already knows. In either case
the reader blocks stale Resolve for those keys through the end of the round
and still delivers new matching Channel readings.

On transports that repeat Discover, `.repeatCacheFull` marks the 256th
distinct answer identity in the round, including answers outside the
reader's filter. Further identities can arrive more than once.
`.repeatSuppressed` identifies a suppressed answer within the selected
source and object IDs. Suppression precedes type filtering. Neither notice
proves that the peer is present.

For tests, `AxolotyRuntime.init(definition:transport:nowMS:sleepUntilMS:)`
accepts a monotonic millisecond clock and a cancellation-aware wait on that
clock. It drives reader, presence and link deadlines. The transport still
supplies frame receipt times. Call `await runtime.orderedReaderSnapshot()`
to inspect logical charges across readers, including queued work, open
rounds, pending timed reads, the shared timer and repeat entries.

The default limits allow 64 unread batches, including the markers for rounds and
reconnects. A burst of 64 objects can therefore end the reader with a `batches`
gap. If more objects can arrive before you read them, pass larger `limits`. The
maximum is 512 keys, 512 batches, 1,024 changes and 8 MiB.

The [host trial](./proposals/scoped-reader-trial.md#experimental-ordered-reader)
describes ordering, capacity limits and remaining consumer checks.
This SPI may change or disappear in any release.

### Scoped requests and observations

The scoped calls own the correlation, the buffer and the cleanup for one unit
of work. They need no stream registration on the builder.

```swift
try await runtime.withRunning { running in
    let request = RuntimeScopedRequest<[UInt8]>.call(operation: "thermometer.read", payload: parameters)
    let reading = try await running.first(request, deadline: .now + .seconds(5))
    let replies = try await running.collect(request, limit: 4, deadline: .now + .seconds(5))
}
```

- `withRunning` starts the runtime, runs the body and closes on every exit. It
  [reconnects](#reconnecting) after a lost connection. A terminal runtime
  failure cancels the body and is thrown. The body must cooperate with
  cancellation.
- `first` and `collect` publish one request with a runtime-allocated
  correlation. The `discover`, `query`, `update` and `call` factories take an
  encoded payload and return reply bytes unchanged, including Returns that
  carry a remote error.
- `observe` attaches a bounded stream for the duration of a closure. It can
  attach while running or reconnecting, survives a reconnect and shares
  `eventStreams` capacity with builder streams. With a selector it delivers
  all events; pass `from: .peers` to leave out the runtime's own.

**Admission caveat.** Admission is local. An accepted publication or request,
or a typed `publish` that returns, does not prove transport handoff, delivery,
remote execution or processing. A missing reply does not prove that no peer
acted, and one reply does not prove that only one peer acted.

**Endings.** A request scope ends on the first reply or limit, the deadline,
task cancellation, `cancel(correlationID:)`, `expire(nowMS:)`, transport reset,
stop, close or runtime failure. After a deadline or disconnect, `first` and
`collect` still evaluate queued replies. The first reply, the limit and
cancellation discard them. `collect` throws only when nothing was submitted.
`limit` must be in `1...capacities.stream`.

**Overflow.** A request buffers `capacities.stream` replies. When it is full,
new replies are dropped and counted in `droppedReplies`. With `collect(_:by:)`,
a dropped reply leaves its key absent, so check `droppedReplies` before you
treat the keys as complete. An observation selects its policy:
`latestValue` and `lossy(capacity:)` evict the oldest event;
`lossSensitive(capacity:)` ends that observation only, and `observe` throws
`overflowed`. Each loss raises an `applicationEvents` / `dropped` diagnostic.

**Hosted scope budget.** All scopes of a hosted runtime share one budget for
values that wait to be read: 32 values and 64 MiB. A value that does not fit is
dropped as described above; it does not fail the runtime. Other scopes can use
the budget up, so a buffer can lose a value, and a `lossSensitive` observation
can overflow, before its own capacity is full. A lossy buffer evicts its own
oldest values only when that makes room for the new one. Replies returned by
`collect` belong to the caller and are outside the budget.

### Typed contracts

A contract names an operation, object type or Channel and the codecs for its
values. A `RuntimeValueCodec` writes and reads one complete value. On MQTT, which
carries `coaty/3`, use `json()` with a `Codable` type.

```swift
import Axoloty
import AxolotyWire

// The property names are the wire names. A Coaty object needs these four.
struct Thermometer: Codable, Sendable {
    let objectId: UUID16
    let name: String
    var coreType = "CoatyObject"
    var objectType = "com.example.Thermometer"
}

struct Offset: Codable, Sendable { let offset: Int }
struct Reading: Codable, Sendable { let celsius: Double }

let thermometers = try RuntimeObjectContract<Thermometer>(
    objectType: "com.example.Thermometer", object: .json()
)
let read = try RuntimeCallContract<Offset, Reading>(
    operation: "thermometer.read", parameters: .json(), output: .json()
)
try builder.respond(to: read) { call in
    .response(Reading(celsius: 21.5 + Double(call.parameters.offset)))
}

let reading = try await runtime.first(read.request(Offset(offset: 1)), deadline: .now + .seconds(5)).value
```

- `json()` works for `coaty/3` only. On `axoloty/1`, `publish` and requests throw
  `notEncodable`, and received values are `.undecodable`. A responder raises
  `handlerFailed` and its requester waits for the deadline. Write a codec for
  that profile, as shown below.
- **`Codable` drops unknown fields and the exact text of numbers.** To change an
  object that another application owns, use `encoded`.
- `UUID16` is written in lowercase, as the runtime does. Foundation's `UUID` is
  written in uppercase, so a peer that compares text sees a different
  identifier. Convert with `UUID16(uuid)` and `UUID(uuid16)`.
- A `Double` arrives with the same value. NaN and infinity cannot be encoded.
- A `Date` property fails in both directions, because no date format is right for
  every peer. Use a number or a string property.
- `Data` is Base64 text. A `nil` property is left out.
- A Call result can also be a single number, string or Boolean, for example
  `RuntimeCallContract<Offset, Double>`.

For `axoloty/1`, or to serve both profiles, write the codec by hand. The
writer and the reader use the profile of the transport.

```swift
import Axoloty
import AxolotyWire

struct MissingField: Error {}

func integer(_ key: StaticString) -> RuntimeValueCodec<Int> {
    .object(
        encode: { value, writer in
            try writer.beginObject()
            try writer.writeIntField(key, value)
            try writer.endObject()
        },
        decode: { reader, _ in
            guard let value = reader.readInt(key) else { throw MissingField() }
            return value
        }
    )
}

let read = try RuntimeCallContract(
    operation: "thermometer.read", parameters: integer("offset"), output: integer("celsius")
)
```

- `RuntimeValueCodec.init` takes an `encode` closure and a `decode` closure.
  `object` is a form for object-shaped values. `encoded` passes bytes through
  unchanged, so unknown fields and number lexemes survive.
- The transport selects the wire profile. A value is encoded when it is
  submitted, not when the request or publication is made. `encoded` bytes are
  for one profile only, and no contract transcodes them. For a complete JSON
  envelope, see `RuntimeEnvelopeCodec` under
  [Operations and events](#operations-and-events).
- Codecs run on the caller's task or the handler's task, never on the runtime.
- Call parameters must be an object or an array.
- An object holds a limited number of top-level fields. This is for every contract
  value: parameters, results, advertised objects, private data and `encoded` bytes.
  A nested object has no such limit.

  | Codec | On `coaty/3` | On `axoloty/1` |
  |---|---:|---:|
  | `json()` | 256 | not supported |
  | `encoded`, `init(encode:decode:)` | 256 | 24 |
  | `object` | 24 | 24 |

  The limits of the other roles are in
  [Limits of fields by role](wire-compatibility.md#limits-of-fields-by-role).
- `RuntimeObjectContract` makes Advertise publications. The codec writes the
  whole object. Its `objectType` must be the contract's.
- `deadvertisement(objectID:)` withdraws an object that the runtime advertises.
  For any other object, `publish` throws `.notAdmitted` with the rejection
  `.protocol(.malformedFrame)`. A graceful stop does not withdraw contract
  advertisements, so withdraw them first. Do not withdraw the runtime's own
  identity, because peers then see it leave.
- `RuntimeChannelContract` publishes one object, with optional `privateData`.
  `privateData` must be an object. Use raw publish for several `objects`.
- Both contracts need an object with `objectId`, `coreType`, `objectType` and
  `name`, as CoatyJS does.
- `publish` returns nothing. It throws `RuntimePublicationError.notEncodable`
  for a value that cannot be encoded, and `.notAdmitted` with the rejection when
  the runtime refuses it. A request throws the same cases of
  `RuntimeRequestError`. Nothing is submitted then. The raw `publish` and
  `request` calls still return a `RuntimeReceipt`.
- A Return with an `error` is `RuntimeTypedEventFailure.remote(code:message:)`.
  A missing code or message is `nil`. A reply the codec refuses is
  `.undecodable`. `accepting` sees both. A `null` error counts as no error, and
  a `null` result goes to the codec.
- A Return without `result`, `error` and `executionInfo` fields is read as a
  bare object result. A Call without `parameters` and `filter` is read as a
  bare object of parameters.
- `first` throws `RuntimeRequestError`: `notEncodable`, `notAdmitted`,
  `deadlineExpired`, `cancelled`, `disconnected` or `replyFailed`. `collect`
  returns the replies it has and says in `completion` why it ended. A `limit` out
  of range throws `invalidLimit(maximum:)`.
- A typed Call responder returns `.response(value)`,
  `.remoteError(code:message:)` or `.noResponse`, which sends no Return. The
  invocation has `parameters`, `sourceID` and `correlationID`.
- A typed Call responder can return any integer error code. The error Return is
  limited to 1,024 bytes. A longer one raises `handlerFailed` and sends no
  Return.
- A typed responder runs up to 4 Calls at once, and never more than
  `capacities.handlersInFlight`. Pass `maximumConcurrentInvocations: 1` for a
  handler that must run alone. The raw `respond(to:)` still defaults to 1.
- When a typed handler throws, the caller receives a Return with error code
  -32603 and the message `Internal error`. The text of the thrown error stays in
  the local `handlerFailed` diagnostic. Return `.remoteError` to send your own
  code and message.
- Nothing is sent, and a diagnostic is raised, when the handler throws because it
  was cancelled, when the parameters cannot be decoded, when the result cannot be encoded, or
  when a Call arrives while all invocations are busy. The caller then waits for
  its deadline.
- A Call reaches every provider of the operation, and `first` accepts the first
  reply by default, also an error. A caller with several providers should filter
  in `accepting`, for example by `context.sourceID`, or accept only successful
  results.
- A typed Call responder does not receive a Call context filter. An earlier generic
  Call handler takes the Calls of a later typed one.

A raw handler reply that is empty, above the payload limit, malformed or refused
is not sent. It raises one `handlerFailed` diagnostic with or without hosted
limits.

#### Replies when the queue is full

A handler that answers a Discover, Query, Update or Call keeps a place for its
reply while it runs. Other publications cannot use the place, so the reply is
sent also when the `dispatch` queue is full. These places are in addition to
`dispatch`. Their number is `handlersInFlight`.

A new request starts no handler while the handlers that run and the replies that
wait in these places hold all of them. The runtime then counts a
`handlerSaturation`, and the requester waits for its deadline.

A reply can still get lost when the connection is lost, or when the
[byte budget](#memory-held-by-a-hosted-runtime) of a hosted runtime is used up.

#### Object requests

`RuntimeObjectContract` also makes the requests for its object type. Use them
with `first` and `collect`.

| Request | Publishes | Reply value |
|---|---|---|
| `discovery()` | Discover with `objectTypes` | the object of one Resolve |
| `discovery(objectID:)` | Discover with `objectId` as text | the object of one Resolve |
| `query()` | Query with `objectTypes` | the objects of one Retrieve |
| `update(_:)` | Update with the object | the object of one Complete, or `nil` |

- A reply without a result can report an error. It is
  `.remote(code:message:)` when the object is absent or empty, or the array is
  empty, and `privateData` has an integer `code` and a string `message`. A raw
  handler's `.remoteError` answers in this form. A Complete with no object is
  also `.remote` when it has an `error` member.
- A Resolve must carry an object. One with only related objects never reaches
  `discovery()`.
- A `coaty/3` Retrieve holds at most 512 objects. A longer one is
  `.undecodable`.
- A reply object of another `objectType` is `.undecodable`. In a Retrieve, one
  refused object fails the whole reply.
- `update(_:)` checks its object as `advertisement(_:)` does. A type that is not
  the core type's own goes out on two routes, which the runtime tracks as one
  request. A provider that receives both may answer twice, so key replies by
  source.
- Object filters, join conditions, `externalId`, related objects and private
  data need the raw request factories.

#### Object responders

`respondToDiscovery(of:)` and `respondToQuery(of:)` answer the requests for one
object type. Return `nil` to send no reply.

```swift
try builder.respondToDiscovery(of: thermometers) { request in
    request.objectID == nil || request.objectID == thermometer.objectId ? thermometer : nil
}
try builder.respondToQuery(of: thermometers) { _ in [thermometer] }
```

The runtime reads the request before a handler starts. It runs the first
registration that matches, in registration order:

| Registration | Matches |
|---|---|
| `respondToDiscovery(of:)` | a Discover with the contract's type in `objectTypes`, or with an `objectId` alone |
| `respondToQuery(of:)` | a Query with the contract's type in `objectTypes` |
| raw `respond(to: .discover)` or `respond(to: .query)` | every request of the family |

- Responders for different types can share one runtime. Each answers only its own
  type. When a request lists several types, only the first responder that matches
  answers.
- **An `objectId` alone does not tell the type.** The typed Discover responders
  are asked one after another, in registration order, until one returns an object
  or throws. Return `nil` for an identifier that you do not know. A responder
  that already runs its maximum of handlers ends the sequence. A raw handler
  that is registered later is not asked.
- A Discover with `externalId`, `coreTypes` or an `objectId` that is not a UUID,
  and a Query with `coreTypes`, `objectFilter` or `objectJoinConditions`, never
  match a typed responder. Neither does a request with more than 512
  `objectTypes`. A raw handler that is registered later gets them.
- A raw handler that is registered earlier takes all requests of its family, so
  register it last. `sensorThings` registers raw handlers for Discover and Query.
  Call it after the typed responders. A typed responder then takes the requests
  with an `objectId` alone, also for Sensors and Things.
- A request that no registration matches is not answered. It raises no
  diagnostic, and the requester waits for its deadline.
- `request.objectID` is the wanted object, or `nil` for any object of the type.
  An object with another `objectId` is not sent and raises `handlerFailed`.
- A Discover responder returns one object. A Query responder returns all objects
  of one Retrieve, which must fit one payload. An empty array sends an empty
  Retrieve.
- The limit of 4 handlers at once, a thrown error and the cases that send nothing
  are as for a typed Call responder. A thrown error reaches `first` and `collect`
  as `.remote(code: -32603, message: "Internal error")`.
- An Update responder stays raw.

#### Typed observation

`observe` takes an object contract or a Channel contract in place of a
selector. The stream yields `RuntimeTypedEvent` values and decodes each one on
the reader's task.

- Only events of other sources arrive. Pass `from: .all` to receive the
  runtime's own events too. An own advertisement then arrives once, with
  `.local` provenance. An own Channel publication arrives as `.local`, and again
  as `.transport` when an MQTT broker echoes it.
- An object contract yields the Advertise events of its `objectType`.
- A Channel contract yields `RuntimeChannelValue`: the `object` and optional
  `privateData`. A contract without private data ignores any that arrives.
- An event that cannot be decoded is delivered with `.undecodable`, and the
  stream continues. A Channel event with several `objects`, or with private
  data and no object, is one of them.
- Overflow, detach and reconnect behave as for a raw scoped `observe`.

**Advertise is not a state-update channel.** Publish changing state on a
Channel, or withdraw the object with `deadvertisement(objectID:)` before you
advertise it again. A repeated Advertise of one object by one source behaves as
follows.

| Who sees the repeat | Result |
|---|---|
| The publishing runtime without presence | rejected with `.protocol(.duplicate)`, in both profiles |
| The publishing runtime with presence | accepted and published again; rejected with `.protocol(.duplicate)` if presence manages the object |
| A `coaty/3` peer | delivered |
| An `axoloty/1` peer without presence | not delivered, also after the source restarts without Deadvertise |
| An `axoloty/1` peer with presence, Advertise without a lease | not delivered |
| An `axoloty/1` peer with presence, leased Advertise, same `ownerEpoch` | lease renewed, not delivered |
| An `axoloty/1` peer with presence, leased Advertise, new `ownerEpoch` | delivered |

A contract advertisement carries no lease.

This function announces one object and asks who else has that type. It uses
contracts only. A test runs it in both wire profiles over an in-memory
transport.

```swift
func announceAndDiscover(
    _ runtime: AxolotyRuntime,
    thermometers: RuntimeObjectContract<Sensor>,
    sensor: Sensor,
    deadline: ContinuousClock.Instant
) async throws -> [Sensor] {
    try await runtime.withRunning { running in
        try await running.publish(thermometers.advertisement(sensor))
        let found = try await running.collect(thermometers.discovery(), limit: 1, deadline: deadline)
        return try found.replies.map { try $0.get() }
    }
}
```

The [thermometer example](../Examples/Sources/HostRuntimeExample/SensorExample.swift)
runs contracts against a broker with two providers.

#### Departures

`observeDepartures` reports withdrawn objects and peers that leave. Each
Deadvertise gives one `RuntimeDeparture` with its `objectIDs`. The sender is
`context.sourceID`.

```swift
import Axoloty
import Foundation

try await runtime.observeDepartures(overflow: .lossSensitive(capacity: 16)) { departures in
    for await event in departures {
        let peer = event.context.sourceID
        if try event.get().objectIDs.contains(peer) {
            print("\(UUID(peer)) left")
        }
    }
}
```

- When `objectIDs` contains the source ID, the departure concerns the peer
  itself. Otherwise the peer only withdrew objects.
- An Axoloty peer reports that it left only if it was built with `identity:`. A
  graceful stop then withdraws the identity, and an MQTT broker sends the last
  will when the connection breaks. A runtime with only a `sourceID` has no last
  will.
- Neither one lists objects from contract advertisements. Invalidate those
  objects when their provider leaves. If the same identity can restart,
  check for a live replacement before treating it as offline.
- A Deadvertise carries no object type, so you cannot limit the observation to
  one contract. It can also name objects that you never saw.
- An identifier that is not a UUID is left out. `objectIDs` can therefore be
  empty.
- A departure that happens while the observer is disconnected is not delivered
  later.
- Pass `from: .all` to receive the runtime's own withdrawals too. An MQTT broker
  echoes them, so each arrives as `.local` and again as `.transport`.
- The end of a presence lease and a lost host are not departures. Use
  `presenceExpiries()`.

##### When an MQTT host disappears

The broker decides when to publish the will. The binding requests a 30-second
keepalive. The [client’s own ping timeout](#reconnecting) measures loss in the
other direction.

In [Linux loopback trials](https://github.com/phynics/axoloty/issues/1373#issuecomment-8216896823)
with Mosquitto 2.0.11, a second Axoloty host received the Deadvertise
3.82 and 9.01 ms after `SIGKILL` closed the client socket. When a relay
dropped traffic but kept the broker socket open, delivery took 47.18 to
47.67 seconds from the start of silence across four trials. These times
give no upper bound.

Restoring the same connection after 27 seconds caused no departure. Starting
a new binding with the same Axoloty identity creates a different MQTT client
ID. In both early restarts the old connection’s will arrived **44 to 45
seconds after the replacement advertised**, while the replacement was running.
The Deadvertise carries no session ID.

If the provider answers Discover, request a known object again. A correlated
Resolve from that source gives fresh evidence of reachability.

### Typed IO endpoints

Register sources and actors with `RuntimeBuilder.ioSource` and `ioActor`. Publish
values and read the association state through `AxolotyRuntime.io`. A source sends
values only while it is associated with an actor. The static runtime has the same
model through `registerIoSource`, `registerIoActor`, `publishIoValue` and
`flushIo`; see [embedded IO](embedded-io-endpoints.md).

When working directly with Associate messages, use `updateRateMS` on
`AssociateWireData` and `OwnedAssociateWireData`. It preserves the full
`UInt32` interval. The [legacy `updateRate` property](wire-compatibility.md#associate-update-rate-on-32-bit-targets)
cannot distinguish an omitted rate from one too large for the target’s `Int`.

`AxolotyRuntime.io.publish` returns `.notAssociated` in two cases:

- The runtime is running, but the source has no association.
- The runtime is not running, for example during a reconnect.

Read `AxolotyRuntime.state()` to tell them apart. In both cases the runtime drops
the value, and a later value can succeed, so a sensor loop can continue while it
waits for a reconnect. After `.stopped`, `.failed` or `.closed`, end the loop.
`.rejected(.malformedPayload)` means that the value itself is wrong, and
`.rejected(.invalidEndpoint)` that the handle belongs to another runtime.

An `Associate` can come from a peer or from the runtime itself, for example from
`basicIoRouting`. If it names an endpoint of the runtime, both have the same
effect: the association streams report the change, and the runtime subscribes to an
external route of its own actor or leaves it. For an `Associate` that the runtime
sends:

- The change takes effect when `publish` returns `.accepted`. The runtime
  subscribes after it has sent the message.
- The application gets one `associate` event, with the provenance `.local`. The
  copy that a broker returns changes nothing.
- It takes up to three places in the dispatch queue: one for the message, one to
  leave a route and one to subscribe. If they are not free, `publish` returns
  `.rejected(.capacityExceeded)` and nothing changes.
- If the connection is lost before the message is sent, the association ends, as
  all associations do. The runtime sends the message after the reconnect, and the
  association starts again when the broker returns it.

### Test an application

`TestMQTTBroker` runs in your test process and needs no other service. Add the
`AxolotyTestBroker` product to the test target only.

```swift
let broker = TestMQTTBroker()
let port = try broker.start()
defer { broker.stop() }
let transport = try MQTTBinding(configuration: .init(host: "127.0.0.1", port: UInt16(port)))
```

The [example test](../Examples/Tests/HostRuntimeExampleTests/SensorExampleTests.swift)
runs three runtimes this way.

## Soft-state presence

Soft-state presence is opt-in on `axoloty/1` and absent from `coaty/3`. Pass a
`RuntimePresenceConfiguration` to `RuntimeBuilder` to lease the runtime identity
and every registered typed IO endpoint. The default lease is 45 seconds and
must be in `1_000...3_600_000` milliseconds.

`AxolotyRuntime.advertise(objectID:object:leaseMS:)` publishes one application
object with an explicit lease and retains the exact envelope bytes. A repeated
identical declaration is idempotent. To declare different bytes or a different
lease, call `replace(objectID:object:leaseMS:waitingAtMost:)`. The runtime
refreshes accepted objects, the identity, and typed IO endpoints from one
bounded timer. Refresh phases are deterministic per object, so objects spread
across the interval and a reconnect does not resynchronize them.

`AxolotyRuntime.presenceExpiries()` returns a bounded stream of
`RuntimePresenceExpiry` values for peer objects whose lease ended without a refresh,
with or without a [slot in the object table](#object-limits). On
Zenoh, it also returns the objects of a host that is gone, after about 3 seconds
instead of the rest of the lease; see
[When a host is lost](transports/zenoh.md#when-a-host-is-lost). The
stream is advisory: expiry and Advertise delivery travel on separate streams,
so a consumer can observe a healing Advertise before the expiry report that
preceded it. To order them, compare times as described below. Expiry does not release
Associate routing rows; a re-announce, the owner's Deadvertise, or a transport reset
does. A peer that declares no lease never expires.

### Replace an advertised object

Peers keep the first bytes of an object until its owner withdraws it. To change
an object, call `replace`:

```swift
let receipt = await runtime.replace(
    objectID: sensorID, object: newBytes, leaseMS: 45_000, waitingAtMost: .seconds(1)
)
```

- The runtime queues a Deadvertise and the new Advertise together, or refuses
  both. If the receipt is a rejection, the previous object is still advertised.
  One rejection is different: if the withdrawal fills an event stream that
  fails the runtime, the receipt is `.rejected(.notRunning(.failed))` and the
  withdrawal can still go out. The runtime is then terminal.
- After a connection loss, the runtime sends a leased replacement that was not
  yet sent at the first timer tick after the reconnect. It does not wait for
  the next refresh.
- It needs two places in the dispatch queue, and three for an object with an
  `objectType` other than the core one. With `waitingAtMost`, it waits for
  them, and for messages that were queued for a reconnect. Without enough
  room in time the receipt is `.rejected(.capacityExceeded)`.
- An object that the runtime does not hold is only advertised.
- With `leaseMS`, the runtime refreshes the new bytes, and a repeat of the same
  declaration sends nothing. A lease needs enabled presence. Without `leaseMS`
  the object has no lease and each call sends it again, on both profiles.
- Handlers and event streams of the same runtime get both events.
- The runtime refuses its own identity and its IO endpoints.
- A runtime with hosted limits needs room for the old and the new bytes until
  both messages are sent.

### Order expiries and advertisements

`RuntimePresenceExpiry.atMS` and `RuntimeEventContext.receiptTimeMS` use the same
clock: monotonic milliseconds that wrap at 32 bits. For one object of one source,
the later time is the newer state. Subtract with `&-`, and read the result as `Int32`:

```swift
let isGone = Int32(bitPattern: expiry.atMS &- advertisement.context.receiptTimeMS) > 0
```

- **Do not ignore an expiry because an Advertise arrived shortly before it.** On Zenoh,
  the expiry of a lost host can come 2.5 seconds after its last Advertise. Before 1.7.0,
  most of the lease lay between them. An ignored expiry is not repeated.
- The delay between the two streams has no upper limit.
- **An Advertise wins a tie.** A queued refresh can reach the runtime after it
  reports an expiry. With presence enabled, the host raises an earlier receipt
  time on a peer Advertise to the latest peer expiry time. This bound applies
  across peers, so the time can also advance when another peer expired. Compare
  times within half the 32-bit clock range (about 24.9 days).
- **A Deadvertise follows the same order.** After an expiry, the time of a peer
  Deadvertise that waited in the queue is one millisecond later than the events
  before it, so it stays later than the Advertise that it withdraws. Compare a
  Deadvertise with an Advertise of the same object as you compare an expiry.
- With a slot, the first Advertise after expiry restores the object. Later
  renewals under the same owner epoch can be silent. Without a slot, the runtime
  delivers every refresh. Apply the same comparison in both cases.
- The ordered reader keeps the binding's original receipt time. Use its batch
  ordinal to order changes within an attachment.

Presence requires the `axoloty/1` profile. Enabling it on a `coaty/3` transport
fails `start()` with `AxolotyError.invalidConfiguration(option: "presence", …)`
before the transport opens. Graceful stop publishes Deadvertise for application
objects first, then typed IO endpoints, then the identity. A transport failure
ends that sequence immediately on every profile.

## Configuring a portable frame bound

`WireCodec(profile:maximumPayloadBytes:)` bounds the complete encoded
envelope. It excludes the route and transport overhead. Selecting a limit
allocates no storage. The reader rejects oversized input before scanning.
The writer uses the smaller of the explicit limit and the supplied buffer
capacity.

Existing readers and processor admission default to 2,048 bytes. As in 1.x,
a direct `WireWriter` or a writer from `WireCodec(profile:)` can use the
entire caller buffer. Raw JSON fragments and CBOR strings retain their
legacy validation limits. To enforce a 2,048-byte limit on the complete
output even with a larger buffer, pass `maximumPayloadBytes: 2_048` to
the codec. The profile-only bare IO check still accepts nonempty bytes
independently of runtime admission.

```swift
let codec = WireCodec(profile: .coaty3JSON, maximumPayloadBytes: 8_192)
var processor = ProtocolProcessor<2>(
    wireCodec: codec,
    maximumPayloadBytes: codec.maximumPayloadBytes
)
```

The processor applies its existing `maximumPayloadBytes` argument to every
nested read. A profile-only codec inherits that argument. An explicit codec
cap can reduce it further. A smaller action sink still rejects the operation
atomically. To read a nested string or array above 2,048 bytes, use
`WireValueReader(_:maximumPayloadBytes:)`. String ordering and `like` in a filter
use at most 512 decoded scalars per operand. Equality and `contains` have no such
limit. See [Object filters](protocol/coaty-core-3.md#object-filters).

Keep the input pinned while using a reader or its fields. The route bound
remains 256 bytes. Object and endpoint storage retain their own limits.

A portable codec setting alone leaves all runtime and transport limits intact.

## Frame capacity by version

Limits below are for the complete encoded frame, including its protocol
envelope but excluding the route and transport packet overhead.

| Composition | 1.2.0 | 1.3.0 to 1.11.1 |
| --- | --- | --- |
| Common runtime and default MQTT or experimental host Zenoh binding | 2,048 bytes | Unchanged |
| Hosted runtime with explicitly configured MQTT or experimental host Zenoh | No hosted opt-in | Up to 8 MiB, with matching runtime and binding limits |
| Frozen `StaticRuntime` | Up to 2,048 bytes | Unchanged |
| Experimental `StaticFramedRuntime` | Not available | Frame capacity up to 8 MiB, local IO values up to the lesser of frame capacity and 2,048 bytes; device qualification is separate |

The 64 MiB hosted reference is used only in internal tests. It is not a public
limit. To run common and hosted runtimes side by side, follow
[namespace isolation](#namespace-isolation).

## Hosted frame admission

By default a runtime carries payloads up to 2,048 bytes. To carry larger
payloads, up to 8 MiB, create a separate runtime with a higher limit and give
its transport the same limit. The
[frame capacity table](#frame-capacity-by-version) lists every limit.

```swift
let limits = try RuntimeHostedLimits(maximumPayloadBytes: 8 * 1024 * 1024)
let capacities = RuntimeCapacities(hosted: limits, base: try RuntimeCapacities())
let builder = try RuntimeBuilder(sourceID: sourceID, namespace: "hosted", capacities: capacities)
let runtime = AxolotyRuntime(definition: try builder.finish(), transport: adapter)
try await runtime.start()
```

The limit replaces the base payload limit and adds
[memory bounds](#memory-held-by-a-hosted-runtime). A buffer can therefore be
full before it reaches its entry count. All other limits stay the same: routes
hold at most 256 bytes, and object storage, typed IO encoding and static storage
keep their own bounds.

A transport declares its limit in `maximumPayloadBytes`. The default is 2,048
bytes. `start()` fails before it opens a connection if the runtime's limit is
larger. The declaration says nothing about a peer, broker or router.

- `MQTTBinding`: set the limit with
  `MQTTBindingConfiguration(maximumPayloadBytes:base:)`, up to 8 MiB. The
  binding refuses larger publications and counts larger received frames in
  `oversizedSamples`.
- Experimental `ZenohBinding`: see the
  [Zenoh configuration guide](transports/zenoh.md).

MQTT 3.1.1 cannot negotiate a packet size, and `mqtt-nio` buffers a complete
packet before the binding can refuse it. Limit the packet size at the broker
too. Keep the common and hosted environments apart, as
[ADR 0017](adr/0017-configurable-payload-limits.md) describes.

### Namespace isolation

Qualified Topology A relies on explicit, immutable namespace selection per
runtime. Use distinct namespaces for the common 2 KiB and hosted 8 MiB
environments; each runtime keeps independent discovery, presence, pending
operations, and transport lifecycle. Profile routes are namespace-scoped on
both carriers:

- MQTT (`coaty/3`): `coaty/3/<namespace>/+/+` and
  `coaty/3/<namespace>/+/+/+`.
- Zenoh (`axoloty/1`): `axoloty/1/<namespace>/*/*` and
  `axoloty/1/<namespace>/*/*/*`.

A constrained receiver that subscribes only to its namespace, including
`DSC/*/*` or legacy `#` interest, does not match foreign-namespace profile
traffic before or after a broker or router restart. A runtime also rejects
inbound frames above its configured protocol maximum with
`.capacityExceeded`; `StaticRuntime<16, 2048>` and
`StaticFramedRuntime<16, 8056, 512>` reject without changing state or actions.
The host runtime applies the same maximum to external IO values. It rejects a
larger value with `.capacityExceeded` and emits a capacity diagnostic.

Exact external IO routes are outside profile namespace matching. Distinct
route names isolate; reusing one exact route name in two namespaces lets
traffic on that route reach both bindings by design. Choose distinct exact
external route names where namespace isolation is required. Shared route
names remain bounded by adapter and runtime receive limits. No new route
grammar, dynamic namespace selection, peer negotiation, or automatic
forwarding is added. See the
[Topology A qualification](performance-budgets.md#common-and-hosted-namespace-isolation-qualification-1124).

### Memory held by a hosted runtime

A hosted runtime holds at most 320 payloads and 128 MiB in each direction. The
unread events of all streams that you register on the builder, and of
`runtime.events()`, can hold another 128 MiB together. All scoped requests and
observations together can hold 32 waiting values and 64 MiB, as
[Hosted scope budget](#scoped-requests-and-observations) explains. These
bounds are fixed. Sixteen 8 MiB payloads fill one direction. A shared payload
counts once, until its last owner in the runtime releases it. Data your
application keeps, transport buffers and encoding scratch are extra. See the
[measurements](performance-budgets.md#hosted-runtime-retention-1090).

- A publication or request that does not fit is refused with
  `.rejected(.capacityExceeded)`.
- Received traffic that does not fit fails a running runtime. During a start or
  reconnect attempt it fails only that attempt. Experimental Zenoh holds received
  messages back until they fit.
- A response above the payload limit is not sent and raises `handlerFailed`.

A stream you do not read holds payloads. When the unread events fill their
budget, streams with `dropOldest` or `coalesceLatest` lose their oldest events
first. If that is not enough, `dropNewest` drops the new event, and `fail` and
`failAfterDrop` fail the runtime. Read every stream you register, or release it.

`runtime.events()` discards events while it has no reader, so get that stream
before you call `start()`. Shutdown discards unread values. Values your
application holds stay valid.

## Static runtime

`AxolotyStaticRuntime.StaticRuntime<capacity, payloadCapacity>` composes one
`ProtocolProcessor`, one `ProtocolSubscriptionRegistry`, one inline owning
action sink, and one fixed IO endpoint registry. `receive`, `send`, `expire`,
`cancel`, and `drain` are synchronous. The sink deep-copies every borrowed
byte, so the caller may return before draining; a borrowed action view is valid
only during the synchronous `drain` call.

`payloadCapacity` is a compile-time value from 0 to 2,048 bytes. This limit
comes from static storage. Coaty imposes no such limit.
The hosted target in [ADR 0017](adr/0017-configurable-payload-limits.md)
leaves the static storage contract unchanged. A static runtime rejects
oversized inbound frames, including external IO frames, with
`.rejected(.capacityExceeded)` without partial state mutation.
The established presets use 2,048 bytes. Smaller
deployments can select, for example, `StaticRuntime<16, 128>` to reduce inline
storage. The former `StaticRuntime<capacity>` spelling migrates to
`StaticRuntime<capacity, 2048>`, and `StaticRuntimeDefinition` is spelled
`StaticRuntimeDefinition<2048>`.

The payload limit does not multiply every semantic scratch structure. Direct
JSON array indexing and decoded predicate comparisons retain their separately
measured 512-element and 512-byte bounds. Oversized values fail with a
structured capacity error instead of expanding the ESP32 stack.

The `ProtocolBufferConfig.Preset` capacity profiles are `tiny = 1`,
`esp32C6Static = 16`, and `hostDefault = 64`. The public type aliases
`StaticRuntimeTiny`, `StaticRuntimeESP32C6`, and `StaticRuntimeHostTest` combine
those capacities with the 2,048-byte payload limit, and `AxolotyStaticRuntime`
aliases `StaticRuntimeESP32C6`. Static handlers are noncapturing thin functions
with caller-owned numeric context handles; no task, actor, Foundation value, or
growable collection is part of the static runtime.

A static withdrawal or presence re-announce can retain one triggering
action and up to two actions per association row. The presets therefore
hold up to 3, 33 and 129 lifecycle actions respectively. An Associate that
the runtime sends for one of its own endpoints needs up to four actions, which
fit from a capacity of 2. `StaticRuntimeTiny` rejects one case with
`capacityExceeded` and changes nothing: moving its actor from one external route
directly to another. Remove the association first, drain, and then send the new
one. The actions share a
single payload arena. The 2,048-byte topic and route arena is supplemented
for lifecycle actions by 256 bytes per row, so distinct maximum-length
routes fit alongside the triggering topic. Ordinary publication limits
and the standalone `InlineOwnedProtocolActionSink` bounds are unchanged.

### Separated frame and IO value capacity

`StaticFramedRuntime<capacity, frameCapacity, ioValueCapacity>` is experimental.
Import it with `@_spi(AxolotyExperimental)`. It is not part of the frozen API
and may change in any release
([ADR 0019](adr/0019-small-payload-limit-api.md)).

It sets two limits: `frameCapacity` for encoded frames, up to 8 MiB, and
`ioValueCapacity` for typed IO endpoint objects and pending values, up to
`min(frameCapacity, 2048)`.

```swift
@_spi(AxolotyExperimental) import AxolotyStaticRuntime

let definition = try StaticFramedRuntimeDefinition<8056, 512>(
    registryID: registryID,
    wireCodec: WireCodec(profile: .coaty3JSON)
)
var runtime = StaticFramedRuntime<16, 8056, 512>(
    definition: definition,
    routeClassifier: ExactProtocolRouteClassifier(externalRoute: "external/io")
)
```

Only the retained-action payload arena scales with `frameCapacity`; protocol
state, subscriptions, route storage, endpoint object snapshots, and pending IO
slots stay bounded by `capacity` and `ioValueCapacity`. Local IO registration
and `publishIoValue` reject values over `ioValueCapacity` atomically with
`capacityExceeded`, while inbound `IOV` deliveries exceeding `ioValueCapacity`
are skipped at the local `StaticIoActor` dispatch boundary. See
[separated static frame/IO layout measurements](performance-budgets.md#separated-static-frame-and-io-storage-1094).

## Borrowed-value lifetime rules

Wire views such as `ByteSlice` and `TopicView` borrow externally owned bytes for
synchronous work. Never retain them, pass them across an actor or task, or
store them in an asynchronous stream. Copy the required bytes into an owned
value before any suspension point; `ByteSlice.ownedBytes()` returns such a
copy. Validate untrusted bytes at the wire
boundary before reading fields.

`BorrowedProtocolAction` is valid only during the synchronous handler or sink
call that receives it. Use its owned conversion when data must outlive that
call.

## Errors and diagnostics

Public runtime boundaries wrap foreign failures in `AxolotyError`. Stable
categories include invalid arguments, invalid configuration, decoding
failures, runtime state failures, transport failures, and caught underlying
errors. `AxolotyError` and the errors of the scoped and typed calls have a
`userFriendlyMessage` for people. Runtime receipts preserve protocol categories
such as malformed frame, malformed payload, capacity exceeded, duplicate,
deadline expired, invalid or mismatched correlation, and unsupported capability.

`RuntimeDiagnostics` provides bounded counters for ingress, dispatch, and
handler saturation, reconnects, expired requests, malformed frames, transport
failures, messages that a lost connection may have lost, and diagnostic-stream drops. It also reports current lifecycle,
presence, request, and capability state without exposing transport handles.

The diagnostics snapshot carries the current typed `lifecycle` transition and
`capabilities` information, so a consumer that connects after startup does not
need replayed stream values. `RuntimeDiagnostic` values carry a monotonic
`sequence`, a runtime `timestampMS`, and an optional typed
`RuntimeObservation`. The stream observation families are `reconnect`,
`admission`, `request`, `presence`, and `transportFailure`. The
`RuntimeObservation` cases `lifecycle` and `capabilities` were never emitted
as stream values and are deprecated since 1.11.0. Read the same state from the
snapshot. Each case owns its values. A request
observation records a correlation and outcome, never the request or response
payload. A presence observation records identities and counts, never object
metadata. The free-form `detail` string is for bounded operational context;
module authors must avoid putting payloads or sensitive metadata in it.

The diagnostic stream is bounded by `RuntimeCapacities.stream` and keeps the
oldest buffered values. When the buffer is full, a new diagnostic is dropped;
`diagnosticsDropped` counts these offers, and `sequence` gaps let a consumer
detect loss. Capturing history, redacting metadata, and presenting
observations belong to the consumer, not to Core. The contract requires no
MCP service, file storage, or `axoloty-debug` dependency.

## Wire and route authority

All family payloads are encoded and decoded through `AxolotyWire` and the
Foundation-free protocol codecs. The binding supplies route classification;
there is no profile-wide route grammar. Canonical outbound Associate omits the
optional external-route flag. Inbound omission is accepted, an explicit flag
must agree with the binding classification, and unrelated routes are ignored.
The exact CoatyJS external fixture is
`external/wire-compat-v1/io-external-1`.

Static bindings pass profile frames to `receive(topic:payload:nowMS:)` and
external IO values to `receive(externalRoute:payload:nowMS:)`. The latter
uses the exact route classifier supplied at construction. Pass your external
route in `init(definition:routeClassifier:)`. The shorter
`StaticFramedRuntime` initializer classifies no route as external; the shorter
`StaticRuntime` initializer recognizes only the CoatyJS fixture above. For multiple
routes, pass the same binding-owned `classifier:` when receiving the
Associate frame and each external value. Supply `maximumTopicLength:` to
lower the default 256-byte external route budget. The processor also checks
the fixed route and payload bounds. Both profile and external values require
the `ioValue` capability. Drain each accepted batch before the
next input. The runtime copies the borrowed route and value and preserves
the receive time for actor dispatch during `drain`.
