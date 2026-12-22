// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyTestBroker
import AxolotyWire
@testable import HostRuntimeExample
import Testing

struct SensorExampleTests {
    @Test func roundTripWithTwoProviders() async {
        let broker = TestMQTTBroker()
        do {
            let port = try broker.start()
            defer { broker.stop() }
            try await SensorExample.run(port: UInt16(port))
            let frames = broker.publishedFrames()
            #expect(!frames.isEmpty)
            #expect(frames.allSatisfy { $0.payload.count <= WireBufferConfig.maxPayloadSize })
        } catch {
            Issue.record("MQTT example failed with \(error)")
        }
    }
}
