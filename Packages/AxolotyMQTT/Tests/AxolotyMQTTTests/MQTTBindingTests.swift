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

    @Test("configuration defaults maximumProfileTopicBytes to WireBufferConfig.maxTopicLength and caps higher values")
    func configurationProfileTopicBudgetBounds() throws {
        let defaulted = try MQTTBindingConfiguration()
        #expect(defaulted.maximumProfileTopicBytes == WireBufferConfig.maxTopicLength)

        let minValid = try MQTTBindingConfiguration(maximumProfileTopicBytes: 1)
        #expect(minValid.maximumProfileTopicBytes == 1)

        let maxValid = try MQTTBindingConfiguration(maximumProfileTopicBytes: WireBufferConfig.maxTopicLength)
        #expect(maxValid.maximumProfileTopicBytes == WireBufferConfig.maxTopicLength)

        for capped in [WireBufferConfig.maxTopicLength + 1, 512, 65_536] {
            let configuration = try MQTTBindingConfiguration(maximumProfileTopicBytes: capped)
            #expect(configuration.maximumProfileTopicBytes == WireBufferConfig.maxTopicLength)
        }

        for invalid in [0, -1, 65_537] {
            do {
                _ = try MQTTBindingConfiguration(maximumProfileTopicBytes: invalid)
                Issue.record("expected invalidArgument for maximumProfileTopicBytes=\(invalid)")
            } catch {
                guard case AxolotyError.invalidArgument(argument: "maximumProfileTopicBytes", reason: _) = error else {
                    Issue.record("expected invalidArgument for maximumProfileTopicBytes, got \(error)")
                    return
                }
            }
        }
    }

    @Test("configuration defaults maximumPayloadBytes to WireBufferConfig.maxPayloadSize and bounds hosted values to 8 MiB")
    func configurationPayloadBudgetBounds() throws {
        let defaulted = try MQTTBindingConfiguration()
        #expect(defaulted.maximumPayloadBytes == WireBufferConfig.maxPayloadSize)

        let defaultBinding = try MQTTBinding(configuration: defaulted)
        #expect(defaultBinding.maximumPayloadBytes == WireBufferConfig.maxPayloadSize)
        #expect((defaultBinding as any AxolotyRuntimeTransport).maximumPayloadBytes == WireBufferConfig.maxPayloadSize)

        let base = try MQTTBindingConfiguration(
            host: "broker.example",
            port: 1884,
            usesTLS: true,
            username: "user",
            password: "secret",
            connectionTimeoutMS: 5_000,
            operationTimeoutMS: 4_000,
            maximumProfileTopicBytes: 128,
            maximumExternalRoutes: 16
        )
        let eightMiB = 8 * 1024 * 1024
        for valid in [1, 2_048, 2_049, eightMiB] {
            let configured = try MQTTBindingConfiguration(maximumPayloadBytes: valid, base: base)
            #expect(configured.maximumPayloadBytes == valid)
            #expect(configured.host == base.host)
            #expect(configured.port == base.port)
            #expect(configured.usesTLS == base.usesTLS)
            #expect(configured.username == base.username)
            #expect(configured.password == base.password)
            #expect(configured.connectionTimeoutMS == base.connectionTimeoutMS)
            #expect(configured.operationTimeoutMS == base.operationTimeoutMS)
            #expect(configured.maximumProfileTopicBytes == base.maximumProfileTopicBytes)
            #expect(configured.maximumExternalRoutes == base.maximumExternalRoutes)
        }

        for invalid in [0, -1, eightMiB + 1, 64 * 1024 * 1024, Int.max] {
            do {
                _ = try MQTTBindingConfiguration(maximumPayloadBytes: invalid, base: base)
                Issue.record("expected invalidArgument for maximumPayloadBytes=\(invalid)")
            } catch {
                guard case .invalidArgument(argument: "maximumPayloadBytes", reason: _) = error else {
                    Issue.record("expected invalidArgument for maximumPayloadBytes, got \(error)")
                    return
                }
            }
        }
    }

    @Test("AxolotyRuntime rejects payload capacity mismatch with MQTTBinding before startup")
    func runtimeRejectsPayloadMismatchBeforeStart() async throws {
        let hostedLimits = try RuntimeHostedLimits(maximumPayloadBytes: 4_096)
        let hostedCapacities = RuntimeCapacities(hosted: hostedLimits, base: try RuntimeCapacities())
        let hostedDefinition = try RuntimeBuilder(
            sourceID: .zero,
            namespace: "node",
            capacities: hostedCapacities
        ).finish()

        let defaultDelegate = RuntimeMQTTDelegate()
        let defaultClient = FakeMQTTClient(delegate: defaultDelegate, connectsImmediately: true)
        let defaultBinding = MQTTBinding(
            configuration: try MQTTBindingConfiguration(),
            client: defaultClient,
            delegate: defaultDelegate
        )
        let mismatchedHostedRuntime = AxolotyRuntime(definition: hostedDefinition, transport: defaultBinding)
        defer { Task { await mismatchedHostedRuntime.close() } }
        do {
            try await mismatchedHostedRuntime.start()
            Issue.record("expected invalidConfiguration before starting transport")
        } catch let error as AxolotyError {
            guard case .invalidConfiguration(option: "protocolMaximumPayloadBytes", reason: _) = error else {
                Issue.record("expected invalidConfiguration for protocolMaximumPayloadBytes, got \(error)")
                return
            }
        }
        #expect(defaultClient.connectCount() == 0)

        let narrowDelegate = RuntimeMQTTDelegate()
        let narrowClient = FakeMQTTClient(delegate: narrowDelegate, connectsImmediately: true)
        let narrowConfig = try MQTTBindingConfiguration(
            maximumPayloadBytes: 1_024,
            base: try MQTTBindingConfiguration()
        )
        let narrowBinding = MQTTBinding(configuration: narrowConfig, client: narrowClient, delegate: narrowDelegate)
        let commonDefinition = try RuntimeBuilder(sourceID: .zero, namespace: "node").finish()
        let mismatchedNarrowRuntime = AxolotyRuntime(definition: commonDefinition, transport: narrowBinding)
        defer { Task { await mismatchedNarrowRuntime.close() } }
        do {
            try await mismatchedNarrowRuntime.start()
            Issue.record("expected invalidConfiguration when binding ceiling is below common limit")
        } catch let error as AxolotyError {
            guard case .invalidConfiguration(option: "protocolMaximumPayloadBytes", reason: _) = error else {
                Issue.record("expected invalidConfiguration for protocolMaximumPayloadBytes, got \(error)")
                return
            }
        }
        #expect(narrowClient.connectCount() == 0)

        let matchingDelegate = RuntimeMQTTDelegate()
        let matchingClient = FakeMQTTClient(delegate: matchingDelegate, connectsImmediately: true)
        let matchingConfig = try MQTTBindingConfiguration(
            maximumPayloadBytes: 4_096,
            base: try MQTTBindingConfiguration()
        )
        let matchingBinding = MQTTBinding(configuration: matchingConfig, client: matchingClient, delegate: matchingDelegate)
        let matchingRuntime = AxolotyRuntime(definition: hostedDefinition, transport: matchingBinding)
        try await matchingRuntime.start()
        #expect(matchingClient.connectCount() == 1)
        await matchingRuntime.close()
    }

    @Test("MQTTBinding enforces maximumPayloadBytes on publish and lastWill without partial mutation")
    func outboundAndLastWillPayloadLimitsEnforced() async throws {
        let delegate = RuntimeMQTTDelegate()
        let client = FakeMQTTClient(delegate: delegate, connectsImmediately: true)
        let configuration = try MQTTBindingConfiguration(
            maximumPayloadBytes: 64,
            base: try MQTTBindingConfiguration(connectionTimeoutMS: 100)
        )
        let binding = MQTTBinding(configuration: configuration, client: client, delegate: delegate)
        let counters = RuntimeTransportDiagnostics()
        await binding.setDiagnostics(counters)

        let oversizedWill = try RuntimeTransportLastWill(
            topic: "coaty/3/node/DAD/00000000-0000-4000-8000-000000000001",
            payload: [UInt8](repeating: 0x61, count: 65)
        )
        do {
            try await binding.start(receive: { _ in }, lastWill: oversizedWill)
            Issue.record("expected invalidArgument for oversized lastWill")
        } catch {
            guard case .invalidArgument(argument: "payload", reason: _) = error else {
                Issue.record("expected invalidArgument for payload, got \(error)")
                return
            }
        }
        #expect(client.connectCount() == 0)

        let exactWill = try RuntimeTransportLastWill(
            topic: "coaty/3/node/DAD/00000000-0000-4000-8000-000000000001",
            payload: [UInt8](repeating: 0x61, count: 64)
        )
        try await binding.start(receive: { _ in }, lastWill: exactWill)
        #expect(client.connectCount() == 1)

        let exactMessage = try RuntimeOutboundMessage(
            route: "coaty/3/node/IOV/00000000-0000-4000-8000-000000000001",
            payload: [UInt8](repeating: 0x62, count: 64)
        )
        try await binding.perform(.publish(exactMessage))
        #expect(client.publishedMessages() == [exactMessage])
        #expect(counters.snapshot().publishedFrames == 1)

        let oversizedMessage = try RuntimeOutboundMessage(
            route: "coaty/3/node/IOV/00000000-0000-4000-8000-000000000001",
            payload: [UInt8](repeating: 0x63, count: 65)
        )
        do {
            try await binding.perform(.publish(oversizedMessage))
            Issue.record("expected invalidArgument for oversized publish payload")
        } catch {
            guard case .invalidArgument(argument: "payload", reason: _) = error else {
                Issue.record("expected invalidArgument for payload, got \(error)")
                return
            }
        }
        #expect(client.publishedMessages() == [exactMessage])
        #expect(counters.snapshot().publishedFrames == 1)

        await binding.stop()
    }

    @Test("MQTTBinding rejects oversized inbound payloads on profile and external routes and updates oversizedSamples")
    func inboundPayloadLimitsEnforced() async throws {
        let delegate = RuntimeMQTTDelegate()
        let client = FakeMQTTClient(delegate: delegate, connectsImmediately: true)
        let configuration = try MQTTBindingConfiguration(
            maximumPayloadBytes: 64,
            base: try MQTTBindingConfiguration(connectionTimeoutMS: 100)
        )
        let binding = MQTTBinding(configuration: configuration, client: client, delegate: delegate)
        let counters = RuntimeTransportDiagnostics()
        let recorder = FrameRecorder()
        await binding.setDiagnostics(counters)

        try await binding.start(receive: { recorder.append($0) }, lastWill: nil)
        try await binding.activateProfileInterest(namespace: "node")
        let externalTopic = "external/sensor/reading"
        try await binding.perform(.externalRouteActivated(
            try OwnedExternalRouteTransition(sourceID: .zero, actorID: .zero, route: Array(externalTopic.utf8))
        ))

        let profileTopic = "coaty/3/node/IOV/00000000-0000-4000-8000-000000000001"
        let exactPayload = [UInt8](repeating: 0x41, count: 64)
        let oversizedPayload = [UInt8](repeating: 0x42, count: 65)

        client.emit(topic: profileTopic, payload: exactPayload)
        client.emit(topic: externalTopic, payload: exactPayload)
        #expect(recorder.snapshot().count == 2)

        client.emit(topic: profileTopic, payload: oversizedPayload)
        client.emit(topic: externalTopic, payload: oversizedPayload)
        delegate.runtimeMQTTClientDidReceiveOversized(topic: profileTopic, payloadByteCount: 65)
        delegate.runtimeMQTTClientDidReceiveOversized(topic: externalTopic, payloadByteCount: 65)
        delegate.runtimeMQTTClientDidReceiveOversized(topic: "unsubscribed/route", payloadByteCount: 65)

        #expect(recorder.snapshot().count == 2)
        let snapshot = counters.snapshot()
        #expect(snapshot.receivedFrames == 2)
        #expect(snapshot.oversizedSamples == 4)
        #expect(snapshot.receiveDrops == 1)

        await binding.stop()
        delegate.runtimeMQTTClientDidReceiveOversized(topic: profileTopic, payloadByteCount: 65)
        #expect(counters.snapshot().oversizedSamples == 4)
        #expect(counters.snapshot().receiveDrops == 1)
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
