// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyProtocol
import AxolotyWire
import AxolotyTransportContractTestSupport
import Foundation
import Testing
@testable import AxolotyMQTT

@Suite("MQTT binding adapter seam")
struct MQTTBindingAdapterSeamTests {
    @Test("identity last will is passed to the MQTT adapter and omitted without one")
    func lifecycleLastWill() async throws {
        let will = try RuntimeTransportLastWill(
            topic: "coaty/3/node/DAD/11111111-2222-4333-8444-555555555555",
            payload: Array("{\"objectIds\":[\"11111111-2222-4333-8444-555555555555\"]}".utf8)
        )

        let delegate = RuntimeMQTTDelegate()
        let client = FakeMQTTClient(delegate: delegate, connectsImmediately: true)
        let binding = try makeBinding(client: client, delegate: delegate)
        #expect(binding.capabilities.contains(.lastWill))
        try await binding.start(receive: { _ in }, lastWill: will)
        #expect(client.lastWill() == will)
        await binding.stop()

        let noWillDelegate = RuntimeMQTTDelegate()
        let noWillClient = FakeMQTTClient(delegate: noWillDelegate, connectsImmediately: true)
        let noWillBinding = try makeBinding(client: noWillClient, delegate: noWillDelegate)
        try await noWillBinding.start(receive: { _ in }, lastWill: nil)
        #expect(noWillClient.lastWill() == nil)
        await noWillBinding.stop()
    }

    @Test("start and stop own the adapter lifecycle")
    func startAndStop() async throws {
        let delegate = RuntimeMQTTDelegate()
        let client = FakeMQTTClient(delegate: delegate, connectsImmediately: true)
        let binding = try makeBinding(client: client, delegate: delegate)

        let recorder = FrameRecorder()
        try await binding.start(receive: { recorder.append($0) }, lastWill: nil)
        #expect(client.connectCount() == 1)
        await binding.stop()
        #expect(client.disconnectCount() == 1)

        // Stop releases callback admission. A late callback from the old
        // connection must not reach the application.
        client.emit(topic: "late", payload: [UInt8(1)])
        #expect(recorder.snapshot().isEmpty)
    }

    @Test("MQTTBinding satisfies the shared runtime transport contract")
    func sharedTransportContract() async throws {
        let delegate = RuntimeMQTTDelegate()
        let client = FakeMQTTClient(delegate: delegate, connectsImmediately: true)
        let binding = try makeBinding(client: client, delegate: delegate)
        try await runRuntimeTransportContract(using: MQTTContractFixture(binding: binding, client: client))
    }

    @Test("callbacks copy payloads and admit only active profile or subscribed external routes")
    func callbackCopyingAndFiltering() async throws {
        let delegate = RuntimeMQTTDelegate()
        let client = FakeMQTTClient(delegate: delegate, connectsImmediately: true)
        let binding = try makeBinding(client: client, delegate: delegate)
        let recorder = FrameRecorder()

        try await binding.start(receive: { recorder.append($0) }, lastWill: nil)
        try await binding.activateProfileInterest(namespace: "node")
        let profile = "coaty/3/node/IOV/00000000-0000-4000-8000-000000000001"
        var payload: [UInt8] = [1, 2, 3]
        client.emit(topic: profile, payload: payload)
        payload[0] = 9
        client.emit(topic: "outside/topic", payload: [UInt8(4)])
        let profileFrames = recorder.snapshot()
        #expect(profileFrames.count == 1)
        if case let .profile(route, copiedPayload, _) = profileFrames[0] {
            #expect(route == profile)
            #expect(copiedPayload == [1, 2, 3])
        } else {
            Issue.record("expected an admitted profile frame")
        }

        try await binding.perform(.externalRouteActivated(transition("outside/topic")))
        client.emit(topic: "outside/topic", payload: [UInt8(5), UInt8(6)])
        let frames = recorder.snapshot()
        #expect(frames.count == 2)
        if case let .externalIo(route, copiedPayload, _) = frames.last {
            #expect(route == "outside/topic")
            #expect(copiedPayload == [5, 6])
        } else {
            Issue.record("expected an admitted external route frame")
        }
    }

