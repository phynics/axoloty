// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Synchronization
import Testing
@_spi(AxolotyExperimental) @_spi(AxolotyRuntimeAdapter) @testable import Axoloty
import AxolotyProtocol
import AxolotyWire

/// A transport reports hosts that are gone, and the runtime ends their presence (#1284).
@Suite("Runtime liveliness")
struct AxolotyRuntimeLivelinessTests {
    private let base = TestTransport(wireProfile: .axoloty1CBOR)
    private let transport: LivelinessTestTransport
    private let clock = PresenceTestClock()
    private let peer = UUID16(parsing: "00000000-0000-4000-8000-000000000401")!
    private let other = UUID16(parsing: "00000000-0000-4000-8000-000000000402")!

    init() { transport = LivelinessTestTransport(base: base) }

    @Test("a host that is gone for 2.5 seconds loses its objects")
    func lostHost() async throws {
        let runtime = try await startRuntime()
        var expiries = await runtime.presenceExpiries().makeAsyncIterator()
        try await clock.tick(at: 1_000)
        try await report(.disappeared(start(peer)), to: runtime, away: 1)
        try await clock.tick(at: 3_450)
        #expect(await runtime.diagnosticsSnapshot().activeObjects == 2)
        try await clock.tick(at: 3_500)
        #expect(await runtime.diagnosticsSnapshot().activeObjects == 1)
        #expect(await expiries.next() == RuntimePresenceExpiry(sourceID: peer, objectID: peer, atMS: 3_500))
        // The host is known as new when it announces itself again.
        #expect(await runtime.receive(try frame(peer)) == .accepted)
        try await clock.tick(at: 10_000)
        #expect(await runtime.diagnosticsSnapshot().activeObjects == 2)
        await runtime.stop()
    }

    @Test("Host loss also ends a peer object that already lost its slot")
    func peerTrackingSnapshotAfterHostLoss() async throws {
        let runtime = AxolotyRuntime(
            definition: try presenceBuilder(capacities: RuntimeCapacities(protocolMaximumObjects: 1)).finish(),
            transport: transport, presence: RuntimePresenceEnvironment(clock: clock.clock)
        )
        try await runtime.start()
        let expiries = await runtime.presenceExpiries()
        #expect(await runtime.receive(try frame(peer)) == .accepted)
        #expect(await runtime.peerTrackingSnapshot()?.objects.first?.sourceID == peer)
        let own = try presenceObject(other)
        #expect(await runtime.advertise(objectID: other, object: own, leaseMS: 45_000) == .accepted)
        try await report(.disappeared(start(peer)), to: runtime, away: 1)
        try await clock.tick(at: 2_500)
        #expect(await runtime.executor.absentHosts.isEmpty)
        #expect(await runtime.diagnosticsSnapshot().activeObjects == 1)
        #expect(await runtime.peerTrackingSnapshot()?.objects.isEmpty == true)
        await runtime.stop()
        var iterator = expiries.makeAsyncIterator()
        #expect(await iterator.next() == RuntimePresenceExpiry(sourceID: peer, objectID: peer, atMS: 2_500))
        #expect(await iterator.next() == nil)
    }

    @Test("a host that comes back in time keeps its objects, and a later loss counts anew")
    func returningHost() async throws {
        let runtime = try await startRuntime()
        try await clock.tick(at: 1_000)
        try await report(.disappeared(start(peer)), to: runtime, away: 1)
        try await clock.tick(at: 3_000)
        try await report(.appeared(start(peer)), to: runtime, away: 0)
        try await report(.disappeared(start(peer)), to: runtime, away: 1)
        try await clock.tick(at: 5_450)
        #expect(await runtime.diagnosticsSnapshot().activeObjects == 2)
        try await clock.tick(at: 5_500)
        #expect(await runtime.diagnosticsSnapshot().activeObjects == 1)
        await runtime.stop()
    }

    @Test("the end of an earlier start does not affect a host that runs again")
    func earlierStart() async throws {
        let runtime = try await startRuntime()
        try await report(
            .disappeared(RuntimeHostStart(sourceID: peer, ownerEpoch: 6)), to: runtime, away: 1
        )
        try await clock.tick(at: 10_000)
        #expect(await runtime.executor.absentHosts.isEmpty)
        #expect(await runtime.diagnosticsSnapshot().activeObjects == 2)
        await runtime.stop()
    }

