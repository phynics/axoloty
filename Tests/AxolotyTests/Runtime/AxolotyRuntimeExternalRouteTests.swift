// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Synchronization
import Testing
@testable import Axoloty
import AxolotyObjectModel
import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire

private let actorID = "00000000-0000-4000-8000-000000000a00"

private func sourceID(_ index: Int) -> String { "00000000-0000-4000-8000-000000000b0\(index)" }

/// Counts references for each route in a bounded table, as the shipped bindings do.
/// A failed release also ends its reference.
private actor ExternalRouteTransport: AxolotyRuntimeTransport {
    nonisolated var capabilities: RuntimeTransportCapabilities {
        [.recoveryNotifications, .profileInterest, .externalRouteSubscriptions]
    }
    private let capacity: Int
    private var refusedRoutes: Set<String>
    private(set) var references: [String: Int] = [:]
    private(set) var activations: [String] = []
    private(set) var publishedPayloads: [[UInt8]] = []
    private var failsReleases = false
    private var failsNextPublication = false
    private var holdsNextActivation = false
    private var heldActivation: CheckedContinuation<Void, Never>?
    private var losesConnectionOnActivation = false
    private var failure: (@Sendable (RuntimeTransportFailure) -> Void)?
    private var recovery: (@Sendable () -> Void)?

    init(capacity: Int = 64, refusing refusedRoutes: Set<String> = []) {
        self.capacity = capacity
        self.refusedRoutes = refusedRoutes
    }

    func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
        lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError) {}

    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async { failure = handler }
    func setRecoveryHandler(_ handler: @escaping @Sendable () -> Void) async { recovery = handler }

    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        switch effect {
        case .publish(let message):
            if failsNextPublication {
                failsNextPublication = false
                throw AxolotyError.network(error: TestTransportFailure(), reason: "connection closed")
            }
            publishedPayloads.append(message.payload)
        case .externalRouteActivated(let transition):
            let route = String(decoding: transition.route, as: UTF8.self)
            activations.append(route)
            if losesConnectionOnActivation {
                losesConnectionOnActivation = false
                loseConnection()
                throw AxolotyError.network(error: TestTransportFailure(), reason: "connection closed")
            }
            let isHeld = holdsNextActivation
            if isHeld {
                holdsNextActivation = false
                await withCheckedContinuation { heldActivation = $0 }
            }
            guard !isHeld, !refusedRoutes.contains(route) else {
                throw AxolotyError.runtime(code: .subscriptionFailed, reason: "broker refused")
            }
            guard references[route] != nil || references.count < capacity else {
                throw AxolotyError.runtime(code: .capacityExceeded, reason: "table is full")
            }
            references[route, default: 0] += 1
        case .externalRouteDeactivated(let transition):
            let route = String(decoding: transition.route, as: UTF8.self)
            guard let count = references[route] else { return }
            references[route] = count > 1 ? count - 1 : nil
            guard !failsReleases else {
                throw AxolotyError.network(error: TestTransportFailure(), reason: "unsubscribe timed out")
            }
        }
    }

    func stop() async { references.removeAll() }

    nonisolated func classifyRoute(_ route: ByteSlice) -> ProtocolRouteClassification {
        route.byte(at: 0) == UInt8(ascii: "c") ? .coaty : .external
    }

    func refuse(_ routes: Set<String>) { refusedRoutes = routes }
    func failReleases() { failsReleases = true }
    func failNextPublication() { failsNextPublication = true }
    func holdNextActivation() { holdsNextActivation = true }
    var isHoldingActivation: Bool { heldActivation != nil }
    func refuseHeldActivation() {
        heldActivation?.resume()
        heldActivation = nil
    }
    func loseConnectionOnNextActivation() { losesConnectionOnActivation = true }
    func loseConnection() { failure?(RuntimeTransportFailure(code: .brokerUnavailable, detail: "connection closed")) }
    func recover() { recovery?() }
}

private final class RouteTestClock: Sendable {
    private let value = Mutex<UInt64>(0)
    var nowMS: UInt64 { value.withLock { $0 } }
    func advance(byMS duration: UInt64) { value.withLock { $0 += duration } }
}

private struct ExternalRouteHost {
    let transport: ExternalRouteTransport
    let runtime: AxolotyRuntime
    let actor: IoActor<Bool>
    let clock: RouteTestClock

