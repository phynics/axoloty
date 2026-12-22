# Getting Started

Add Axoloty to a Swift Package Manager project, build an immutable runtime
definition, and connect it to an MQTT broker.

## Add the package dependency

Add the package dependency and link these products:

```swift
dependencies: [
    .package(url: "https://github.com/phynics/axoloty", from: "1.2.0"),
]

.target(
    name: "MyApp",
    dependencies: [
        .product(name: "Axoloty", package: "axoloty"),
        // The MQTT transport. Depend on it only where you construct one:
        // Axoloty itself resolves no MQTT or NIO dependency.
        .product(name: "AxolotyMQTT", package: "axoloty"),
        // UUID16 and the wire readers and writers.
        .product(name: "AxolotyWire", package: "axoloty"),
    ]
)
```

On Apple platforms, also set `platforms: [.macOS("26.0"), .iOS("26.0")]` in your
package.

## Define and start a runtime

This program connects to a broker on the same machine and prints every other
agent that joins the namespace. Run it twice to see the second agent.

```swift
import Axoloty
import AxolotyMQTT
import AxolotyWire
import Foundation

let identity = try RuntimeIdentity(id: UUID16(bytes: UUID().uuid), name: "my-agent")
let runtime = AxolotyRuntime(
    definition: try RuntimeBuilder(identity: identity, namespace: "my-app").finish(),
    transport: try MQTTBinding(configuration: .init(host: "127.0.0.1", port: 1883))
)

try await runtime.withRunning { runtime in
    print("Connected. Waiting for other agents.")
    try await runtime.observe(.family(.advertise), from: .peers, overflow: .lossy(capacity: 64)) { events in
        for await event in events {
            print("New agent:", String(decoding: event.value, as: UTF8.self))
        }
    }
}
```

The ``RuntimeBuilder`` is mutable only before ``RuntimeBuilder/finish()``. Every
agent needs its own ID, unique within the namespace. To use a fixed ID, call
`UUID16(parsing:)` with a UUID string. It returns `nil` for invalid text.

``AxolotyRuntime/withRunning(reconnect:_:)`` starts the runtime, runs the body
and closes the runtime on every exit. It reconnects after a lost connection. A
first connection that fails is thrown. If you call ``AxolotyRuntime/start()`` or
``AxolotyRuntime/run()`` instead, your code must call
``AxolotyRuntime/reconnect()`` after a loss.

A runtime is single-use. After a stop or a failure, create a new one.

## Observe events

The `observe` methods of ``AxolotyRuntime`` read events for as long as their
closure runs. You can also register a stream in the definition: keep the
stream that ``RuntimeBuilder/events(matching:buffering:)`` returns and read it
from a task you control.

An event has an owned `value` with the encoded payload, and a
``RuntimeEventContext`` with the source, correlation, namespace, route
classification and receipt time. To receive Swift values instead of bytes, pass
a ``RuntimeObjectContract`` or a ``RuntimeChannelContract``.

## Send requests

``AxolotyRuntime/first(_:accepting:deadline:isolation:)`` returns the first reply
you accept. ``AxolotyRuntime/collect(_:limit:accepting:deadline:isolation:)``
returns several. Both take a ``RuntimeScopedRequest``, which you make from encoded
bytes or from a ``RuntimeCallContract``. A Call reaches every provider of the
operation, so filter the replies if you have more than one.

## Queue limits

Each queue of a runtime holds at most 64 entries. If more than 64 received
messages wait while the runtime is running, the runtime fails with
`capacityExceeded` and cannot be used again. A large fleet that answers one
Discover at the same moment can cause this. Ask for one object, or divide the
fleet into namespaces.

## Static execution

Embedded applications use `AxolotyStaticRuntime` with a fixed capacity and a
caller-drained owning action sink. Firmware owns only transport, clock,
persistence, and device callbacks; protocol transitions remain in
`AxolotyProtocol`.

## Next steps

Read the project README for build and verification instructions. Register typed
IO endpoints with the `ioSource` and `ioActor` methods of ``RuntimeBuilder``. The
optional experimental product `AxolotyIoRouting` adds automatic association.
`AxolotySensorThingsModel` and `AxolotySensorThings` add the SensorThings APIs.

SensorThings sources and fixed-Sensor observations are installed together with
one `RuntimeBuilder.sensorThings(limits:_:)` transaction. The
transaction is bounded and atomic; direct observation uses only its configured
Channel and never performs metadata discovery.

Thing-driven observation is a separate configuration:
`observations(forSensorsOf:matching:buffering:)`. It discovers one exact Thing,
queries Sensors with that Thing as `parentObjectId`, and returns a bounded
catalogue-change stream plus an observation stream. Delivery uses the default
Sensor-ID Channel only after the Thing and Sensor snapshots are both present.
