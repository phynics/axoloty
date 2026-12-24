// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
@testable import Axoloty
import AxolotyObjectModel
import AxolotyProtocol
import AxolotyTransportContractTestSupport
import AxolotyTestSupport
import AxolotyWire

func makeDefinition() throws -> RuntimeDefinition {
    let builder = try RuntimeBuilder(
        sourceID: .zero,
        namespace: "test",
        capacities: try RuntimeCapacities()
    )
    return try builder.finish()
}
enum SetupFailureStage: String, CaseIterable, Sendable {
    case start
    case subscriptions
    case advertisement

    var expectedLifecycle: [String] {
        switch self {
        case .start:
            return ["start", "deactivate", "stop"]
        case .subscriptions:
            return ["start", "activate", "deactivate", "stop"]
        case .advertisement:
            return ["start", "activate", "deactivate", "stop"]
        }
    }
}

actor TestTransport: AxolotyRuntimeTransport, RuntimeTransportContractFixture {
    nonisolated let maximumPayloadBytes: Int
    nonisolated var transport: any AxolotyRuntimeTransport { self }
    nonisolated let wireProfile: WireProfile
    nonisolated var capabilities: RuntimeTransportCapabilities {
        [.recoveryNotifications, .activityCounters, .profileInterest, .externalRouteSubscriptions]
    }
    private var receive: (@Sendable (RuntimeInboundFrame) -> Void)?
    private var failure: (@Sendable (RuntimeTransportFailure) -> Void)?
    private var recovery: (@Sendable () -> Void)?
    private var transportDiagnostics: RuntimeTransportDiagnostics?
    private var sent: [RuntimeOutboundMessage] = []
    private var delivered: [RuntimeOutboundMessage] = []
    private(set) var lastReturnAt: ContinuousClock.Instant?
    private(set) var advertisementCount = 0
    private(set) var lifecycle: [String] = []
    private(set) var deactivationPublicationCounts: [Int] = []
    private(set) var contractProfileSubscriptions: [String] = []
    private(set) var contractProfileUnsubscriptions: [String] = []
    private(set) var contractExternalSubscriptions: [String] = []
    private(set) var contractExternalUnsubscriptions: [String] = []
    private(set) var lastWills: [RuntimeTransportLastWill?] = []
    private(set) var stopObservedCancellation = false
    private let failureStage: SetupFailureStage?
    private var shouldFailNextPublication = false
    private var shouldBlockNextPublication = false
    private var publicationWaiter: CheckedContinuation<Void, Never>?
    private var shouldBlockNextStart = false
    private var isWaitingForStart = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var shouldBlockNextStop = false
    private var stopWaiter: CheckedContinuation<Void, Never>?
    private var contractActiveNamespace: String?
    private var contractExternalRoutes: Set<String> = []
    private var contractStartCount = 0

    init(
        failing failureStage: SetupFailureStage? = nil, wireProfile: WireProfile = .coaty3JSON,
        maximumPayloadBytes: Int = RuntimeHostedLimits.reference
    ) {
        self.maximumPayloadBytes = maximumPayloadBytes
        self.failureStage = failureStage
        self.wireProfile = wireProfile
    }

    func start(receive: @escaping @Sendable (RuntimeInboundFrame) -> Void) async throws {
        try await start(receive: receive, lastWill: nil)
    }

    func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
        lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError) {
        self.receive = receive
        lastWills.append(lastWill)
        contractStartCount += 1
        lifecycle.append("start")
        if failureStage == .start {
            transportDiagnostics?.recordSessionFailure()
            throw AxolotyError.network(error: TestTransportFailure(), reason: "test transport startup failed")
        }
        if contractStartCount > 1 { transportDiagnostics?.recordReconnect() }
        transportDiagnostics?.recordSessionOpen()
        guard shouldBlockNextStart else { return }
        shouldBlockNextStart = false
        await withCheckedContinuation { continuation in
            isWaitingForStart = true
            startWaiter = continuation
        }
        isWaitingForStart = false
    }

    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async {
        failure = handler
    }

    func setRecoveryHandler(_ handler: @escaping @Sendable () -> Void) async {
        recovery = handler
    }

    func setDiagnostics(_ diagnostics: RuntimeTransportDiagnostics) async {
        transportDiagnostics = diagnostics
    }

    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        switch effect {
        case .publish(let message):
            sent.append(message)
            if shouldBlockNextPublication {
                shouldBlockNextPublication = false
                await withCheckedContinuation { publicationWaiter = $0 }
            }
            if shouldFailNextPublication {
                shouldFailNextPublication = false
                throw AxolotyError.network(error: TestTransportFailure(), reason: "test publication failed")
            }
            if failureStage == .advertisement, isAdvertiseRoute(message.route) {
                throw AxolotyError.network(error: TestTransportFailure(), reason: "test advertisement failed")
            }
            delivered.append(message)
            if message.route.contains("/RTN/") { lastReturnAt = .now }
            if isAdvertiseRoute(message.route) { advertisementCount += 1 }
            transportDiagnostics?.recordPublishedFrame()
        case .externalRouteActivated(let transition):
            let route = String(decoding: transition.route, as: UTF8.self)
            contractExternalRoutes.insert(route)
            transportDiagnostics?.setActiveExternalSubscriptions(UInt64(contractExternalRoutes.count))
            contractExternalSubscriptions.append(route)
        case .externalRouteDeactivated(let transition):
            let route = String(decoding: transition.route, as: UTF8.self)
            contractExternalRoutes.remove(route)
            transportDiagnostics?.setActiveExternalSubscriptions(UInt64(contractExternalRoutes.count))
            contractExternalUnsubscriptions.append(route)
        }
    }

    func stop() async {
        stopObservedCancellation = Task.isCancelled
        receive = nil
        lifecycle.append("stop")
        guard shouldBlockNextStop else { return }
        shouldBlockNextStop = false
        await withCheckedContinuation { stopWaiter = $0 }
    }

    func blockNextStop() { shouldBlockNextStop = true }
    func waitingForStop() -> Bool { stopWaiter != nil }
    func releaseStop() {
        stopWaiter?.resume()
        stopWaiter = nil
    }

    func activateProfileInterest(namespace: String) async throws(AxolotyError) {
        lifecycle.append("activate")
        contractActiveNamespace = namespace
        contractProfileSubscriptions.append(contentsOf: [
            "coaty/3/\(namespace)/*/*",
            "coaty/3/\(namespace)/*/*/*",
        ])
        if failureStage == .subscriptions {
            throw AxolotyError.network(error: TestTransportFailure(), reason: "test profile subscription failed")
        }
    }
    func deactivateProfileInterest(namespace: String) async throws(AxolotyError) {
        lifecycle.append("deactivate")
        deactivationPublicationCounts.append(delivered.count)
        contractProfileUnsubscriptions.append(contentsOf: [
            "coaty/3/\(namespace)/*/*",
            "coaty/3/\(namespace)/*/*/*",
        ])
        contractActiveNamespace = nil
    }

    nonisolated func classifyRoute(_ route: ByteSlice) -> ProtocolRouteClassification {
        let isProfileRoute = ["coaty/", "axoloty/"].contains { text in
            let prefix = Array(text.utf8)
            return route.length >= prefix.count && prefix.indices.allSatisfy { route.byte(at: $0) == prefix[$0] }
        }
        return isProfileRoute ? .coaty : .external
    }

    func profileSubscriptions() async -> [String] { contractProfileSubscriptions }
    func profileUnsubscriptions() async -> [String] { contractProfileUnsubscriptions }
    func externalSubscriptions() async -> [String] { contractExternalSubscriptions }
    func externalUnsubscriptions() async -> [String] { contractExternalUnsubscriptions }
    func publications() async -> [RuntimeOutboundMessage] { delivered }
    func startCount() async -> Int { contractStartCount }

    func inject(route: String, payload: inout [UInt8]) async {
        if route.hasPrefix("coaty/3/\(contractActiveNamespace ?? "<inactive>")/") {
            transportDiagnostics?.recordReceivedFrame()
            receive?(.profile(route: route, payload: payload, nowMS: 0))
        } else if contractExternalRoutes.contains(route) {
            transportDiagnostics?.recordReceivedFrame()
            receive?(.externalIo(route: route, payload: payload, nowMS: 0))
        } else {
            transportDiagnostics?.recordReceiveDrop()
        }
        payload = Array(repeating: 0, count: payload.count)
    }

    func drainInbound() async {}

    func reportFailure() async {
        transportDiagnostics?.recordSessionFailure()
        failure?(RuntimeTransportFailure(code: .brokerUnavailable, detail: "contract failure"))
    }

    func sentCount() -> Int { sent.count }
    func firstSent() -> RuntimeOutboundMessage? { sent.first }
    func lastSent() -> RuntimeOutboundMessage? { sent.last }
    func deliveredMessages() -> [RuntimeOutboundMessage] { delivered }

    /// Drop the fixture's own references between mixed-load rounds.
    func takePublicationSizes() -> [Int] {
        defer {
            sent.removeAll()
            delivered.removeAll()
        }
        return delivered.map(\.payload.count)
    }

    func failNextPublication() { shouldFailNextPublication = true }
    func blockNextPublication() { shouldBlockNextPublication = true }
    func waitingForPublication() -> Bool { publicationWaiter != nil }
    func releasePublication() {
        shouldBlockNextPublication = false
        publicationWaiter?.resume()
        publicationWaiter = nil
    }

    func blockNextStart() { shouldBlockNextStart = true }
    func waitingForStart() -> Bool { isWaitingForStart }
    func releaseStart() {
        startWaiter?.resume()
        startWaiter = nil
    }

    /// Simulates a wire frame arriving on the currently installed transport
    /// callback, exactly as a real transport implementation would invoke it.
    func deliver(_ frame: RuntimeInboundFrame) {
        transportDiagnostics?.recordReceivedFrame()
        receive?(frame)
    }

    func rejectOversizedSample() {
        transportDiagnostics?.recordOversizedSample()
    }

    func recordPossibleLoss(_ count: UInt64) {
        transportDiagnostics?.recordPossibleLoss(count)
    }

    func fail(_ error: Error) {
        transportDiagnostics?.recordSessionFailure()
        let wrapped = error as? AxolotyError ?? AxolotyError.caught(error)
        let code: AxolotyError.RuntimeErrorCode
        if case let .runtime(runtimeCode, _) = wrapped {
            code = runtimeCode
        } else {
            code = .brokerUnavailable
        }
        failure?(RuntimeTransportFailure(code: code, detail: wrapped.userFriendlyMessage))
    }

    func recover() { recovery?() }
}