    init(
        transport: ExternalRouteTransport, dispatch: Int = 16, identity: RuntimeIdentity? = nil
    ) async throws {
        self.transport = transport
        var builder = try RuntimeBuilder(
            sourceID: identity?.id ?? .zero, namespace: "routes", identity: identity,
            capacities: RuntimeCapacities(dispatch: dispatch)
        )
        let metadata: StaticString = """
        {"objectId":"00000000-0000-4000-8000-000000000a00","objectType":"coaty.IoActor","name":"actor","coreType":"IoActor","valueType":"com.example.Bool"}
        """
        actor = try builder.ioActor(
            metadata: Object<IoActorMetadata>(decoding: ByteSlice(
                bytes: metadata.utf8Start, length: metadata.utf8CodeUnitCount
            )),
            as: Bool.self
        ) { _, _ in }
        let clock = RouteTestClock()
        self.clock = clock
        runtime = AxolotyRuntime(
            definition: try builder.finish(),
            transport: transport,
            presence: RuntimePresenceEnvironment(clock: RuntimePresenceClock(
                nowMS: { clock.nowMS }, sleepUntilMS: { _ in }
            ))
        )
        try await runtime.start()
    }

    private func associatePayload(_ source: Int, _ route: String?) -> [UInt8] {
        let field = route.map { #","associatingRoute":"\#($0)""# } ?? ""
        return Array(#"{"ioSourceId":"\#(sourceID(source))","ioActorId":"\#(actorID)"\#(field)}"#.utf8)
    }

    /// Publishes the Associate from this runtime.
    func publishAssociate(_ source: Int, with route: String?) async -> RuntimeReceipt {
        await runtime.publish(.associateInContext(contextName: "ctx", payload: associatePayload(source, route)))
    }

    /// Associates one source with the local actor. A `nil` route ends the association.
    func associate(_ source: Int, with route: String?) async {
        #expect(await runtime.receive(.profile(
            route: "coaty/3/routes/ASC:ctx/\(sourceID(source))", payload: associatePayload(source, route), nowMS: 1
        )) == .accepted)
    }

    /// Sends a publication and waits for it. The effects before it are then complete.
    func publishAndWait(_ marker: Int) async throws {
        let payload = Array(#"{"privateData":{"marker":\#(marker)}}"#.utf8)
        #expect(await runtime.publish(.channel(identifier: "marker", payload: payload)) == .accepted)
        try await waitUntil("publication \(marker) to be sent") {
            await transport.publishedPayloads.contains(payload)
        }
    }

    /// Closes the runtime and returns its external-route diagnostics.
    func closeAndCollectRouteDiagnostics() async -> [RuntimeDiagnostic] {
        let stream = await runtime.diagnostics()
        await runtime.close()
        var diagnostics: [RuntimeDiagnostic] = []
        for await diagnostic in stream where diagnostic.detail.contains("external IO route") {
            diagnostics.append(diagnostic)
        }
        return diagnostics
    }
}

extension AxolotyRuntimeTests {
    @Test("a route that the transport cannot activate leaves the session running", arguments: [
        (1, [], AxolotyError.RuntimeErrorCode.capacityExceeded, "table is full"),
        (64, ["plant/refused"], .subscriptionFailed, "broker refused"),
    ] as [(Int, Set<String>, AxolotyError.RuntimeErrorCode, String)])
    func refusedRouteKeepsSession(
        capacity: Int, refused: Set<String>, code: AxolotyError.RuntimeErrorCode, cause: String
    ) async throws {
        let host = try await ExternalRouteHost(transport: ExternalRouteTransport(capacity: capacity, refusing: refused))
        await host.associate(1, with: "plant/active")
        await host.associate(2, with: "plant/refused")
        try await host.publishAndWait(1)

        #expect(await host.runtime.state() == .running)
        #expect(await host.runtime.diagnosticsSnapshot().transportFailures == 0)
        #expect(await host.transport.references == ["plant/active": 1])
        // The association can still move to a route that works.
        await host.associate(2, with: "plant/active")
        try await host.publishAndWait(2)
        #expect(await host.transport.references == ["plant/active": 2])

        let diagnostics = await host.closeAndCollectRouteDiagnostics()
        #expect(diagnostics.count == 1)
        #expect(diagnostics.first?.detail.contains("plant/refused") == true)
        #expect(diagnostics.first?.detail.contains(cause) == true)
        guard case .transportFailure(let observation) = diagnostics.first?.observation else {
            Issue.record("expected a transport observation")
            return
        }
        #expect(observation.code == code)
    }

