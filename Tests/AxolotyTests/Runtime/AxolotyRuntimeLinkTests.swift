// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Synchronization
import Testing
@_spi(AxolotyExperimental) @_spi(AxolotyRuntimeAdapter) @testable import Axoloty
import AxolotyObjectModel
import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire

/// What a runtime reports about links, and what it repeats for a new one (#1283).
@Suite("Runtime links")
struct AxolotyRuntimeLinkTests {
    private let base: TestTransport
    private let transport: LinkTestTransport
    private let clock = LinkTestClock()
    private let correlationID = UUID16(parsing: "00000000-0000-4000-8000-0000000000d1")!
    private let firstHost = UUID16(parsing: "00000000-0000-4000-8000-0000000000a1")!
    private let secondHost = UUID16(parsing: "00000000-0000-4000-8000-0000000000a2")!

    init() {
        base = TestTransport()
        transport = LinkTestTransport(base: base)
    }

    @Test("a transport without link reports has no link count")
    func noReports() async throws {
        let runtime = AxolotyRuntime(definition: try makeDefinition(), transport: TestTransport())
        try await runtime.start()
        #expect(await runtime.diagnosticsSnapshot().linkCount == nil)
        var counts = await runtime.linkCounts().makeAsyncIterator()
        #expect(await counts.next() == nil)
        await runtime.stop()
    }

    @Test("the link count follows the transport and ends with the runtime")
    func countsLinks() async throws {
        let runtime = try makeRuntime()
        #expect(await runtime.diagnosticsSnapshot().linkCount == 0)
        var counts = await runtime.linkCounts().makeAsyncIterator()
        #expect(await counts.next() == 0)
        try await runtime.start()

        transport.report(2, hasNewLink: true)
        #expect(await counts.next() == 2)
        #expect(await runtime.diagnosticsSnapshot().linkCount == 2)
        #expect(await runtime.state() == .running)
        var laterCounts = await runtime.linkCounts().makeAsyncIterator()
        #expect(await laterCounts.next() == 2)

        transport.report(0, hasNewLink: false)
        #expect(await counts.next() == 0)
        // A host without links goes on running.
        #expect(await runtime.state() == .running)

        await runtime.stop()
        #expect(await counts.next() == nil)
        #expect(await runtime.diagnosticsSnapshot().linkCount == 0)
        var lateCounts = await runtime.linkCounts().makeAsyncIterator()
        #expect(await lateCounts.next() == 0)
        #expect(await lateCounts.next() == nil)
    }

    @Test("closing a runtime that never started ends the stream")
    func closeWithoutStart() async throws {
        let runtime = try makeRuntime()
        var counts = await runtime.linkCounts().makeAsyncIterator()
        #expect(await counts.next() == 0)
        await runtime.close()
        #expect(await counts.next() == nil)
    }

    @Test("link repetitions reuse admitted wire images at the route boundary")
    func constrainedRepetition() async throws {
        let limits = try RuntimeCapacities(
            protocolMaximumPayloadBytes: 512, protocolMaximumTopicBytes: 128,
            protocolCapabilities: ProtocolCapabilities(.advertise, .deadvertise, .discover, .resolve)
        ).enforcingPublicationLimits()
        let runtime = try makeRuntime(capacities: limits, namespace: String(repeating: "n", count: 42))
        try await runtime.start()
        defer { await runtime.stop() }
        #expect(await runtime.request(discover()) == .accepted)
        try await runtime.expectPublications(2, on: base)
        let sent = await base.publications()
        #expect(sent.last?.route.utf8.count == 128)
        transport.report(1, hasNewLink: true)
        try await clock.waitForSleeper()
        clock.advance(by: 100)
        try await runtime.expectPublications(4, on: base)
        #expect(Array(await base.publications().suffix(2)) == sent)
    }

    @Test("a new link repeats the identity and the open Discover once")
    func repeatsForNewLink() async throws {
        let runtime = try makeRuntime()
        try await runtime.start()
        #expect(await runtime.request(discover()) == .accepted)
        try await runtime.expectPublications(2, on: base)
        let sent = await base.publications()

        transport.report(1, hasNewLink: true)
        transport.report(2, hasNewLink: true)
        try await clock.waitForSleeper()
        #expect(await base.publications().count == 2)
        clock.advance(by: 100)
        try await runtime.expectPublications(4, on: base)
        #expect(Set(await base.publications().dropFirst(2).map(\.route)) == Set(sent.map(\.route)))
        #expect(await base.publications().last?.payload == sent.last?.payload)

        // The next one waits until a second after the first one.
        transport.report(3, hasNewLink: true)
        try await clock.waitForSleeper()
        clock.advance(by: 999)
        #expect(clock.sleeperCount == 1)
        clock.advance(by: 1)
        try await runtime.expectPublications(6, on: base)
        await runtime.stop()
    }