    @Test("reports bounded transport counters for admitted, dropped, and published frames")
    func reportsTransportCounters() async throws {
        let delegate = RuntimeMQTTDelegate()
        let client = FakeMQTTClient(delegate: delegate, connectsImmediately: true)
        let binding = try makeBinding(client: client, delegate: delegate)
        let counters = RuntimeTransportDiagnostics()
        await binding.setDiagnostics(counters)
        await binding.setFailureHandler { _ in }
        try await binding.start(receive: { _ in }, lastWill: nil)
        try await binding.activateProfileInterest(namespace: "node")

        client.emit(topic: "outside/topic", payload: [1])
        client.emit(topic: "coaty/3/node/IOV/00000000-0000-4000-8000-000000000001", payload: [2])
        try await binding.perform(.publish(RuntimeOutboundMessage(route: "out", payload: [3])))
        let external = try transition("outside/topic")
        try await binding.perform(.externalRouteActivated(external))
        client.emit(topic: "outside/topic", payload: [4])

        let active = counters.snapshot()
        #expect(active.sessionOpens == 1)
        #expect(active.sessionFailures == 0)
        #expect(active.reconnects == 0)
        #expect(active.receivedFrames == 2)
        #expect(active.publishedFrames == 1)
        #expect(active.receiveDrops == 1)
        #expect(active.oversizedSamples == 0)
        #expect(active.activeExternalSubscriptions == 1)

        client.emitFailure(FakeError.connection)
        #expect(counters.snapshot().sessionFailures == 1)
        try await binding.perform(.externalRouteDeactivated(external))
        #expect(counters.snapshot().activeExternalSubscriptions == 0)
        await binding.stop()
        client.emitFailure(FakeError.connection)
        #expect(counters.snapshot().sessionFailures == 1)

        try await binding.start(receive: { _ in }, lastWill: nil)
        #expect(counters.snapshot().sessionOpens == 2)
        #expect(counters.snapshot().reconnects == 1)
        client.emitFailure(FakeError.connection)
        #expect(counters.snapshot().sessionFailures == 2)
        await binding.stop()
    }

    @Test("publish, subscribe, and unsubscribe failures map to network errors")
    func operationFailuresMapToNetworkErrors() async throws {
        let delegate = RuntimeMQTTDelegate()
        let client = FakeMQTTClient(delegate: delegate, connectsImmediately: true)
        let binding = try makeBinding(client: client, delegate: delegate)
        try await binding.start(receive: { _ in }, lastWill: nil)

        client.setPublishError(.publish)
        await expectNetwork {
            try await binding.perform(.publish(RuntimeOutboundMessage(route: "route", payload: [1])))
        }

        client.setSubscribeError(.subscribe)
        await expectNetwork {
            try await binding.activateProfileInterest(namespace: "node")
        }

        // Activate one route successfully so deactivateProfileInterest exercises
        // the unsubscribe path and its first-error preservation.
        client.setSubscribeError(nil)
        try await binding.perform(.externalRouteActivated(transition("external")))
        client.setUnsubscribeError(.unsubscribe)
        await expectNetwork {
            try await binding.deactivateProfileInterest(namespace: "node")
        }
    }

    @Test("external route references subscribe once and rollback a failed activation")
    func externalRouteReferencesAndRollback() async throws {
        let delegate = RuntimeMQTTDelegate()
        let client = FakeMQTTClient(delegate: delegate, connectsImmediately: true)
        let binding = try makeBinding(client: client, delegate: delegate)
        try await binding.start(receive: { _ in }, lastWill: nil)

        let route = try transition("external")
        try await binding.perform(.externalRouteActivated(route))
        try await binding.perform(.externalRouteActivated(route))
        #expect(client.subscribeTopics().filter { $0 == "external" }.count == 1)
        try await binding.perform(.externalRouteDeactivated(route))
        #expect(client.unsubscribeTopics().filter { $0 == "external" }.isEmpty)
        try await binding.perform(.externalRouteDeactivated(route))
        #expect(client.unsubscribeTopics().filter { $0 == "external" }.count == 1)

        client.setSubscribeError(.subscribe)
        await expectNetwork {
            try await binding.perform(.externalRouteActivated(transition("rollback")))
        }
        client.setSubscribeError(nil)
        try await binding.perform(.externalRouteActivated(transition("rollback")))
        #expect(client.subscribeTopics().filter { $0 == "rollback" }.count == 2)
    }