struct TestTransportFailure: Error, Sendable {}

actor BlockingStartTransport: AxolotyRuntimeTransport {
    nonisolated var capabilities: RuntimeTransportCapabilities { [] }
    private(set) var didStart = false
    private var didStop = false
    private var startWaiter: CheckedContinuation<Void, Never>?

    func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
        lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError) {
        _ = (receive, lastWill)
        didStart = true
        await withCheckedContinuation { continuation in
            if didStop {
                continuation.resume()
            } else {
                startWaiter = continuation
            }
        }
    }

    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async { _ = handler }

    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) { _ = effect }

    func stop() async {
        didStop = true
        startWaiter?.resume()
        startWaiter = nil
    }
}

/// Holds the first publication that `blocks` selects until the test releases
/// it, or until `stop()` closes the session and fails it.
actor StuckSendTransport: AxolotyRuntimeTransport {
    nonisolated var capabilities: RuntimeTransportCapabilities { [] }
    private(set) var calls: [String] = []
    private(set) var isSending = false
    private(set) var overlappingSends = 0
    private var blocks: (@Sendable (RuntimeOutboundMessage) -> Bool)?
    private var stopped = false
    private var recovery: (@Sendable () -> Void)?
    private var sendWaiter: CheckedContinuation<Void, Never>?

    init(blocking blocks: @escaping @Sendable (RuntimeOutboundMessage) -> Bool) { self.blocks = blocks }

    func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
        lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError) {
        _ = (receive, lastWill)
        stopped = false
    }
    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async {}
    func setRecoveryHandler(_ handler: @escaping @Sendable () -> Void) async { recovery = handler }
    func recover() { recovery?() }

    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        guard case .publish(let message) = effect else { return }
        if isSending { overlappingSends += 1 }
        isSending = true
        defer { isSending = false }
        if blocks?(message) == true {
            blocks = nil
            await withCheckedContinuation { sendWaiter = $0 }
        }
        guard !stopped else {
            throw AxolotyError.network(error: TestTransportFailure(), reason: "test session closed")
        }
        calls.append(routeEventType(message.route))
    }

    func stop() async {
        stopped = true
        calls.append("stop")
        releaseSend()
    }
    func activateProfileInterest(namespace: String) async throws(AxolotyError) { _ = namespace }
    func deactivateProfileInterest(namespace: String) async throws(AxolotyError) { calls.append("deactivate") }

    func block(_ blocks: @escaping @Sendable (RuntimeOutboundMessage) -> Bool) { self.blocks = blocks }
    func waitingToSend() -> Bool { sendWaiter != nil }
    func releaseSend() {
        sendWaiter?.resume()
        sendWaiter = nil
    }
}

