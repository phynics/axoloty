# IO endpoints in the static runtime

`StaticRuntime` and `StaticFramedRuntime` have one fixed IO endpoint registry.
The number of endpoints is limited by the runtime's `capacity`. This page
applies to both runtimes.

## Register endpoints

Register typed endpoints with `registerIoSource` and `registerIoActor`. Use
`registerDynamicIoSource` and `registerDynamicIoActor` when the program selects
the JSON or binary representation at registration. Registration needs the
`coaty/3` profile. On `axoloty/1` it throws `unsupportedCapability`.

An actor handler is an enum with the `@StaticIoActor` macro. The handler cannot
capture state; it receives a numeric context that you supply. It runs
synchronously while the caller drains the runtime.

## Associate endpoints

The static runtime has no IO router. A peer selects the routes and sends the
`Associate` messages. An actor can have several sources. It keeps its
association state until the last source detaches.

A program can also send an `Associate` for its own endpoint with
`send(.associate(...))`. It has the same effect as one from a peer. `drain` gives
the message, the association change, and the external route to subscribe to or
leave. Handlers for `.capability(.associate)` run once. The copy that a broker
returns is ignored. See
[Static runtime](./API.md#static-runtime) for the one case that a runtime with a
capacity of 1 rejects.

The transport binding supplies the route classifier. Pass an
`ExactProtocolRouteClassifier` to name one external route. Without a classifier,
`StaticFramedRuntime` accepts no external route, and `StaticRuntime` accepts only
the CoatyJS test route `external/wire-compat-v1/io-external-1`. The runtime
rejects an `Associate` that marks another route as external.

## Publish values

`publishIoValue` limits the update rate. It uses the longer of two intervals: the
interval of the source's publication policy, and the recommended rate of the
association. The policy decides what happens to a value that comes too early:

- `.latest` keeps it until `flushIo(nowMS:)` sends it. A newer value replaces it.
  One call sends the value of one source. Drain the actions and call it again until
  it returns 0.
- `.immediate` and `.throttle` drop it, and the receipt says `throttled`.

A raw `send(.ioValue(...))` has no rate limit. The application must limit it.

## Limits

A topic can have up to `WireBufferConfig.maxTopicLength` bytes. An inbound
payload can have up to `payloadCapacity` bytes, or `frameCapacity` bytes for
`StaticFramedRuntime`. That runtime also limits each IO value to
`ioValueCapacity` bytes. See
[Separated frame and IO value capacity](./API.md#separated-frame-and-io-value-capacity).