    @Test("the same Associate activates a refused route again")
    func refusedRouteIsRetried() async throws {
        let host = try await ExternalRouteHost(transport: ExternalRouteTransport(refusing: ["plant/late"]))
        var associations = try await host.runtime.io.associations(
            of: host.actor, buffering: .dropOldest(capacity: 8)
        ).makeAsyncIterator()
        #expect(try await nextValue(&associations).hasAssociations == false)

        await host.associate(1, with: "plant/late")
        #expect(try await nextValue(&associations).hasAssociations)
        // The application sees that the actor gets no values.
        #expect(try await nextValue(&associations).hasAssociations == false)

        await host.transport.refuse([])
        await host.associate(1, with: "plant/late")
        #expect(try await nextValue(&associations).hasAssociations)
        try await host.publishAndWait(1)
        #expect(await host.transport.references == ["plant/late": 1])
        #expect(try await host.runtime.io.state(of: host.actor).hasAssociations)
        await host.runtime.close()
    }

    @Test("a local Associate can end the association of a peer Associate")
    func localAssociateReleasesPeerAssociation() async throws {
        let host = try await ExternalRouteHost(transport: ExternalRouteTransport())
        await host.associate(1, with: "plant/active")
        try await host.publishAndWait(1)
        #expect(await host.transport.references == ["plant/active": 1])

        #expect(await host.publishAssociate(1, with: nil) == .accepted)
        try await host.publishAndWait(2)
        #expect(await host.transport.references.isEmpty)
        #expect(try await host.runtime.io.state(of: host.actor).hasAssociations == false)
        await host.runtime.close()
    }

    @Test("a local Associate that does not fit in the dispatch queue changes nothing")
    func localAssociateNeedsQueueSpace() async throws {
        let host = try await ExternalRouteHost(transport: ExternalRouteTransport(), dispatch: 2)
        try await waitUntil("space for the first association") {
            await host.publishAssociate(1, with: "plant/first") == .accepted
        }
        try await waitUntil("the first subscription") { await host.transport.references == ["plant/first": 1] }

        // The publication, the release, and the activation need three slots.
        #expect(await host.publishAssociate(1, with: "plant/second") == .rejected(.capacityExceeded))
        #expect(await host.transport.references == ["plant/first": 1])
        #expect(try await host.runtime.io.state(of: host.actor).associationCount == 1)

        try await waitUntil("space for the removal") { await host.publishAssociate(1, with: nil) == .accepted }
        try await waitUntil("space for the second association") {
            await host.publishAssociate(1, with: "plant/second") == .accepted
        }
        try await waitUntil("the second subscription") { await host.transport.references == ["plant/second": 1] }
        await host.runtime.close()
    }

    @Test("a local Associate that fails to send takes effect when the broker returns it")
    func failedLocalAssociateRecovers() async throws {
        let host = try await ExternalRouteHost(transport: ExternalRouteTransport())
        try await host.publishAndWait(0)
        await host.transport.failNextPublication()
        #expect(await host.publishAssociate(1, with: "plant/active") == .accepted)
        try await waitUntil("the connection loss") { await host.runtime.state() == .reconnecting }

        await host.runtime.reconnect()
        #expect(await host.runtime.state() == .running)
        try await host.publishAndWait(1)
        let sent = await host.transport.publishedPayloads.map { String(decoding: $0, as: UTF8.self) }
        #expect(sent.count { $0.contains("plant/active") } == 1)
        #expect(await host.transport.activations.isEmpty)
        #expect(try await host.runtime.io.state(of: host.actor).hasAssociations == false)

        await host.associate(1, with: "plant/active")
        try await host.publishAndWait(2)
        #expect(await host.transport.references == ["plant/active": 1])
        #expect(try await host.runtime.io.state(of: host.actor).hasAssociations)
        await host.runtime.close()
    }