    @Test("MQTT retains its external-route exclusions before subscribing")
    func mqttRejectsCarrierSpecificExternalRoutes() async throws {
        let delegate = RuntimeMQTTDelegate()
        let client = FakeMQTTClient(delegate: delegate, connectsImmediately: true)
        let binding = try makeBinding(client: client, delegate: delegate)
        try await binding.start(receive: { _ in }, lastWill: nil)

        // The portable route admits MQTT wildcards; MQTT must reject them.
        for route in ["wild/+", "wild/#"] {
            _ = try ExternalIoRoute(route)
        }
        for route in ["wild/+", "wild/#", "quoted/\"topic", #"backslash/\topic"#] {
            await expectInvalidRoute {
                try await binding.perform(.externalRouteActivated(transition(route)))
            }
        }

        #expect(client.subscribeTopics().isEmpty)
        await binding.stop()
    }

    @Test("classification and activation use one external-route rule", arguments: [
        ("plant/line-7/temperature", true),
        ("$aws/things/pump", true),
        ("wild/+", false), ("wild/#", false),
        ("quoted\"topic", false), (#"back\slash"#, false),
        ("control\u{1}", false), ("delete\u{7F}", false), ("c1\u{85}", false), ("noncharacter\u{FFFF}", false),
        ("/leading", false), ("trailing/", false), ("double//slash", false),
        ("$share/group/topic", false),
        ("\u{FEFF}" + String(repeating: "r", count: 253), true),
        ("\u{FEFF}" + String(repeating: "r", count: 254), false),
        ("coaty/3/other/IOV/00000000-0000-4000-8000-000000000001", false),
    ])
    func oneExternalRouteRule(route: String, isUsable: Bool) async throws {
        let delegate = RuntimeMQTTDelegate()
        let client = FakeMQTTClient(delegate: delegate, connectsImmediately: true)
        let binding = try makeBinding(client: client, delegate: delegate)
        try await binding.start(receive: { _ in }, lastWill: nil)

        let classification = Array(route.utf8).withUnsafeBufferPointer {
            binding.classifyRoute(ByteSlice(bytes: $0.baseAddress!, length: $0.count))
        }
        #expect(classification == (isUsable ? .external : .unrelated))
        if isUsable {
            try await binding.perform(.externalRouteActivated(transition(route)))
        } else {
            #expect(client.subscribeTopics().isEmpty)
            // The transition itself rejects a route longer than 256 bytes.
            guard let transition = try? transition(route) else { return await binding.stop() }
            await expectInvalidRoute { try await binding.perform(.externalRouteActivated(transition)) }
        }
        #expect(client.subscribeTopics() == (isUsable ? [route] : []))
        await binding.stop()
    }

    @Test("a refused external subscription fails the activation and frees its table slot")
    func refusedExternalSubscription() async throws {
        let delegate = RuntimeMQTTDelegate()
        let client = FakeMQTTClient(delegate: delegate, connectsImmediately: true)
        let binding = try makeBinding(client: client, delegate: delegate)
        try await binding.start(receive: { _ in }, lastWill: nil)

        client.setGrantsSubscriptions(false)
        do {
            try await binding.perform(.externalRouteActivated(transition("denied/route")))
            Issue.record("expected the activation to fail")
        } catch {
            guard case .runtime(code: .subscriptionFailed, reason: let reason) = error as? AxolotyError else {
                Issue.record("expected subscriptionFailed, got \(error)")
                return
            }
            #expect(reason.contains("denied/route"))
        }
        client.setGrantsSubscriptions(true)
        try await binding.perform(.externalRouteActivated(transition("denied/route")))
        #expect(client.subscribeTopics() == ["denied/route", "denied/route"])
        await binding.stop()
    }

    @Test("a route whose subscription failed is unsubscribed while the broker answers", arguments: [true, false])
    func failedSubscriptionLeavesNoBrokerSubscription(answersPings: Bool) async throws {
        let delegate = RuntimeMQTTDelegate()
        let client = FakeMQTTClient(delegate: delegate, connectsImmediately: true)
        client.setAnswersPings(answersPings)
        let binding = try makeBinding(client: client, delegate: delegate)
        try await binding.start(receive: { _ in }, lastWill: nil)

        client.setSubscribeError(.subscribe)
        await expectNetwork { try await binding.perform(.externalRouteActivated(transition("plant/a"))) }
        #expect(client.unsubscribeTopics() == (answersPings ? ["plant/a"] : []))
        await binding.stop()
    }

    @Test("a route is subscribed again after its unsubscription failed")
    func failedUnsubscriptionDropsTheRoute() async throws {
        let delegate = RuntimeMQTTDelegate()
        let client = FakeMQTTClient(delegate: delegate, connectsImmediately: true)
        let binding = try makeBinding(client: client, delegate: delegate)
        let recorder = FrameRecorder()
        try await binding.start(receive: { recorder.append($0) }, lastWill: nil)
        try await binding.perform(.externalRouteActivated(transition("plant/a")))

        client.setUnsubscribeError(.unsubscribe)
        await expectNetwork { try await binding.perform(.externalRouteDeactivated(transition("plant/a"))) }
        client.emit(topic: "plant/a", payload: [1])
        #expect(recorder.snapshot().isEmpty)

        try await binding.perform(.externalRouteActivated(transition("plant/a")))
        #expect(client.subscribeTopics() == ["plant/a", "plant/a"])
        client.emit(topic: "plant/a", payload: [1])
        #expect(recorder.snapshot().count == 1)
        await binding.stop()
    }

    @Test("a completion from an old transport epoch cannot resurrect an external route")
    func staleEpochDoesNotResurrectRoute() async throws {
        let delegate = RuntimeMQTTDelegate()
        let client = FakeMQTTClient(delegate: delegate, connectsImmediately: true)
        let binding = try makeBinding(client: client, delegate: delegate)
        try await binding.start(receive: { _ in }, lastWill: nil)
        client.blockNextSubscribe()
        let pending = Task {
            try await binding.perform(.externalRouteActivated(transition("stale")))
        }
        await client.waitForBlockedSubscribe()
        try await binding.deactivateProfileInterest(namespace: "node")
        client.releaseBlockedSubscribe()
        try await pending.value

        // The stale completion was ignored. A new activation must issue a new
        // subscription instead of treating the old record as subscribed.
        try await binding.perform(.externalRouteActivated(transition("stale")))
        #expect(client.subscribeTopics().filter { $0 == "stale" }.count == 2)
    }

    @Test("start timeout maps to brokerUnavailable and failure callback preserves transport errors")
    func timeoutAndFailureMapping() async throws {
        let timeoutDelegate = RuntimeMQTTDelegate()
        let timeoutClient = FakeMQTTClient(delegate: timeoutDelegate, connectsImmediately: false)
        let timeoutBinding = try makeBinding(
            client: timeoutClient,
            delegate: timeoutDelegate,
            connectionTimeoutMS: 1
        )
        do {
            try await timeoutBinding.start(receive: { _ in }, lastWill: nil)
            Issue.record("expected start timeout")
        } catch let error {
            guard case let .runtime(code, _) = error else {
                Issue.record("expected runtime timeout, got \(error)")
                return
            }
            #expect(code == .brokerUnavailable)
        }

        let delegate = RuntimeMQTTDelegate()
        let client = FakeMQTTClient(delegate: delegate, connectsImmediately: true)
        let binding = try makeBinding(client: client, delegate: delegate)
        let failure = ErrorRecorder()
        await binding.setFailureHandler { failure.record($0) }
        try await binding.start(receive: { _ in }, lastWill: nil)
        client.emitFailure(FakeError.connection)
        let transportFailure = failure.value() as? RuntimeTransportFailure
        #expect(transportFailure?.code == .brokerUnavailable)
        #expect(transportFailure?.detail.isEmpty == false)
    }

    private func makeBinding(
        client: FakeMQTTClient,
        delegate: RuntimeMQTTDelegate,
        connectionTimeoutMS: UInt32 = 100
    ) throws -> MQTTBinding {
        let configuration = try MQTTBindingConfiguration(connectionTimeoutMS: connectionTimeoutMS)
        return MQTTBinding(configuration: configuration, client: client, delegate: delegate)
    }

    private func transition(_ route: String) throws(ProtocolError) -> OwnedExternalRouteTransition {
        try OwnedExternalRouteTransition(sourceID: .zero, actorID: .zero, route: Array(route.utf8))
    }

    private func expectNetwork(
        _ operation: () async throws -> Void,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        do {
            try await operation()
            Issue.record("expected network failure", sourceLocation: sourceLocation)
        } catch let error as AxolotyError {
            guard case .network = error else {
                Issue.record("expected network error, got \(error)", sourceLocation: sourceLocation)
                return
            }
        } catch {
            Issue.record("expected AxolotyError.network, got \(error)", sourceLocation: sourceLocation)
        }
    }

    private func expectInvalidRoute(
        _ operation: () async throws -> Void,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        do {
            try await operation()
            Issue.record("expected route validation failure", sourceLocation: sourceLocation)
        } catch let error as AxolotyError {
            guard case .invalidArgument(argument: "route", reason: _) = error else {
                Issue.record("expected route invalidArgument, got \(error)", sourceLocation: sourceLocation)
                return
            }
        } catch {
            Issue.record("expected AxolotyError.invalidArgument, got \(error)", sourceLocation: sourceLocation)
        }
    }
}

enum FakeError: Error, Equatable {
    case publish, subscribe, unsubscribe, connection
}

final class FrameRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [RuntimeInboundFrame] = []