enum RuntimeTestTimeout: Error {
    case waitingForAdvertiseEvent
}

final class RuntimeTestIteratorBox: @unchecked Sendable {
    private var iterator: AsyncStream<RuntimeEventValue>.Iterator

    init(_ iterator: AsyncStream<RuntimeEventValue>.Iterator) {
        self.iterator = iterator
    }

    func next() async -> RuntimeEventValue? {
        await iterator.next()
    }
}

final class RuntimeTestDiagnosticIteratorBox: @unchecked Sendable {
    private var iterator: AsyncStream<RuntimeDiagnostic>.Iterator

    init(_ iterator: AsyncStream<RuntimeDiagnostic>.Iterator) {
        self.iterator = iterator
    }

    func next() async -> RuntimeDiagnostic? {
        await iterator.next()
    }
}

/// Whether a resolved route publishes a Coaty Advertise event.
///
/// Transports now receive finished routes rather than routing keys, so tests
/// that previously matched `routingKey.capability` match the wire event type
/// segment instead. A Coaty route is `coaty/3/<namespace>/<event>/<source>`,
/// and the Advertise event type is `ADV`, optionally filtered as `ADV:Type`
/// or `ADV::coaty.Type`.
func isAdvertiseRoute(_ route: String) -> Bool {
    let segments = route.split(separator: "/", omittingEmptySubsequences: false)
    guard segments.count >= 4 else { return false }
    return segments[3] == "ADV" || segments[3].hasPrefix("ADV:")
}

/// Whether a resolved route publishes a Coaty Deadvertise event.
func isDeadvertiseRoute(_ route: String) -> Bool {
    let segments = route.split(separator: "/", omittingEmptySubsequences: false)
    guard segments.count >= 4 else { return false }
    return segments[3] == "DAD" || segments[3].hasPrefix("DAD:")
}

/// The event-type code of a resolved Coaty route, without any filter suffix.
func routeEventType(_ route: String) -> String {
    let segments = route.split(separator: "/", omittingEmptySubsequences: false)
    guard segments.count >= 4 else { return "" }
    return String(segments[3].split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)[0])
}