    @Test("a late refusal keeps a newer association and the reference of another one")
    func lateRefusalKeepsNewerAssociation() async throws {
        let host = try await ExternalRouteHost(transport: ExternalRouteTransport())
        await host.associate(1, with: "plant/shared")
        try await host.publishAndWait(1)

        await host.transport.holdNextActivation()
        await host.associate(2, with: "plant/shared")
        try await waitUntil("the held activation") { await host.transport.isHoldingActivation }
        await host.associate(2, with: nil)
        await host.associate(2, with: "plant/shared")
        await host.transport.refuseHeldActivation()

        try await host.publishAndWait(2)
        #expect(await host.transport.references == ["plant/shared": 2])
        #expect(try await host.runtime.io.state(of: host.actor).associationCount == 2)
        await host.runtime.close()
    }

    @Test("repeated refused routes fill neither the outbound queue nor the diagnostics")
    func repeatedRefusedRoutesStayBounded() async throws {
        let host = try await ExternalRouteHost(transport: ExternalRouteTransport(capacity: 1), dispatch: 4)
        await host.associate(1, with: "plant/active")
        try await host.publishAndWait(0)
        for attempt in 1...100 {
            await host.associate(2, with: "plant/refused/\(attempt)")
            try await waitUntil("attempt \(attempt) to be refused") {
                await host.transport.activations.count == attempt + 1
            }
        }
        try await host.publishAndWait(1)
        host.clock.advance(byMS: 10_000)
        await host.associate(2, with: "plant/refused/later")
        try await host.publishAndWait(2)

        #expect(await host.runtime.state() == .running)
        #expect(await host.transport.references == ["plant/active": 1])
        let diagnostics = await host.closeAndCollectRouteDiagnostics()
        #expect(diagnostics.count == 2)
        #expect(diagnostics.last?.detail.contains("plant/refused/later") == true)
        #expect(diagnostics.last?.detail.contains("99 earlier") == true)
    }

    @Test("a route is activated again after its release failed")
    func failedReleaseKeepsSession() async throws {
        let host = try await ExternalRouteHost(transport: ExternalRouteTransport())
        await host.associate(1, with: "plant/active")
        await host.transport.failReleases()
        await host.associate(1, with: nil)
        try await host.publishAndWait(1)
        #expect(await host.runtime.state() == .running)

        await host.associate(1, with: "plant/active")
        try await host.publishAndWait(2)
        #expect(await host.transport.activations.count == 2)
        #expect(await host.transport.references == ["plant/active": 1])

        // A soft recovery does not fail because of one route.
        await host.transport.loseConnection()
        try await waitUntil("the connection loss") { await host.runtime.state() == .reconnecting }
        await host.transport.recover()
        try await waitUntil("the soft recovery") { await host.runtime.state() == .running }
        await host.associate(1, with: "plant/active")
        try await host.publishAndWait(3)
        #expect(await host.transport.references == ["plant/active": 1])
        #expect(await host.closeAndCollectRouteDiagnostics().count == 1)
    }

    @Test("stop withdraws the identity after a route release failed")
    func failedReleaseKeepsTheRemainingWithdrawals() async throws {
        let identity = try RuntimeIdentity(
            id: #require(UUID16(parsing: "00000000-0000-4000-8000-000000000c00")), name: "node"
        )
        let host = try await ExternalRouteHost(transport: ExternalRouteTransport(), identity: identity)
        await host.associate(1, with: "plant/active")
        try await host.publishAndWait(1)
        #expect(await host.transport.references == ["plant/active": 1])
        await host.transport.failReleases()

        #expect(await host.closeAndCollectRouteDiagnostics().count == 1)
        let withdrawals = await host.transport.publishedPayloads
            .map { String(decoding: $0, as: UTF8.self) }.filter { $0.contains("objectIds") }
        #expect(withdrawals.count == 2)
        #expect(withdrawals.last?.contains("000000000c00") == true)
    }

    @Test("a connection lost during a route activation is found and its route works after the reconnect")
    func connectionLossDuringActivation() async throws {
        let host = try await ExternalRouteHost(transport: ExternalRouteTransport())
        await host.transport.loseConnectionOnNextActivation()
        await host.associate(1, with: "plant/active")
        try await waitUntil("the connection loss") { await host.runtime.state() == .reconnecting }
        #expect(await host.runtime.diagnosticsSnapshot().transportFailures == 1)

        await host.runtime.reconnect()
        #expect(await host.runtime.state() == .running)
        #expect(await host.transport.references.isEmpty)
        await host.associate(1, with: "plant/active")
        try await host.publishAndWait(1)
        #expect(await host.transport.references == ["plant/active": 1])
        await host.runtime.close()
    }
}