    func append(_ value: RuntimeInboundFrame) {
        lock.lock(); values.append(value); lock.unlock()
    }

    func snapshot() -> [RuntimeInboundFrame] {
        lock.lock(); defer { lock.unlock() }
        return values
    }
}

private final class ErrorRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var error: Error?

    func record(_ value: Error) {
        lock.lock(); error = value; lock.unlock()
    }

    func value() -> Error? {
        lock.lock(); defer { lock.unlock() }
        return error
    }
}

final class FakeMQTTClient: RuntimeMQTTClientAdapter, @unchecked Sendable {
    private let lock = NSLock()
    private let delegate: RuntimeMQTTDelegate
    private let connectsImmediately: Bool
    private var blockedSubscribeContinuation: CheckedContinuation<Void, Never>?
    private var blockedSubscribeReady = false
    private var connectCountValue = 0
    private var disconnectCountValue = 0
    private var subscribeTopicsValue: [String] = []
    private var unsubscribeTopicsValue: [String] = []
    private var publishError: FakeError?
    private var subscribeError: FakeError?
    private var unsubscribeError: FakeError?
    private var shouldBlockNextSubscribe = false
    private var grantsSubscriptions = true
    private var answersPings = true
    private var lastWillValue: RuntimeTransportLastWill?
    private var publishedMessagesValue: [RuntimeOutboundMessage] = []

