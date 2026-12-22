// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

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
