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

    private func resolve(
        from sourceID: UUID16, objectID: UUID16, type: String = "test.Object", round: UUID16? = nil,
        nowMS: UInt32 = 1
    ) throws -> RuntimeInboundFrame {
        let route = try CoatyRoute.route(
            for: ProtocolRoutingKey(capability: .resolve, sourceID: sourceID, correlationID: round ?? correlationID),
            namespace: "links", profile: .coaty3JSON
        )
        let object = #"{"objectId":"\#(CoatyRoute.uuidString(objectID))","coreType":"CoatyObject","objectType":"\#(type)","name":"n"}"#
        return .profile(route: route, payload: Array(#"{"object":\#(object)}"#.utf8), nowMS: nowMS)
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

private extension ProtocolExecutor {
    var orderedResourcesReleased: Bool {
        orderedReaders.isEmpty && orderedDeadline == nil && orderedDeadlineTask == nil
            && links.openDiscovers.isEmpty && links.unsentRepetitions.isEmpty
    }

    // Observe retained publications without a link report or a subsequent
    // Discover, either of which could clean up an already closed request.
    func readerCacheBytes() -> Int {
        links.openDiscovers.values.reduce(0) { $0 + $1.publication.payload.count }
    }
}

extension AxolotyRuntimeLinkTests {
    @Test("L3 open Discover at teardown", arguments: ["stop", "close", "transport", "failure", "cancel"], [false, true])
    func scopedReaderRetirement(path: String, race: Bool) async throws {
        var builder = try RuntimeBuilder(identity: RuntimeIdentity(id: .zero, name: "linked"), namespace: "links")
        let strict = try builder.events(matching: .family(.channel), buffering: .fail(capacity: 1))
        defer { withExtendedLifetime(strict) {} }
        let runtime = AxolotyRuntime(
            definition: try builder.finish(), transport: transport, presence: RuntimePresenceEnvironment(clock: clock.clock)
        )
        try await runtime.start()
        let task = Task {
            try await runtime.collect(.discover(payload: Array("{}".utf8)), limit: 2, deadline: .now.advanced(by: .seconds(10)))
        }
        defer { task.cancel() }
        try await runtime.expectPublications(2, on: base)
        let segment = try #require(await base.publications().last?.route.split(separator: "/").last)
        let id = try #require(UUID16(parsing: String(segment)))
        let first = try resolve(from: firstHost, objectID: firstHost, round: id, nowMS: monotonicNowMS())
        #expect(await runtime.receive(first) == .accepted)
        #expect(await runtime.executor.readerCacheBytes() == 2)
        transport.report(1, hasNewLink: true)
        try await clock.waitForSleeper()
        let last = try resolve(from: secondHost, objectID: firstHost, round: id, nowMS: monotonicNowMS())
        async let lastReceipt: RuntimeReceipt = race ? runtime.receive(last) : .ignored
        switch path {
        case "stop": await runtime.stop()
        case "close": await runtime.close()
        case "transport": await base.reportFailure()
        case "failure":
            let route = "coaty/3/links/CHN:probe/\(CoatyRoute.uuidString(firstHost))"
            for value in 1...2 {
                let bytes = Array(#"{"privateData":{"n":\#(value)}}"#.utf8)
                _ = await runtime.receive(.profile(route: route, payload: bytes, nowMS: 7))
            }
        default: task.cancel()
        }
        let receipt = await lastReceipt
        let terminal = try await task.value
        if terminal.completion == .limitReached {
            #expect(race)
            #expect(receipt == .accepted)
            #expect(terminal.replies.map(\.context.sourceID) == [firstHost, secondHost])
        } else {
            #expect(terminal.completion == (path == "cancel" ? .cancelled : .disconnected))
        }
        if path == "cancel" {
            #expect(await runtime.state() == .running)
            // Characterize the gap. The payload and its answer cache remain
            // reachable until the pending repetition prunes closed requests.
            #expect(await runtime.executor.readerCacheBytes() == 2)
            clock.advance(by: 100)
            try await runtime.expectPublications(3, on: base)
            #expect(await base.publications().filter { $0.route.contains("/DSC/") }.count == 1)
        } else if path == "transport" {
            // Transport loss leaves the runtime available for a reconnect.
            // A pending link timer and its request can outlive the collector.
            try await waitUntil("transport interruption") { await runtime.state() == .reconnecting }
            #expect(await runtime.executor.readerCacheBytes() == 2)
            #expect(clock.sleeperCount == 1)
            await runtime.close()
        }
        try await waitUntil("link cleanup") {
            let bytes = await runtime.executor.readerCacheBytes()
            return bytes == 0 && clock.sleeperCount == 0
        }
        #expect(await runtime.scopeSnapshotForTesting().scopeIDs.isEmpty)
        #expect(await runtime.diagnosticsSnapshot().pendingRequests == 0)
        await runtime.close()
    }

    @Test("L4 a repeated open Discover can redeliver the 257th key")
    func scopedReaderCacheLimit() async throws {
        let runtime = try makeRuntime()
        try await runtime.start()
        try await runtime.observe(.family(.resolve), overflow: .lossSensitive(capacity: 2)) { stream in
            var events = stream.makeAsyncIterator()
            #expect(await runtime.request(discover()) == .accepted)
            try await runtime.expectPublications(2, on: base)
            var seen: Set<[UInt8]> = []
            var last = firstHost
            for index in 0...256 {
                last = try #require(UUID16(parsing: "00000000-0000-4000-8000-\(100_000_000_000 + index)"))
                #expect(await runtime.receive(try resolve(from: firstHost, objectID: last)) == .accepted)
                let event = try await nextValue(&events)
                #expect(event.context.sourceID == firstHost)
                #expect(seen.insert(event.value).inserted)
            }
            transport.report(1, hasNewLink: true)
            try await clock.waitForSleeper()
            clock.advance(by: 100)
            try await runtime.expectPublications(4, on: base)
            #expect(await runtime.receive(try resolve(from: firstHost, objectID: last)) == .accepted)
            let repeated = try await nextValue(&events)
            #expect(!seen.insert(repeated.value).inserted)
            #expect(seen.count == 257)
        }
        #expect(await runtime.cancel(correlationID: correlationID))
        // No repetition pending. A quiet borrowed runtime can hold this
        // request after cancellation even though its correlation retired.
        #expect(await runtime.executor.readerCacheBytes() == 2)
        await runtime.close()
        #expect(await runtime.executor.readerCacheBytes() == 0)
    }

    @Test("L5 type correction needs a new Discover after link repetition")
    func scopedReaderTypeCorrection() async throws {
        let runtime = try makeRuntime()
        try await runtime.start()
        #expect(await runtime.request(discover()) == .accepted)
        try await runtime.expectPublications(2, on: base)
        let wrong = try resolve(from: firstHost, objectID: secondHost, type: "other.Type")
        #expect(await runtime.receive(wrong) == .accepted)
        transport.report(1, hasNewLink: true)
        try await clock.waitForSleeper()
        clock.advance(by: 100)
        try await runtime.expectPublications(4, on: base)
        let valid = try resolve(from: firstHost, objectID: secondHost)
        #expect(await runtime.receive(valid) == .ignored)
        #expect(await runtime.cancel(correlationID: correlationID))
        let next = RuntimeRequest.discover(correlationID: secondHost, payload: Array("{}".utf8), timeoutMS: nil)
        #expect(await runtime.request(next) == .accepted)
        try await runtime.expectPublications(5, on: base)
        let corrected = try resolve(from: firstHost, objectID: secondHost, round: secondHost)
        #expect(await runtime.receive(corrected) == .accepted)
        let sends = await base.publications().filter { $0.route.contains("/DSC/") }.map(\.route)
        try #require(sends.count == 3)
        #expect(sends[0] == sends[1])
        #expect(sends[1] != sends[2])
        await runtime.close()
    }
}

extension AxolotyRuntimeLinkTests {
    @Test("An ordered Discover owns its clock and releases the link cache at its deadline")
    func orderedReaderDeadline() async throws {
        let runtime = try makeRuntime()
        try await runtime.start()
        try await runtime.withOrderedReader(objectTypes: ["test.Object"]) { reader in
            let round = try await reader.discover(payload: Array("{}".utf8), timeoutMS: 5_000)
            let start = try await reader.next()
            #expect(start?.change == .started(deadlineMS: 6_000))
            #expect(start?.round == round)
            try await runtime.expectPublications(2, on: base)
            try await clock.waitForSleeper()
            let segment = try #require(await base.publications().last?.route.split(separator: "/").last)
            let id = try #require(UUID16(parsing: String(segment)))
            #expect(await runtime.executor.readerCacheBytes() == 2)
            clock.advance(by: 4_999)
            let onTime = try resolve(from: firstHost, objectID: firstHost, round: id)
            #expect(await runtime.receive(onTime) == .accepted)
            clock.advance(by: 1)
            let late = try resolve(from: secondHost, objectID: firstHost, round: id)
            _ = await runtime.receive(late)
            let answer = try await reader.next()
            #expect(answer?.event?.context.sourceID == firstHost)
            #expect(answer?.commitMS == 5_999)
            #expect(answer?.event?.context.receiptTimeMS == 1)
            let result = try await reader.next()
            #expect(result?.change == .ended(.deadline))
            #expect(result?.round == round)
            #expect(await runtime.executor.readerCacheBytes() == 0)
            #expect(await runtime.diagnosticsSnapshot().pendingRequests == 0)
            let second = try await reader.discover(payload: Array("{}".utf8), timeoutMS: 100)
            try await clock.waitForSleeper()
            clock.advance(by: 100)
            #expect(try await reader.next()?.round == second)
            #expect(try await reader.next()?.change == .ended(.deadline))
        }
        #expect(await runtime.state() == .running)
        await runtime.close()
    }

    @Test("Ordered reader teardown releases the request and wins once, including racing a reply",
          .timeLimit(.minutes(1)), arguments: ["cancel", "stop", "fail", "reset", "gap", "exit"], [false, true])
    func orderedReaderTeardown(path: String, race: Bool) async throws {
        var builder = try RuntimeBuilder(identity: RuntimeIdentity(id: .zero, name: "linked"), namespace: "links")
        let strict = try builder.events(matching: .family(.channel), buffering: .fail(capacity: 1))
        defer { withExtendedLifetime(strict) {} }
        let runtime = AxolotyRuntime(
            definition: try builder.finish(), transport: transport, presence: RuntimePresenceEnvironment(clock: clock.clock)
        )
        try await runtime.start()
        try await runtime.withOrderedReader(
            objectTypes: ["test.Object"], limits: .init(batches: path == "gap" ? 1 : 4)
        ) { reader in
            let round = try await reader.discover(payload: Array("{}".utf8), timeoutMS: 5_000)
            try await runtime.expectPublications(2, on: base)
            let segment = try #require(await base.publications().last?.route.split(separator: "/").last)
            let id = try #require(UUID16(parsing: String(segment)))
            let first = try resolve(from: firstHost, objectID: firstHost, round: id)
            #expect(await runtime.receive(first) == .accepted)
            let last = try resolve(from: secondHost, objectID: firstHost, round: id)
            async let reply: RuntimeReceipt = race ? runtime.receive(last) : .ignored
            let expected: RuntimeOrderedReader.Change
            switch path {
            case "gap": expected = .gap(.batches)
            case "stop":
                await runtime.stop()
                expected = .stopped
            case "fail":
                let route = "coaty/3/links/CHN:probe/\(CoatyRoute.uuidString(firstHost))"
                for value in 1...2 {
                    let bytes = Array(#"{"privateData":{"n":\#(value)}}"#.utf8)
                    _ = await runtime.receive(.profile(route: route, payload: bytes, nowMS: 7))
                }
                expected = .failed
            case "reset":
                await base.reportFailure()
                try await waitUntil("transport interruption") { await runtime.state() == .reconnecting }
                expected = .interrupted
            case "cancel":
                #expect(await runtime.cancel(correlationID: id))
                expected = .ended(.cancelled)
                var marker = try await reader.next()
                while let value = marker, value.change != expected { marker = try await reader.next() }
                #expect(marker?.change == expected)
                #expect(marker?.round == round)
            default:
                _ = await reply
                return
            }
            _ = await reply
            if path != "cancel" {
                let marker = try await reader.next()
                #expect(marker?.change == expected)
                #expect(marker?.round == round)
                if path != "reset" { #expect(try await reader.next() == nil) }
            }
            #expect(await runtime.executor.readerCacheBytes() == 0)
        }
        try await waitUntil("ordered request retirement") {
            let bytes = await runtime.executor.readerCacheBytes()
            return bytes == 0 && clock.sleeperCount == 0
        }
        #expect(await runtime.executor.orderedResourcesReleased)
        #expect(await runtime.conformanceObservation().state.pendingCorrelationIDs.isEmpty)
        #expect(await runtime.diagnosticsSnapshot().pendingRequests == 0)
        await runtime.close()
    }
}

extension AxolotyRuntimeLinkTests {
    @Test("Timed reads share a sleeper and leave their registrations available during silence", .timeLimit(.minutes(1)))
    func orderedReaderTimedWait() async throws {
        let controlled = clock.clock
        let runtime = AxolotyRuntime(
            definition: try makeDefinition(), transport: transport,
            nowMS: controlled.nowMS, sleepUntilMS: controlled.sleepUntilMS
        )
        try await runtime.start()
        defer { await runtime.close() }
        let idle = await runtime.orderedReaderSnapshot()
        #expect(idle.registrations == 0)
        try await runtime.withOrderedReader(objectTypes: ["test.Object"]) { first in
            try await runtime.withOrderedReader(objectTypes: ["test.Object"]) { second in
                #expect(first.nowMS == 1_000)
                let a = Task { try await first.next(untilMS: 1_100) }
                let b = Task { try await second.next(untilMS: 1_200) }
                defer { a.cancel(); b.cancel() }
                try await waitUntil("both timed reads") {
                    await runtime.orderedReaderSnapshot().timedReads == 2 && clock.sleeperCount == 1
                }
                await #expect(throws: RuntimeOrderedReader.Failure.busy) { try await first.next() }
                clock.advance(by: 100)
                guard case .deadline = try await a.value else { Issue.record("expected first deadline"); return }
                let pending = await runtime.orderedReaderSnapshot()
                #expect(pending.timedReads == 1)
                #expect(pending.hasDeadlineTask)
                #expect(pending.registrations == 2)
                clock.advance(by: 100)
                guard case .deadline = try await b.value else { Issue.record("expected second deadline"); return }
                #expect(await runtime.orderedReaderSnapshot().hasDeadlineTask == false)
                let round = try await first.discover(payload: Array("{}".utf8), timeoutMS: 500)
                // Equality is late. A queued value still belongs to a later read.
                guard case .deadline = try await first.next(untilMS: 1_200) else {
                    Issue.record("same-tick start incorrectly consumed"); return
                }
                clock.advance(by: 2)
                guard case .batch(let start) = try await first.next(untilMS: 1_201) else {
                    Issue.record("lost earlier commit"); return
                }
                #expect(start.round == round)
                #expect(start.ordinal == 1)
                #expect(start.commitMS == 1_200)
            }
        }
        #expect(await runtime.orderedReaderSnapshot() == idle)
        try await waitUntil("reader clock quiescence") { clock.sleeperCount == 0 }
    }

    @Test("A read can wake between presence sweeps across a receipt clock wrap", .timeLimit(.minutes(1)))
    func orderedReaderTimedPresence() async throws {
        let controlled = clock.clock
        let start = UInt64(UInt32.max) - 2
        clock.advance(by: start - controlled.nowMS())
        let runtime = AxolotyRuntime(
            definition: try presenceBuilder().finish(), transport: TestTransport(wireProfile: .axoloty1CBOR),
            nowMS: controlled.nowMS, sleepUntilMS: controlled.sleepUntilMS
        )
        try await runtime.start()
        defer { await runtime.close() }
        try await runtime.withOrderedReader(objectTypes: ["coaty.IoSource"]) { reader in
            let wait = Task { try await reader.next(untilMS: start + 5) }
            defer { wait.cancel() }
            try await waitUntil("presence and reader timers") { clock.sleeperCount == 2 }
            clock.advance(by: 5)
            guard case .deadline = try await wait.value else {
                Issue.record("missing deadline across wrap")
                return
            }
            #expect(reader.nowMS == start + 5)
            #expect(clock.sleeperCount == 1)
            #expect(await runtime.orderedReaderSnapshot().hasDeadlineTask == false)
        }
    }

    @Test("A timed read does not retire Discover or consume a later answer",
          .timeLimit(.minutes(1)), arguments: [4_999, 5_000, 5_001])
    func orderedReaderReadBoundary(elapsed: Int) async throws {
        let runtime = try makeRuntime()
        try await runtime.start()
        defer { await runtime.close() }
        try await runtime.withOrderedReader(objectTypes: ["test.Object"]) { reader in
            let round = try await reader.discover(payload: Array("{}".utf8), timeoutMS: 10_000)
            _ = try await reader.next()
            try await runtime.expectPublications(2, on: base)
            let segment = try #require(await base.publications().last?.route.split(separator: "/").last)
            let id = try #require(UUID16(parsing: String(segment)))
            let wait = Task { try await reader.next(untilMS: 6_000) }
            defer { wait.cancel() }
            try await waitUntil("read suspended") { await runtime.orderedReaderSnapshot().timedReads == 1 }
            clock.advance(by: UInt64(elapsed))
            let answer = try resolve(from: firstHost, objectID: firstHost, round: id)
            try #require(await runtime.receive(answer) == .accepted)
            let result = try await wait.value
            switch result {
            case .batch(let batch):
                #expect(elapsed == 4_999)
                #expect(batch.round == round)
            case .deadline:
                #expect(elapsed >= 5_000)
                #expect(try await reader.next()?.round == round)
            case .end:
                Issue.record("timed read ended the attachment")
            }
            let snapshot = await runtime.orderedReaderSnapshot()
            #expect(snapshot.rounds == 1)
            #expect(snapshot.bytes == 2)
            #expect(snapshot.keys == 1)
            #expect(snapshot.repeatEntries == 1)
            #expect(snapshot.timedReads == 0)
            #expect(snapshot.batches == 0)
            #expect(snapshot.changes == 0)
        }
    }

    @Test("A timed read cancelled in silence retires the last timer", .timeLimit(.minutes(1)))
    func orderedReaderCancelTimedRead() async throws {
        let runtime = try makeRuntime()
        try await runtime.start()
        defer { await runtime.close() }
        let idle = await runtime.orderedReaderSnapshot()
        try await runtime.withOrderedReader(objectTypes: ["test.Object"]) { reader in
            let task = Task { try await reader.next(untilMS: 2_000) }
            try await clock.waitForSleeper()
            task.cancel()
            guard case .end = try await task.value else { Issue.record("expected cancelled read"); return }
            #expect(await runtime.orderedReaderSnapshot() == idle)
            try await waitUntil("cancelled sleeper") { clock.sleeperCount == 0 }
        }
    }
}

extension AxolotyRuntimeLinkTests {
    @Test("Report the repeat cache boundary and suppressed answers only to their round",
          .timeLimit(.minutes(1)), arguments: [true, false])
    func orderedReaderRepeatNotices(full: Bool) async throws {
        let runtime = try makeRuntime()
        try await runtime.start()
        defer { await runtime.close() }
        let baseline = await runtime.orderedReaderSnapshot()
        try await runtime.withOrderedReader(
            objectTypes: ["test.Object"], sourceID: firstHost, objectID: firstHost, limits: .init(keys: 1)
        ) { reader in
            let round = try await reader.discover(payload: Array("{}".utf8), timeoutMS: 5_000)
            _ = try await reader.next()
            try await runtime.expectPublications(2, on: base)
            let segment = try #require(await base.publications().last?.route.split(separator: "/").last)
            let id = try #require(UUID16(parsing: String(segment)))
            let key = RuntimeOrderedReader.Key(sourceID: firstHost, objectID: firstHost)
            if full {
                for index in 100...355 {
                    let other = try #require(UUID16(parsing: "33333333-1111-4111-8111-100000000\(index)"))
                    let reply = try resolve(from: other, objectID: firstHost, round: id)
                    try #require(await runtime.receive(reply) == .accepted)
                }
                let notice = try await reader.next()
                guard let batch = notice else {
                    Issue.record("missing full-cache notice")
                    return
                }
                #expect(batch.change == .repeatCacheFull)
                #expect(batch.round == round)
                #expect(batch.event == nil)
                #expect(await runtime.orderedReaderSnapshot().repeatEntries == 256)
            }
            let first = try resolve(from: firstHost, objectID: firstHost, type: full ? "test.Object" : "other", round: id)
            try #require(await runtime.receive(first) == .accepted)
            if full { #expect(try await reader.next()?.change == .answered(key)) }
            transport.report(1, hasNewLink: true)
            try await waitUntil("link and deadline timers") { clock.sleeperCount == 2 }
            clock.advance(by: 100)
            try await runtime.expectPublications(4, on: base)
            let repeated = try resolve(from: firstHost, objectID: firstHost, round: id)
            let receipt = await runtime.receive(repeated)
            #expect(receipt == (full ? .accepted : .ignored))
            await reader.finish(round: round)
            let next = try await reader.next()
            let expected: RuntimeOrderedReader.Change = full ? .answered(key) : .repeatSuppressed(key)
            try #require(next?.change == expected)
            #expect(next?.round == round)
            #expect(try await reader.next()?.change == .ended(.completed))
            #expect(await runtime.orderedReaderSnapshot().repeatEntries == 0)
        }
        #expect(await runtime.orderedReaderSnapshot() == baseline)
    }
}