    @Test("after lost changes and after a lost session only the leases decide", arguments: [true, false])
    func unknownHosts(losesSession: Bool) async throws {
        let runtime = try await startRuntime()
        try await clock.tick(at: 1_000)
        try await report(.disappeared(start(peer)), to: runtime, away: 1)
        if losesSession {
            await base.fail(TestTransportFailure())
            try await waitForPresence("the session to be lost") { await runtime.state() == .reconnecting }
            // Without a session, a host does not judge others.
            transport.report(.disappeared(start(other)))
            try await waitForPresence("the change to be dropped") { runtime.executor.livelinessChanges.isEmpty }
            #expect(await runtime.executor.absentHosts.isEmpty)
            await base.recover()
            try await waitForPresence("the recovery") { await runtime.state() == .running }
            try await waitForPresence("the presence timer") { clock.sleepingUntil != nil }
        } else {
            try await report(.unknown, to: runtime, away: 0)
        }
        try await clock.tick(at: 10_000)
        #expect(await runtime.diagnosticsSnapshot().activeObjects == 2)
        await runtime.stop()
    }

    @Test("a runtime declares its own start and does not judge it")
    func ownStart() async throws {
        let runtime = try await startRuntime()
        #expect(transport.host == RuntimeHostStart(sourceID: .zero, ownerEpoch: 9))
        transport.report(.disappeared(RuntimeHostStart(sourceID: .zero, ownerEpoch: 9)))
        try await report(.disappeared(start(peer)), to: runtime, away: 1)
        await runtime.stop()

        let withoutPresence = LivelinessTestTransport(base: TestTransport(wireProfile: .axoloty1CBOR))
        let plain = AxolotyRuntime(definition: try makeDefinition(), transport: withoutPresence)
        try await plain.start()
        #expect(withoutPresence.host == nil)
        await plain.stop()
    }

    @Test("waiting changes keep the last one for each host and have a limit")
    func waitingChanges() {
        let changes = RuntimeLivelinessChanges()
        #expect(changes.add(.disappeared(start(peer))))
        #expect(!changes.add(.appeared(start(peer))))
        #expect(!changes.add(.disappeared(start(other))))
        let waiting = changes.take()
        #expect(waiting.hosts == [start(peer): true, start(other): false])
        #expect(!waiting.isIncomplete)
        #expect(changes.isEmpty)

        for epoch in 1...UInt32(RuntimeLivelinessChanges.maximumHosts + 1) {
            #expect(changes.add(.disappeared(RuntimeHostStart(sourceID: peer, ownerEpoch: epoch))) == (epoch == 1))
        }
        #expect(!changes.add(.disappeared(start(other))))
        let later = changes.take()
        #expect(later.isIncomplete)
        #expect(later.hosts == [start(other): false])
    }

    private func start(_ sourceID: UUID16) -> RuntimeHostStart { RuntimeHostStart(sourceID: sourceID, ownerEpoch: 7) }

    private func frame(_ sourceID: UUID16) throws -> RuntimeInboundFrame {
        try presenceAdvertiseFrame(sourceID, leaseMS: 60_000, ownerEpoch: 7)
    }

    /// Starts a runtime that knows two hosts with one object each.
    private func startRuntime() async throws -> AxolotyRuntime {
        let runtime = AxolotyRuntime(
            definition: try presenceBuilder().finish(), transport: transport,
            presence: RuntimePresenceEnvironment(clock: clock.clock, ownerEpoch: 9)
        )
        try await runtime.start()
        for source in [peer, other] { #expect(await runtime.receive(try frame(source)) == .accepted) }
        #expect(await runtime.diagnosticsSnapshot().activeObjects == 2)
        return runtime
    }

    private func report(
        _ change: RuntimeLivelinessChange, to runtime: AxolotyRuntime, away count: Int
    ) async throws {
        transport.report(change)
        try await waitForPresence("\(count) absent hosts") {
            let absent = await runtime.executor.absentHosts.count
            return runtime.executor.livelinessChanges.isEmpty && absent == count
        }
    }
}

/// Adds liveliness reports to the shared test transport.
private final class LivelinessTestTransport: RuntimeLivelinessReportingTransport {
    private typealias Handler = @Sendable (RuntimeLivelinessChange) -> Void
    private let base: TestTransport
    private let installed = Mutex<(host: RuntimeHostStart, handler: Handler)?>(nil)

    init(base: TestTransport) { self.base = base }

    var host: RuntimeHostStart? { installed.withLock { $0?.host } }

    func report(_ change: RuntimeLivelinessChange) { installed.withLock { $0?.handler }?(change) }

    func setLiveliness(
        of host: RuntimeHostStart, handler: @escaping @Sendable (RuntimeLivelinessChange) -> Void
    ) async {
        installed.withLock { $0 = (host, handler) }
    }

    var capabilities: RuntimeTransportCapabilities { base.capabilities }
    var wireProfile: WireProfile { base.wireProfile }
    var maximumPayloadBytes: Int { base.maximumPayloadBytes }

    func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void, lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError) {
        try await base.start(receive: receive, lastWill: lastWill)
    }

    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async {
        await base.setFailureHandler(handler)
    }

    func setRecoveryHandler(_ handler: @escaping @Sendable () -> Void) async {
        await base.setRecoveryHandler(handler)
    }

    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) { try await base.perform(effect) }
    func stop() async { await base.stop() }
}