    init(delegate: RuntimeMQTTDelegate, connectsImmediately: Bool) {
        self.delegate = delegate
        self.connectsImmediately = connectsImmediately
    }

    func connectCount() -> Int { locked { connectCountValue } }
    func disconnectCount() -> Int { locked { disconnectCountValue } }
    func subscribeTopics() -> [String] { locked { subscribeTopicsValue } }
    func unsubscribeTopics() -> [String] { locked { unsubscribeTopicsValue } }
    func lastWill() -> RuntimeTransportLastWill? { locked { lastWillValue } }
    func publishedMessages() -> [RuntimeOutboundMessage] { locked { publishedMessagesValue } }
    func setPublishError(_ error: FakeError?) { locked { publishError = error } }
    func setSubscribeError(_ error: FakeError?) { locked { subscribeError = error } }
    func setUnsubscribeError(_ error: FakeError?) { locked { unsubscribeError = error } }
    func setAnswersPings(_ value: Bool) { locked { answersPings = value } }
    func setGrantsSubscriptions(_ value: Bool) { locked { grantsSubscriptions = value } }
    func blockNextSubscribe() { locked { shouldBlockNextSubscribe = true } }

    func connect(will: RuntimeTransportLastWill?) {
        locked { connectCountValue += 1 }
        locked { lastWillValue = will }
        if connectsImmediately { delegate.runtimeMQTTClientDidBecomeOnline() }
    }

