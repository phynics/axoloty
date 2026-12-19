// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
import Axoloty
@testable import AxolotyMQTT
import AxolotyProtocol
import AxolotyWire

/// Coaty route synthesis and route classification owned by the MQTT adapter.
///
/// These moved out of the runtime's transport tests when the adapter became
/// its own target: they exercise MQTTBinding, not the transport port.
@Suite("MQTT binding")
struct MQTTBindingTests {
    @Test("binding keeps every Coaty profile route out of external classification")
    func foreignCoatyProfileIsNotExternal() throws {
        let binding = try MQTTBinding(configuration: .init(host: "localhost", port: 1883))
        let route = Array("coaty/3/other-namespace/IOV/00000000-0000-4000-8000-000000000001".utf8)
        let classification = route.withUnsafeBufferPointer { buffer in
            let slice = ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            return binding.classifyRoute(slice)
        }
        #expect(classification == .unrelated)
    }

    @Test("configuration defaults maximumProfileTopicBytes to WireBufferConfig.maxTopicLength and rejects higher values")
    func configurationProfileTopicBudgetBounds() throws {
        let defaulted = try MQTTBindingConfiguration()
        #expect(defaulted.maximumProfileTopicBytes == WireBufferConfig.maxTopicLength)

        let minValid = try MQTTBindingConfiguration(maximumProfileTopicBytes: 1)
        #expect(minValid.maximumProfileTopicBytes == 1)

        let maxValid = try MQTTBindingConfiguration(maximumProfileTopicBytes: WireBufferConfig.maxTopicLength)
        #expect(maxValid.maximumProfileTopicBytes == WireBufferConfig.maxTopicLength)

        for invalid in [0, -1, WireBufferConfig.maxTopicLength + 1, 512] {
            do {
                _ = try MQTTBindingConfiguration(maximumProfileTopicBytes: invalid)
                Issue.record("expected invalidArgument for maximumProfileTopicBytes=\(invalid)")
            } catch {
                guard case .invalidArgument(argument: "maximumProfileTopicBytes", reason: _) = error else {
                    Issue.record("expected invalidArgument for maximumProfileTopicBytes, got \(error)")
                    return
                }
            }
        }
    }

    @Test("oversized coaty/3 topic is counted in oversizedSamples and not passed to the runtime")
    func oversizedCoaty3TopicRecordedAndNotAdmitted() async throws {
        let delegate = RuntimeMQTTDelegate()
        let client = FakeMQTTClient(delegate: delegate, connectsImmediately: true)
        let configuration = try MQTTBindingConfiguration(connectionTimeoutMS: 100)
        let binding = MQTTBinding(configuration: configuration, client: client, delegate: delegate)
        let counters = RuntimeTransportDiagnostics()
        let recorder = FrameRecorder()
        await binding.setDiagnostics(counters)

        try await binding.start(receive: { recorder.append($0) }, lastWill: nil)
        try await binding.activateProfileInterest(namespace: "node")

        let prefix = "coaty/3/node/ADV:com.example."
        let suffix = "/00000000-0000-4000-8000-000000000001"
        let paddingCount = 300 - prefix.utf8.count - suffix.utf8.count
        let oversizedTopic = prefix + String(repeating: "a", count: paddingCount) + suffix
        #expect(oversizedTopic.utf8.count == 300)

        client.emit(topic: oversizedTopic, payload: Array("{\"object\":{}}".utf8))

        #expect(recorder.snapshot().isEmpty)
        let snapshot = counters.snapshot()
        #expect(snapshot.oversizedSamples == 1)
        #expect(snapshot.receivedFrames == 0)
        #expect(snapshot.receiveDrops == 0)

        await binding.stop()
    }
}