    @Test("a lost link repeats nothing")
    func lostLink() async throws {
        let runtime = try makeRuntime()
        try await runtime.start()
        var counts = await runtime.linkCounts().makeAsyncIterator()
        #expect(await counts.next() == 0)
        transport.report(1, hasNewLink: false)
        #expect(await counts.next() == 1)
        #expect(clock.sleeperCount == 0)
        await runtime.stop()
    }

    @Test("a cancelled Discover is not repeated")
    func cancelledDiscover() async throws {
        let runtime = try makeRuntime()
        try await runtime.start()
        #expect(await runtime.request(discover()) == .accepted)
        try await runtime.expectPublications(2, on: base)
        #expect(await runtime.cancel(correlationID: correlationID))
        transport.report(1, hasNewLink: true)
        try await clock.waitForSleeper()
        clock.advance(by: 100)
        try await runtime.expectPublications(3, on: base)
        #expect(await base.publications().filter { $0.route.contains("/DSC/") }.count == 1)
        await runtime.stop()
    }

    @Test("a repetition that does not fit the outbound queue ends after each message was sent once")
    func smallQueue() async throws {
        let runtime = try makeRuntime(capacities: try RuntimeCapacities(dispatch: 2))
        try await runtime.start()
        for index in 1...3 {
            let id = try #require(UUID16(parsing: "00000000-0000-4000-8000-0000000000e\(index)"))
            #expect(await runtime.request(
                .discover(correlationID: id, payload: Array("{}".utf8), timeoutMS: nil)
            ) == .accepted)
            try await runtime.expectPublications(1 + index, on: base)
        }
        let routes = await base.publications().map(\.route)

        transport.report(1, hasNewLink: true)
        try await clock.waitForSleeper()
        try await withTimeout("the end of the repetition", timeout: .seconds(5)) { [base, clock] in
            while await base.publications().count < 8 || clock.sleeperCount > 0 {
                try Task.checkCancellation()
                clock.advance(by: 100)
                await Task.yield()
            }
        }
        #expect(await base.publications().dropFirst(4).map(\.route).sorted() == routes.sorted())
        #expect(await runtime.state() == .running)
        await runtime.stop()
    }

    @Test("a withdrawn identity is not announced again")
    func withdrawnIdentity() async throws {
        let runtime = try makeRuntime()
        try await runtime.start()
        #expect(await runtime.request(discover()) == .accepted)
        #expect(await runtime.publish(
            .deadvertise(try RuntimeWirePayload.deadvertise(uuid: .zero, profile: .coaty3JSON))
        ) == .accepted)
        try await runtime.expectPublications(3, on: base)
        transport.report(1, hasNewLink: true)
        try await clock.waitForSleeper()
        clock.advance(by: 100)
        try await runtime.expectPublications(4, on: base)
        #expect(await base.publications().last?.route.contains("/DSC/") == true)
        await runtime.stop()
    }

    @Test("the requester gets each object of a repeated Discover once from each host")
    func deliversObjectsOnce() async throws {
        let runtime = try makeRuntime()
        try await runtime.start()
        #expect(await runtime.request(discover()) == .accepted)
        try await runtime.expectPublications(2, on: base)
        let known = try resolve(from: firstHost, objectID: firstHost)
        #expect(await runtime.receive(known) == .accepted)
        // Before a repetition, a second answer is the choice of the other host.
        #expect(await runtime.receive(known) == .accepted)

        transport.report(1, hasNewLink: true)
        try await clock.waitForSleeper()
        clock.advance(by: 100)
        try await runtime.expectPublications(4, on: base)
        #expect(await runtime.receive(known) == .ignored)
        #expect(await runtime.receive(try resolve(from: firstHost, objectID: secondHost)) == .accepted)
        #expect(await runtime.receive(try resolve(from: secondHost, objectID: firstHost)) == .accepted)
        #expect(await runtime.receive(try resolve(from: secondHost, objectID: firstHost)) == .ignored)
        await runtime.stop()
    }

    @Test("a link that appears during the start is repeated when the runtime runs")
    func linkDuringStart() async throws {
        let runtime = try makeRuntime()
        await base.blockNextStart()
        async let start: Void = runtime.start()
        while !(await base.waitingForStart()) { await Task.yield() }
        transport.report(1, hasNewLink: true)
        while await runtime.diagnosticsSnapshot().linkCount != 1 { await Task.yield() }
        #expect(clock.sleeperCount == 0)
        await base.releaseStart()
        try await start
        try await clock.waitForSleeper()
        clock.advance(by: 100)
        try await runtime.expectPublications(2, on: base)
        await runtime.stop()
    }

    @Test("a new link announces leased objects at once")
    func repeatsPresence() async throws {
        let base = TestTransport(wireProfile: .axoloty1CBOR)
        let transport = LinkTestTransport(base: base)
        let builder = try RuntimeBuilder(
            identity: try RuntimeIdentity(id: .zero, name: "linked"), namespace: "links",
            presence: try RuntimePresenceConfiguration()
        )
        let runtime = AxolotyRuntime(
            definition: try builder.finish(), transport: transport,
            presence: RuntimePresenceEnvironment(clock: clock.clock)
        )
        try await runtime.start()
        let announced = await base.advertisementCount
        #expect(announced > 0)

        transport.report(1, hasNewLink: true)
        while clock.sleeperCount < 2 { await Task.yield() }
        clock.advance(by: 100)
        try await runtime.expectPublications(2 * announced, on: base)
        let payloads = await base.publications().map(\.payload)
        #expect(Array(payloads.suffix(announced)) == Array(payloads.prefix(announced)))
        await runtime.stop()
    }

    private func makeRuntime(capacities: RuntimeCapacities? = nil, namespace: String = "links") throws -> AxolotyRuntime {
        let builder = try RuntimeBuilder(
            identity: try RuntimeIdentity(id: .zero, name: "linked"), namespace: namespace,
            capacities: try capacities ?? RuntimeCapacities()
        )
        return AxolotyRuntime(
            definition: try builder.finish(), transport: transport,
            presence: RuntimePresenceEnvironment(clock: clock.clock)
        )
    }

    private func discover() -> RuntimeRequest {
        .discover(correlationID: correlationID, payload: Array("{}".utf8), timeoutMS: nil)
    }

    private func resolve(from sourceID: UUID16, objectID: UUID16) throws -> RuntimeInboundFrame {
        let route = try CoatyRoute.route(
            for: ProtocolRoutingKey(capability: .resolve, sourceID: sourceID, correlationID: correlationID),
            namespace: "links", profile: .coaty3JSON
        )
        let object = #"{"objectId":"\#(CoatyRoute.uuidString(objectID))","coreType":"CoatyObject","objectType":"test.Object","name":"n"}"#
        return .profile(route: route, payload: Array(#"{"object":\#(object)}"#.utf8), nowMS: 1)
    }
}

private extension AxolotyRuntime {
    func expectPublications(_ count: Int, on transport: TestTransport) async throws {
        try await withTimeout("\(count) publications", timeout: .seconds(5)) {
            while await transport.publications().count < count {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        #expect(await transport.publications().count == count)
    }
}

/// Adds link reports to the shared test transport.
private final class LinkTestTransport: RuntimeLinkReportingTransport {
    private let base: TestTransport
    private let handler = Mutex<(@Sendable (RuntimeTransportLinks) -> Void)?>(nil)

    init(base: TestTransport) { self.base = base }

    func report(_ count: Int, hasNewLink: Bool) {
        handler.withLock { $0 }?(RuntimeTransportLinks(count: count, hasNewLink: hasNewLink))
    }

    func setLinkHandler(_ handler: @escaping @Sendable (RuntimeTransportLinks) -> Void) async {
        self.handler.withLock { $0 = handler }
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

    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) { try await base.perform(effect) }
    func stop() async { await base.stop() }
}

/// A clock that only the test moves. Several tasks can wait for it.
private final class LinkTestClock: Sendable {
    private struct State {
        var nowMS: UInt64 = 1_000
        var lastID = 0
        var sleepers: [Int: (deadline: UInt64, continuation: CheckedContinuation<Void, Never>)] = [:]
    }

    private let state = Mutex(State())

    var clock: RuntimePresenceClock {
        RuntimePresenceClock(nowMS: { self.state.withLock { $0.nowMS } }, sleepUntilMS: sleep(until:))
    }

    var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    func waitForSleeper() async throws {
        try await withTimeout("a task to wait for the clock", timeout: .seconds(5)) {
            while self.sleeperCount == 0 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
    }

    func advance(by milliseconds: UInt64) {
        let woken = state.withLock { state in
            state.nowMS += milliseconds
            let due = state.sleepers.filter { $0.value.deadline <= state.nowMS }
            for id in due.keys { state.sleepers[id] = nil }
            return due.values.map(\.continuation)
        }
        for continuation in woken { continuation.resume() }
    }

    private func sleep(until deadline: UInt64) async {
        let id = state.withLock { state in
            state.lastID += 1
            return state.lastID
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let waits = state.withLock { state in
                    guard !Task.isCancelled, deadline > state.nowMS else { return false }
                    state.sleepers[id] = (deadline, continuation)
                    return true
                }
                if !waits { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: id) }?.continuation.resume()
        }
    }
}