    func disconnect() async {
        locked { disconnectCountValue += 1 }
    }

    func publish(topic: String, payload: [UInt8]) async throws {
        if let error = locked({ publishError }) { throw error }
        let message = try RuntimeOutboundMessage(route: topic, payload: payload)
        locked { publishedMessagesValue.append(message) }
    }

    func subscribe(_ topic: String) async throws -> Bool {
        let shouldBlock = locked {
            subscribeTopicsValue.append(topic)
            let value = shouldBlockNextSubscribe
            shouldBlockNextSubscribe = false
            return value
        }
        if shouldBlock {
            await withCheckedContinuation { continuation in
                locked {
                    blockedSubscribeReady = true
                    blockedSubscribeContinuation = continuation
                }
            }
        }
        if let error = locked({ subscribeError }) { throw error }
        return locked { grantsSubscriptions }
    }

    func reportUnresponsiveBroker() async -> Bool { locked { answersPings } }

    func unsubscribe(_ topic: String) async throws {
        locked { unsubscribeTopicsValue.append(topic) }
        if let error = locked({ unsubscribeError }) { throw error }
    }

    func emit(topic: String, payload: [UInt8]) {
        delegate.runtimeMQTTClientDidReceive(topic: topic, payload: payload)
    }

    func emitFailure(_ error: Error) {
        delegate.runtimeMQTTClientDidFail(error)
    }

    func waitForBlockedSubscribe() async {
        while !locked({ blockedSubscribeReady }) {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    func releaseBlockedSubscribe() {
        let continuation = locked { () -> CheckedContinuation<Void, Never>? in
            blockedSubscribeReady = false
            let value = blockedSubscribeContinuation
            blockedSubscribeContinuation = nil
            return value
        }
        continuation?.resume()
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }
}

private struct MQTTContractFixture: RuntimeTransportContractFixture {
    let binding: MQTTBinding
    let client: FakeMQTTClient

    var transport: any AxolotyRuntimeTransport { binding }

    func start(receive: @escaping @Sendable (RuntimeInboundFrame) -> Void) async throws {
        try await binding.start(receive: receive, lastWill: nil)
    }

    func profileSubscriptions() async -> [String] {
        client.subscribeTopics()
            .filter { $0.hasPrefix("coaty/3/contract-node/") }
            .map { $0.replacingOccurrences(of: "+", with: "*") }
    }

    func profileUnsubscriptions() async -> [String] {
        client.unsubscribeTopics()
            .filter { $0.hasPrefix("coaty/3/contract-node/") }
            .map { $0.replacingOccurrences(of: "+", with: "*") }
    }

    func externalSubscriptions() async -> [String] {
        client.subscribeTopics().filter { $0 == "contract/external/value" }
    }

    func externalUnsubscriptions() async -> [String] {
        client.unsubscribeTopics().filter { $0 == "contract/external/value" }
    }

    func publications() async -> [RuntimeOutboundMessage] { client.publishedMessages() }

    func inject(route: String, payload: inout [UInt8]) async {
        client.emit(topic: route, payload: payload)
        payload = Array(repeating: 0, count: payload.count)
    }

    func drainInbound() async {}

    func reportFailure() async { client.emitFailure(FakeError.connection) }

    func startCount() async -> Int { client.connectCount() }
}
