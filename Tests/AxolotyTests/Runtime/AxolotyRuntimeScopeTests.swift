// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire
import Foundation
import Synchronization
import Testing

private let peerA = "00000000-0000-4000-8000-00000000000a"
private let peerB = "00000000-0000-4000-8000-00000000000b"
private let callRequest = RuntimeScopedRequest<[UInt8]>.call(operation: "device.read", payload: Array("{}".utf8))

private func later() -> ContinuousClock.Instant {
    ContinuousClock.now.advanced(by: .seconds(20))
}

private func result(_ value: Int) -> [UInt8] {
    Array(#"{"result":\#(value)}"#.utf8)
}

/// Runs callers on their own queue, so a test can stall one without stalling
/// the cooperative pool.
actor StalledCaller {
    private final class Executor: SerialExecutor {
        private let queue = DispatchQueue(label: "scope.stalled-caller")
        func enqueue(_ job: consuming ExecutorJob) {
            let unowned = UnownedJob(job)
            queue.async { unowned.runSynchronously(on: self.asUnownedSerialExecutor()) }
        }
    }

    private let executor = Executor()
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    /// Collects one reply per source, stalling inside `accepting` until `gate` opens.
    func collectBySource(
        _ runtime: AxolotyRuntime, limit: Int, deadline: ContinuousClock.Instant, gate: Gate
    ) async throws -> RuntimeCollectedReplies<[UInt8]> {
        try await runtime.collect(callRequest, limit: limit, by: { $0.context.sourceID }, accepting: { _ in
            gate.pass()
            return true
        }, deadline: deadline)
    }

    /// Collects replies, stalling inside `accepting` until `gate` opens.
    func collect(
        _ runtime: AxolotyRuntime, limit: Int, deadline: ContinuousClock.Instant, gate: Gate
    ) async throws -> RuntimeCollectedReplies<[UInt8]> {
        try await runtime.collect(callRequest, limit: limit, accepting: { _ in
            gate.pass()
            return true
        }, deadline: deadline)
    }
}

private final class Flag: Sendable {
    private let state = Mutex(false)

    var isSet: Bool { state.withLock { $0 } }
    func set() { state.withLock { $0 = true } }
}

/// Blocks the first passer until opened.
final class Gate: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let state = Mutex<(entered: Bool, open: Bool)>((false, false))

    var entered: Bool { state.withLock { $0.entered } }

    func pass() {
        let wait = state.withLock { state in
            defer { state.entered = true }
            return !state.open
        }
        guard wait else { return }
        semaphore.wait()
        semaphore.signal()
    }

    func open() {
        state.withLock { $0.open = true }
        semaphore.signal()
    }
}

private struct ScopeFixture: Sendable {
    let transport: TestTransport
    let runtime: AxolotyRuntime
    /// Retained, because a released stream cannot overflow.
    let registeredStream: RuntimeEventStream?
    let strictStream: RuntimeEventStream?

    init(
        hosted: Bool, frames: Int = 64, bytes: Int = 128 * 1024 * 1024, stream: Int = 64,
        eventStreams: Int = 64, strictChannel: Bool = false, builderStream: Bool = false
    ) async throws {
        var capacities = try RuntimeCapacities(stream: stream, eventStreams: eventStreams)
        if hosted {
            capacities = RuntimeCapacities(
                hosted: try RuntimeHostedLimits(
                    maximumPayloadBytes: 4_096, maximumRetainedFrames: frames, maximumRetainedBytes: bytes
                ),
                base: capacities
            )
        }
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: capacities)
        strictStream = strictChannel
            ? try builder.events(matching: .family(.channel), buffering: .fail(capacity: 1))
            : nil
        registeredStream = builderStream
            ? try builder.events(matching: .family(.advertise), buffering: .dropOldest(capacity: 1))
            : nil
        transport = TestTransport()
        runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
    }

    /// The correlation segments of the published requests, once `count` were sent.
    func correlations(_ count: Int = 1, event: String = "CLL") async throws -> [String] {
        let transport = transport
        try await waitUntil("\(count) published requests") {
            await transport.publications().filter { routeEventType($0.route) == event }.count >= count
        }
        return await transport.publications()
            .filter { routeEventType($0.route) == event }
            .map { String($0.route.split(separator: "/").last ?? "") }
    }

    /// Delivers one reply and waits until the runtime processed it.
    func reply(_ correlation: String, from source: String = peerA, value: Int = 1, event: String = "RTN") async throws {
        let runtime = runtime
        let before = await runtime.diagnosticsSnapshot().responsesReceived
        await transport.deliver(.profile(
            route: "coaty/3/test/\(event)/\(source)/\(correlation)", payload: result(value), nowMS: monotonicNowMS()
        ))
        try await waitUntil("reply processed") { await runtime.diagnosticsSnapshot().responsesReceived > before }
    }

    func channel(_ value: Int, identifier: String = "probe") async {
        await transport.deliver(.profile(
            route: "coaty/3/test/CHN:\(identifier)/\(peerA)",
            payload: Array(#"{"privateData":{"n":\#(value)}}"#.utf8),
            nowMS: monotonicNowMS()
        ))
    }

    /// Delivers a Channel event whose payload is exactly `size` bytes.
    func channel(size: Int, identifier: String) async {
        let prefix = #"{"privateData":{"t":""#
        let suffix = #""}}"#
        let text = String(repeating: "x", count: size - prefix.utf8.count - suffix.utf8.count)
        await transport.deliver(.profile(
            route: "coaty/3/test/CHN:\(identifier)/\(peerA)",
            payload: Array((prefix + text + suffix).utf8),
            nowMS: monotonicNowMS()
        ))
    }

    /// Ends the only scope with the call its deadline timer makes.
    func expireScope() async throws {
        let ids = await runtime.scopeSnapshotForTesting().scopeIDs
        try #require(ids.count == 1)
        await runtime.expireScopeForTesting(ids[0])
        #expect(await runtime.scopeSnapshotForTesting().scopeIDs.isEmpty)
    }

    func expectRetired() async {
        let snapshot = await runtime.scopeSnapshotForTesting()
        #expect(snapshot.scopeIDs.isEmpty)
        #expect((snapshot.retention?.frames ?? 0) == 0)
        #expect((snapshot.retention?.bytes ?? 0) == 0)
        #expect(await runtime.diagnosticsSnapshot().pendingRequests == 0)
    }
}

private struct BodyFailure: Error {}

private func privateNumber(_ value: RuntimeEventValue) -> String {
    String(decoding: value.value, as: UTF8.self).filter(\.isNumber)
}

extension AxolotyRuntimeTests {
    @Test("first returns the accepted reply although an unwanted one arrives first", arguments: [false, true])
    func scopeFirst(hosted: Bool) async throws {
        let fixture = try await ScopeFixture(hosted: hosted)
        let runtime = fixture.runtime
        let wanted = try #require(UUID16(parsing: peerB))
        let call = Task {
            try await runtime.first(callRequest, accepting: { $0.context.sourceID == wanted }, deadline: later())
        }
        let correlation = try await fixture.correlations()[0]
        try await fixture.reply(correlation, from: peerA, value: 1)
        try await fixture.reply(correlation, from: peerB, value: 2)
        let reply = try await call.value
        #expect(reply.value == result(2))
        #expect(reply.context.sourceID == wanted)
        await fixture.expectRetired()
        let diagnostics = await runtime.diagnosticsSnapshot()
        #expect(diagnostics.cancelledRequests == 0)
        #expect(diagnostics.expiredRequests == 0)
        // The ledger slot is retired, so a late reply is refused.
        #expect(await runtime.receive(.profile(
            route: "coaty/3/test/RTN/\(peerA)/\(correlation)", payload: result(3), nowMS: monotonicNowMS()
        )) == .rejected(.protocol(.duplicate)))
        await runtime.close()
    }

    @Test("collect stops at its limit and reports the completion", arguments: [false, true])
    func scopeCollectLimit(hosted: Bool) async throws {
        let fixture = try await ScopeFixture(hosted: hosted)
        let runtime = fixture.runtime
        let call = Task { try await runtime.collect(callRequest, limit: 2, deadline: later()) }
        let correlation = try await fixture.correlations()[0]
        try await fixture.reply(correlation, value: 1)
        try await fixture.reply(correlation, value: 2)
        let collected = try await call.value
        #expect(collected.completion == .limitReached)
        #expect(try collected.replies.map { try $0.get() } == [result(1), result(2)])
        #expect(collected.droppedReplies == 0)
        await fixture.expectRetired()
        await runtime.close()
    }

    @Test("An answered collect keeps its request slot while raw Calls fill the ledger")
    func scopeKeepsAnsweredRequest() async throws {
        let fixture = try await ScopeFixture(hosted: false)
        let runtime = fixture.runtime
        let call = Task { try await runtime.collect(callRequest, limit: 2, deadline: later()) }
        let scoped = try await fixture.correlations()[0]
        try await fixture.reply(scoped, value: 1)
        for number in 1...70 {
            let correlation = "00000000-0000-4000-8000-000000000\(100 + number)"
            // The caller's clock is past the scope's deadline, which only the scope may enforce.
            try #require(await runtime.request(.call(
                correlationID: try #require(UUID16(parsing: correlation)), operation: "device.read",
                payload: Array("{}".utf8), timeoutMS: 60_000
            ), nowMS: monotonicNowMS() &+ 3_600_000) == .accepted, "Call \(number)")
            try await fixture.reply(correlation)
        }
        try await fixture.reply(scoped, value: 2)
        let collected = try await call.value
        #expect(collected.completion == .limitReached)
        #expect(try collected.replies.map { try $0.get() } == [result(1), result(2)])
        await runtime.close()
    }

    @Test("A later reply with a known key replaces the earlier one without consuming the limit")
    func scopeCollectByKey() async throws {
        let fixture = try await ScopeFixture(hosted: false)
        let runtime = fixture.runtime
        let call = Task {
            try await runtime.collect(callRequest, limit: 2, by: { $0.context.sourceID }, deadline: later())
        }
        let correlation = try await fixture.correlations()[0]
        try await fixture.reply(correlation, from: peerA, value: 1)
        try await fixture.reply(correlation, from: peerA, value: 2)
        try await fixture.reply(correlation, from: peerB, value: 3)
        let collected = try await call.value
        #expect(collected.completion == .limitReached)
        #expect(try collected.replies.map { try $0.get() } == [result(2), result(3)])
        await runtime.close()
    }

    @Test("An accepted failed reply makes first throw, and collect keeps it")
    func scopeReplyFailure() async throws {
        let fixture = try await ScopeFixture(hosted: false)
        let runtime = fixture.runtime
        let failing = RuntimeScopedRequest<Int>(
            capability: .call,
            operationName: "device.read",
            encode: { (_: WireCodec) throws(RuntimeRequestError) -> [UInt8] in Array("{}".utf8) },
            decode: { _, _ in .failure(.undecodable(reason: "nope")) }
        )
        let call = Task { try await runtime.first(failing, deadline: later()) }
        try await fixture.reply(try await fixture.correlations()[0])
        do {
            _ = try await call.value
            Issue.record("expected replyFailed")
        } catch let error as RuntimeRequestError {
            guard case .replyFailed(.undecodable(reason: "nope"), let context) = error else {
                Issue.record("unexpected \(error)")
                return
            }
            #expect(context.sourceID == UUID16(parsing: peerA))
        }
        let collect = Task { try await runtime.collect(failing, limit: 1, deadline: later()) }
        try await fixture.reply(try await fixture.correlations(2)[1])
        let collected = try await collect.value
        #expect(collected.replies.first?.result == .failure(.undecodable(reason: "nope")))
        await fixture.expectRetired()
        await runtime.close()
    }

    @Test("A deadline stops admission and still evaluates what is queued", arguments: [false, true])
    func scopeDeadlineDrains(hosted: Bool) async throws {
        let fixture = try await ScopeFixture(hosted: hosted)
        let runtime = fixture.runtime
        let gate = Gate()
        let caller = StalledCaller()
        let call = Task { try await caller.collect(runtime, limit: 8, deadline: later(), gate: gate) }
        let correlation = try await fixture.correlations()[0]
        try await fixture.reply(correlation, value: 1)
        try await waitUntil("caller stalled") { gate.entered }
        try await fixture.reply(correlation, value: 2)
        try await fixture.expireScope()
        gate.open()
        let collected = try await call.value
        #expect(collected.completion == .deadlineExpired)
        #expect(try collected.replies.map { try $0.get() } == [result(1), result(2)])
        #expect(await runtime.diagnosticsSnapshot().expiredRequests == 1)
        #expect(await runtime.diagnosticsSnapshot().cancelledRequests == 0)
        await fixture.expectRetired()
        await runtime.close()
    }

    @Test("Each external terminal path ends a request exactly once", arguments: [false, true], [
        "reconnect", "transportLoss", "stop", "close", "failure", "cancel", "expire"
    ])
    func scopeTerminalPaths(hosted: Bool, path: String) async throws {
        let fixture = try await ScopeFixture(hosted: hosted, strictChannel: path == "failure")
        let runtime = fixture.runtime
        let collect = Task { try await runtime.collect(callRequest, limit: 4, deadline: later()) }
        _ = try await fixture.correlations()
        let first = Task { try await runtime.first(callRequest, deadline: later()) }
        let correlations = try await fixture.correlations(2)
        switch path {
        case "reconnect": await runtime.reconnect()
        case "transportLoss": await fixture.transport.reportFailure()
        case "stop": await runtime.stop()
        case "close": await runtime.close()
        case "failure":
            await fixture.channel(1)
            await fixture.channel(2)
        case "cancel":
            for correlation in correlations {
                let id = try #require(UUID16(parsing: correlation))
                #expect(await runtime.cancel(correlationID: id))
            }
        default:
            #expect(await runtime.expire(nowMS: monotonicNowMS() &+ 120_000))
        }
        let expected: RuntimeCollectionCompletion
        let error: RuntimeRequestError
        switch path {
        case "cancel": (expected, error) = (.cancelled, .cancelled)
        case "expire": (expected, error) = (.deadlineExpired, .deadlineExpired)
        default: (expected, error) = (.disconnected, .disconnected)
        }
        #expect(try await collect.value.completion == expected)
        await #expect(throws: error) { _ = try await first.value }
        let diagnostics = await runtime.diagnosticsSnapshot()
        #expect(diagnostics.cancelledRequests == (path == "expire" ? 0 : 2))
        #expect(diagnostics.expiredRequests == (path == "expire" ? 2 : 0))
        await fixture.expectRetired()
        await runtime.close()
    }

    @Test("Task cancellation retires the request", arguments: [false, true])
    func scopeTaskCancellation(hosted: Bool) async throws {
        let fixture = try await ScopeFixture(hosted: hosted)
        let runtime = fixture.runtime
        let accepted = Flag()
        let collect = Task {
            try await runtime.collect(callRequest, limit: 4, accepting: { _ in
                accepted.set()
                return true
            }, deadline: later())
        }
        try await fixture.reply(try await fixture.correlations()[0])
        try await waitUntil("reply accepted") { accepted.isSet }
        let first = Task {
            try await runtime.first(callRequest, accepting: { _ in false }, deadline: later())
        }
        _ = try await fixture.correlations(2)
        collect.cancel()
        first.cancel()
        let collected = try await collect.value
        #expect(collected.completion == .cancelled)
        #expect(collected.replies.count == 1)
        await #expect(throws: RuntimeRequestError.cancelled) { _ = try await first.value }
        #expect(await runtime.diagnosticsSnapshot().cancelledRequests == 2)
        await fixture.expectRetired()
        await runtime.close()
    }

    @Test("A dual Update is matched on either wire ID and retired as one request", arguments: [0, 1])
    func scopeDualUpdate(index: Int) async throws {
        let fixture = try await ScopeFixture(hosted: false)
        let runtime = fixture.runtime
        let payload = Array((#"{"object":{"objectId":"66666666-6666-4666-8666-666666666666","#
            + #""coreType":"CoatyObject","objectType":"com.coaty.test.Scope","name":"scope"}}"#).utf8)
        let call = Task { try await runtime.first(.update(payload: payload), deadline: later()) }
        let correlations = try await fixture.correlations(2, event: "UPD")
        #expect(correlations.count == 2)
        #expect(await runtime.conformanceObservation().state.pendingCorrelationIDs.count == 2)
        await fixture.transport.deliver(.profile(
            route: "coaty/3/test/CPL/\(peerA)/\(correlations[index])", payload: payload, nowMS: monotonicNowMS()
        ))
        #expect(try await call.value.value == payload)
        #expect(await runtime.conformanceObservation().state.pendingCorrelationIDs.isEmpty)
        await fixture.expectRetired()
        await runtime.close()
    }

    @Test("Refused requests submit nothing")
    func scopePreSubmission() async throws {
        let fixture = try await ScopeFixture(hosted: false, stream: 4)
        let runtime = fixture.runtime
        for limit in [0, 5] {
            await #expect(throws: RuntimeRequestError.invalidLimit(maximum: 4)) {
                _ = try await runtime.collect(callRequest, limit: limit, deadline: later())
            }
        }
        await #expect(throws: RuntimeRequestError.deadlineExpired) {
            _ = try await runtime.first(callRequest, deadline: .now)
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await runtime.first(callRequest, deadline: later())
        }
        await #expect(throws: RuntimeRequestError.cancelled) { try await cancelled.value }
        let invalid = RuntimeRejection.invalidOperationName
        await #expect(throws: RuntimeRequestError.notAdmitted(RuntimeAdmissionError(receipt: .rejected(invalid)))) {
            _ = try await runtime.first(.call(operation: "a/b", payload: Array("{}".utf8)), deadline: later())
        }
        #expect(await fixture.transport.sentCount() == 0)
        await fixture.expectRetired()
        await runtime.close()
        let notRunning = RuntimeAdmissionError(receipt: .rejected(.notRunning(.closed)))
        await #expect(throws: RuntimeRequestError.notAdmitted(notRunning)) {
            _ = try await runtime.collect(callRequest, limit: 1, deadline: later())
        }
    }

    @Test("requireAdmission throws for every receipt but accepted")
    func scopeRequireAdmission() throws {
        try RuntimeReceipt.accepted.requireAdmission()
        for receipt in [RuntimeReceipt.ignored, .rejected(.capacityExceeded)] {
            #expect(throws: RuntimeAdmissionError(receipt: receipt)) { try receipt.requireAdmission() }
        }
    }

    @Test("A full request buffer drops new replies and counts them")
    func scopeDroppedReplies() async throws {
        let fixture = try await ScopeFixture(hosted: false, stream: 2)
        let runtime = fixture.runtime
        let gate = Gate()
        let caller = StalledCaller()
        let call = Task { try await caller.collect(runtime, limit: 2, deadline: later(), gate: gate) }
        let correlation = try await fixture.correlations()[0]
        try await fixture.reply(correlation, value: 1)
        try await waitUntil("caller stalled") { gate.entered }
        for value in 2...5 { try await fixture.reply(correlation, value: value) }
        gate.open()
        let collected = try await call.value
        #expect(try collected.replies.map { try $0.get() } == [result(1), result(2)])
        #expect(collected.droppedReplies == 2)
        await runtime.close()
    }

    @Test("A stalled hosted caller cannot exhaust ingress")
    func scopeStalledHostedCaller() async throws {
        let fixture = try await ScopeFixture(hosted: true, frames: 4)
        let runtime = fixture.runtime
        let gate = Gate()
        let caller = StalledCaller()
        let call = Task { try await caller.collect(runtime, limit: 8, deadline: later(), gate: gate) }
        let correlation = try await fixture.correlations()[0]
        try await fixture.reply(correlation, value: 1)
        try await waitUntil("caller stalled") { gate.entered }
        for value in 2...9 { try await fixture.reply(correlation, value: value) }
        #expect(await runtime.state() == .running)
        #expect(await runtime.scopeSnapshotForTesting().retention?.frames == 2)
        #expect(await runtime.diagnosticsSnapshot().ingressRetention?.frames == 2)
        try await fixture.expireScope()
        gate.open()
        let collected = try await call.value
        #expect(collected.replies.count == 3)
        #expect(collected.droppedReplies == 6)
        await fixture.expectRetired()
        #expect(await runtime.diagnosticsSnapshot().ingressRetention?.frames == 0)
        await runtime.close()
    }

    @Test("A late timer cannot end a newer scope")
    func scopeLateTimer() async throws {
        let fixture = try await ScopeFixture(hosted: false)
        let runtime = fixture.runtime
        let first = Task { try await runtime.first(callRequest, deadline: later()) }
        let firstCorrelation = try await fixture.correlations()[0]
        let oldID = try #require(await runtime.scopeSnapshotForTesting().scopeIDs.first)
        try await fixture.reply(firstCorrelation)
        _ = try await first.value
        let second = Task { try await runtime.first(callRequest, deadline: later()) }
        let secondCorrelation = try await fixture.correlations(2)[1]
        await runtime.expireScopeForTesting(oldID)
        let ids = await runtime.scopeSnapshotForTesting().scopeIDs
        #expect(ids.count == 1 && ids[0] > oldID)
        try await fixture.reply(secondCorrelation, value: 7)
        #expect(try await second.value.value == result(7))
        await runtime.close()
    }
}

extension AxolotyRuntimeTests {
    @Test("A lossy observation evicts the oldest events", arguments: [false, true], [1, 2])
    func scopeObserveLossy(hosted: Bool, capacity: Int) async throws {
        let fixture = try await ScopeFixture(hosted: hosted)
        let runtime = fixture.runtime
        let overflow: RuntimeObservationOverflow = capacity == 1 ? .latestValue : .lossy(capacity: capacity)
        let values = try await runtime.observe(.channel(identifier: "probe"), overflow: overflow) { stream in
            for value in 1...4 { await fixture.channel(value) }
            try await waitUntil("events dropped") {
                await runtime.diagnosticsSnapshot().dispatchSaturation == 4 - capacity
            }
            var iterator = stream.makeAsyncIterator()
            var values: [String] = []
            for _ in 0..<capacity { values.append(privateNumber(try await nextValue(&iterator))) }
            return values
        }
        #expect(values == (capacity == 1 ? ["4"] : ["3", "4"]))
        await fixture.expectRetired()
        await runtime.close()
    }

    @Test("A hosted budget smaller than a lossy buffer still keeps the newest event")
    func scopeObserveLossyBudget() async throws {
        let fixture = try await ScopeFixture(hosted: true, frames: 2)
        let runtime = fixture.runtime
        let value = try await runtime.observe(.channel(identifier: "probe"), overflow: .lossy(capacity: 8)) { stream in
            for value in 1...3 {
                await fixture.channel(value)
                try await waitUntil("frame handled") {
                    let dropped = await runtime.diagnosticsSnapshot().dispatchSaturation
                    let held = await runtime.scopeSnapshotForTesting().retention?.frames
                    return dropped == value - 1 && held == 1
                }
            }
            var iterator = stream.makeAsyncIterator()
            return privateNumber(try await nextValue(&iterator))
        }
        #expect(value == "3")
        await fixture.expectRetired()
        await runtime.close()
    }

    @Test("A loss-sensitive overflow ends only its own observation", arguments: [false, true])
    func scopeObserveLossSensitive(hosted: Bool) async throws {
        let fixture = try await ScopeFixture(hosted: hosted)
        let runtime = fixture.runtime
        let others = try await runtime.observe(.family(.channel), overflow: .lossy(capacity: 4)) { all in
            await #expect(throws: RuntimeObservationError.overflowed(capacity: 1)) {
                try await runtime.observe(.channel(identifier: "probe"), overflow: .lossSensitive(capacity: 1)) {
                    stream in
                    await fixture.channel(1)
                    await fixture.channel(2)
                    try await waitUntil("overflow") { await runtime.scopeSnapshotForTesting().scopeIDs.count == 1 }
                    var seen: [String] = []
                    for await value in stream { seen.append(privateNumber(value)) }
                    #expect(seen == ["1"])
                }
            }
            var iterator = all.makeAsyncIterator()
            return [privateNumber(try await nextValue(&iterator)), privateNumber(try await nextValue(&iterator))]
        }
        #expect(others == ["1", "2"])
        #expect(await runtime.state() == .running)
        await fixture.expectRetired()
        await runtime.close()
    }

    @Test("An observation survives a reconnect and finishes at stop", arguments: [false, true])
    func scopeObserveReconnect(hosted: Bool) async throws {
        let fixture = try await ScopeFixture(hosted: hosted)
        let runtime = fixture.runtime
        let selector = RuntimeEventSelector.channel(identifier: "probe")
        try await runtime.observe(selector, overflow: .lossy(capacity: 4)) { stream in
            // Attached second, so it receives each event after `stream` does.
            try await runtime.observe(selector, overflow: .lossy(capacity: 4)) { witness in
                await runtime.reconnect()
                var observed = witness.makeAsyncIterator()
                var iterator = stream.makeAsyncIterator()
                await fixture.channel(1)
                let first = try await nextValue(&iterator)
                let witnessedFirst = try await nextValue(&observed)
                #expect(privateNumber(first) == "1" && privateNumber(witnessedFirst) == "1")
                await fixture.channel(2)
                let witnessedSecond = try await nextValue(&observed)
                #expect(privateNumber(witnessedSecond) == "2")
                await runtime.stop()
                var rest: [String] = []
                for await value in stream { rest.append(privateNumber(value)) }
                #expect(rest == ["2"])
            }
        }
        await fixture.expectRetired()
        await runtime.close()
    }

    @Test("An observation attaches while the runtime reconnects")
    func scopeObserveWhileReconnecting() async throws {
        let fixture = try await ScopeFixture(hosted: false)
        let runtime = fixture.runtime
        await fixture.transport.blockNextStart()
        let reconnect = Task { await runtime.reconnect() }
        try await waitUntil("reconnect gated") { await fixture.transport.waitingForStart() }
        #expect(await runtime.state() == .reconnecting)
        try await runtime.observe(.channel(identifier: "probe"), overflow: .latestValue) { stream in
            await fixture.transport.releaseStart()
            await reconnect.value
            await fixture.channel(1)
            var iterator = stream.makeAsyncIterator()
            let value = try await nextValue(&iterator)
            #expect(privateNumber(value) == "1")
        }
        await fixture.expectRetired()
        await runtime.close()
    }

    @Test("observe rethrows the body's error and refuses a cancelled caller")
    func scopeObserveErrors() async throws {
        let fixture = try await ScopeFixture(hosted: false)
        let runtime = fixture.runtime
        await #expect(throws: BodyFailure.self) {
            try await runtime.observe(.family(.channel), overflow: .latestValue) { _ -> Void in
                throw BodyFailure()
            }
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await runtime.observe(.family(.channel), overflow: .latestValue) { _ -> Void in
                Issue.record("the body must not run")
            }
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        await fixture.expectRetired()
        await runtime.close()
    }

    @Test("A scope that cannot make room keeps its queued values")
    func scopeBudgetCompetition() async throws {
        // The scope share is 4,096 bytes.
        let fixture = try await ScopeFixture(hosted: true, bytes: 8_192)
        let runtime = fixture.runtime
        try await runtime.observe(.channel(identifier: "other"), overflow: .lossy(capacity: 4)) { _ in
            try await runtime.observe(.channel(identifier: "probe"), overflow: .lossy(capacity: 4)) { stream in
                await fixture.channel(size: 3_900, identifier: "other")
                await fixture.channel(size: 60, identifier: "probe")
                await fixture.channel(size: 60, identifier: "probe")
                // Needs both queued values gone.
                await fixture.channel(size: 150, identifier: "probe")
                try await waitUntil("two values evicted") {
                    await runtime.diagnosticsSnapshot().dispatchSaturation == 2
                }
                // Does not fit even with an empty queue.
                await fixture.channel(size: 300, identifier: "probe")
                try await waitUntil("new value dropped") {
                    await runtime.diagnosticsSnapshot().dispatchSaturation == 3
                }
                let retention = await runtime.scopeSnapshotForTesting().retention
                #expect(retention?.byteRejections == 1)
                #expect(retention?.frames == 2)
                var iterator = stream.makeAsyncIterator()
                let kept = try await nextValue(&iterator)
                #expect(kept.value.count == 150)
            }
        }
        await fixture.expectRetired()
        await runtime.close()
    }

    @Test("A reply lost to a full buffer leaves its key absent and is counted")
    func scopeDroppedRepliesByKey() async throws {
        let fixture = try await ScopeFixture(hosted: false, stream: 2)
        let runtime = fixture.runtime
        let gate = Gate()
        let caller = StalledCaller()
        let call = Task { try await caller.collectBySource(runtime, limit: 2, deadline: later(), gate: gate) }
        let correlation = try await fixture.correlations()[0]
        try await fixture.reply(correlation, from: peerA, value: 1)
        try await waitUntil("caller stalled") { gate.entered }
        try await fixture.reply(correlation, from: peerA, value: 2)
        try await fixture.reply(correlation, from: peerA, value: 3)
        try await fixture.reply(correlation, from: peerB, value: 4)
        try await fixture.expireScope()
        gate.open()
        let collected = try await call.value
        #expect(try collected.replies.map { try $0.get() } == [result(3)])
        #expect(collected.completion == .deadlineExpired)
        #expect(collected.droppedReplies == 1)
        await runtime.close()
    }

    @Test("Observations are refused when not running, over capacity or out of event streams")
    func scopeObserveAdmission() async throws {
        // The builder stream takes one of the two event streams.
        let fixture = try await ScopeFixture(hosted: false, stream: 2, eventStreams: 2, builderStream: true)
        let runtime = fixture.runtime
        for capacity in [0, 3] {
            await #expect(throws: RuntimeObservationError.notAdmitted(.capacityExceeded)) {
                try await runtime.observe(.family(.channel), overflow: .lossy(capacity: capacity)) { _ in }
            }
        }
        try await runtime.observe(.family(.channel), overflow: .latestValue) { _ -> Void in
            await #expect(throws: RuntimeObservationError.notAdmitted(.capacityExceeded)) {
                try await runtime.observe(.family(.channel), overflow: .latestValue) { _ in }
            }
        }
        await fixture.expectRetired()
        await runtime.close()
        await #expect(throws: RuntimeObservationError.notAdmitted(.notRunning(.closed))) {
            try await runtime.observe(.family(.channel), overflow: .latestValue) { _ in }
        }
    }
}

extension AxolotyRuntimeTests {
    private func stoppedRuntime() throws -> (AxolotyRuntime, TestTransport) {
        let transport = TestTransport()
        return (AxolotyRuntime(definition: try makeDefinition(), transport: transport), transport)
    }

    @Test("withRunning closes after success and after a thrown error")
    func scopeWithRunningExit() async throws {
        let (runtime, _) = try stoppedRuntime()
        let state = try await runtime.withRunning { await $0.state() }
        #expect(state == .running)
        #expect(await runtime.state() == .closed)

        let (throwing, _) = try stoppedRuntime()
        await #expect(throws: BodyFailure.self) {
            try await throwing.withRunning { _ -> Void in throw BodyFailure() }
        }
        #expect(await throwing.state() == .closed)
    }

    @Test("Cancelling withRunning cancels the body and still closes")
    func scopeWithRunningCancellation() async throws {
        let (runtime, _) = try stoppedRuntime()
        let task = Task {
            try await runtime.withRunning { running in
                _ = try await running.first(callRequest, deadline: later())
            }
        }
        try await waitUntil("request in flight") { await runtime.scopeSnapshotForTesting().scopeIDs.count == 1 }
        task.cancel()
        await #expect(throws: RuntimeRequestError.cancelled) { try await task.value }
        #expect(await runtime.state() == .closed)
    }

    @Test("An already cancelled caller never starts and still closes")
    func scopeWithRunningCancelledOnEntry() async throws {
        let (runtime, transport) = try stoppedRuntime()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await runtime.withRunning { _ in }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await transport.startCount() == 0)
        #expect(await runtime.state() == .closed)
    }

    @Test("A terminal failure cancels the body and is thrown")
    func scopeWithRunningFailure() async throws {
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "test")
        let strict = try builder.events(matching: .family(.channel), buffering: .fail(capacity: 1))
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        defer { withExtendedLifetime(strict) {} }
        let cancelled = Flag()
        do {
            try await runtime.withRunning { _ in
                for value in 1...2 {
                    await transport.deliver(.profile(
                        route: "coaty/3/test/CHN:probe/\(peerA)",
                        payload: Array(#"{"privateData":{"n":\#(value)}}"#.utf8),
                        nowMS: 1
                    ))
                }
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch is CancellationError {
                    cancelled.set()
                    throw CancellationError()
                }
            }
            Issue.record("expected the runtime failure")
        } catch let error as AxolotyError {
            guard case .runtime(code: .capacityExceeded, _) = error else {
                Issue.record("unexpected \(error)")
                return
            }
        }
        #expect(cancelled.isSet)
        #expect(await runtime.state() == .closed)
    }

    @Test("Cancellation during start closes the runtime without running the body")
    func scopeWithRunningCancelDuringStart() async throws {
        let (runtime, transport) = try stoppedRuntime()
        await transport.blockNextStart()
        await transport.blockNextStop()
        let ran = Flag()
        let task = Task { try await runtime.withRunning { _ in ran.set() } }
        try await waitUntil("start gated") { await transport.waitingForStart() }
        task.cancel()
        try await waitUntil("teardown gated") { await transport.waitingForStop() }
        await transport.releaseStart()
        try await waitUntil("superseded start stopped the transport") {
            await transport.lifecycle.filter { $0 == "stop" }.count == 2
        }
        await transport.releaseStop()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!ran.isSet)
        #expect(await runtime.state() == .closed)
    }

    @Test("Cancellation after a successful start closes without running the body")
    func scopeWithRunningCancelAfterStart() async throws {
        let (runtime, _) = try stoppedRuntime()
        let ran = Flag()
        let task = Task {
            try await runtime.withRunning(hooks: RuntimeStartHooks(afterStart: {
                withUnsafeCurrentTask { $0?.cancel() }
            })) { _ in ran.set() }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!ran.isSet)
        #expect(await runtime.state() == .closed)
    }

    @Test("A start failure closes the runtime and finishes diagnostics")
    func scopeWithRunningStartFailure() async throws {
        let transport = TestTransport(failing: .start)
        let runtime = AxolotyRuntime(definition: try makeDefinition(), transport: transport)
        let diagnostics = await runtime.diagnostics()
        // Holds the teardown that the failure schedules.
        await transport.blockNextStop()
        let task = Task { try await runtime.withRunning { _ in } }
        try await waitUntil("teardown gated") { await transport.waitingForStop() }
        await transport.releaseStop()
        await #expect(throws: AxolotyError.self) { try await task.value }
        #expect(await runtime.state() == .closed)
        try await withTimeout("diagnostics finished") {
            for await _ in diagnostics {}
        }
    }

    @Test("Cancelling a caller leaves another owner's runtime running", arguments: [false, true])
    func scopeWithRunningOtherOwner(cancelledOnEntry: Bool) async throws {
        let (runtime, _) = try stoppedRuntime()
        try await runtime.start()
        let task = Task {
            if cancelledOnEntry { withUnsafeCurrentTask { $0?.cancel() } }
            try await runtime.withRunning(hooks: RuntimeStartHooks(beforeStart: {
                withUnsafeCurrentTask { $0?.cancel() }
            })) { _ in }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        // A stop from the cancellation handler would be queued ahead of this.
        #expect(await runtime.state() == .running)
        await runtime.close()
    }

    @Test("withRunning leaves a runtime that another owner started")
    func scopeWithRunningAlreadyStarted() async throws {
        let (runtime, _) = try stoppedRuntime()
        try await runtime.start()
        await #expect(throws: AxolotyError.self) { try await runtime.withRunning { _ in } }
        #expect(await runtime.state() == .running)
        await runtime.close()
    }
}

extension AxolotyRuntimeTests {
    @Test("L2 one shared reservation for two paused readers")
    func scopedReaderSharedBudget() async throws {
        let fixture = try await ScopeFixture(hosted: true, frames: 2)
        let runtime = fixture.runtime
        try await runtime.observe(.family(.channel), overflow: .lossSensitive(capacity: 2)) { older in
            await #expect(throws: RuntimeObservationError.overflowed(capacity: 2)) {
                try await runtime.observe(.family(.channel), overflow: .lossSensitive(capacity: 2)) { newer in
                    await fixture.channel(size: 100, identifier: "probe")
                    try await waitUntil("newer reader detached") { await runtime.scopeSnapshotForTesting().scopeIDs.count == 1 }
                    let reservation = await runtime.scopeSnapshotForTesting().retention
                    #expect(reservation?.frames == 1)
                    #expect(reservation?.bytes == 100)
                    let allocation = await runtime.diagnosticsSnapshot().ingressRetention
                    #expect(allocation?.frames == 1)
                    #expect(allocation?.bytes == 100)
                    var iterator = newer.makeAsyncIterator()
                    #expect(await iterator.next() == nil)
                }
            }
            var iterator = older.makeAsyncIterator()
            let kept = try await nextValue(&iterator)
            #expect(kept.value.count == 100)
        }
        await fixture.expectRetired()
        await runtime.close()
    }
}

private struct KnownReply: Decodable {
    struct Metadata: Decodable {
        enum Version: Int, Decodable { case first = 1 }
        let version: Version
    }

    let privateData: Metadata
}

extension AxolotyRuntimeTests {
    @Test("W1 and W8 keep the announcement and both answer sources", arguments: [true, false])
    func scopedReaderProvenance(advertiseFirst: Bool) async throws {
        let fixture = try await ScopeFixture(hosted: false)
        let runtime = fixture.runtime
        let first = try #require(UUID16(parsing: peerA))
        let second = try #require(UUID16(parsing: peerB))
        func envelope(_ version: Int, _ label: String) -> [UInt8] {
            let object = #"{"objectId":"\#(peerA)","coreType":"CoatyObject","objectType":"test.Sample","name":"\#(label)"}"#
            return Array(#"{"object":\#(object),"privateData":{"version":\#(version),"future":42}}"#.utf8)
        }
        try await runtime.observe(.family(.advertise), overflow: .lossSensitive(capacity: 1)) { stream in
            let started = ContinuousClock.now
            let answers = Task {
                try await runtime.collect(.discover(payload: Array("{}".utf8)), limit: 2,
                                          by: { $0.context.sourceID }, deadline: later())
            }
            defer { answers.cancel() }
            let correlation = try await fixture.correlations(event: "DSC")[0]
            func reply(_ source: String, _ value: [UInt8]) async {
                let route = "coaty/3/test/RSV/\(source)/\(correlation)"
                #expect(await runtime.receive(.profile(route: route, payload: value, nowMS: monotonicNowMS())) == .accepted)
            }
            func announce() async {
                let route = "coaty/3/test/ADV:CoatyObject/\(peerA)"
                #expect(await runtime.receive(.profile(route: route, payload: envelope(1, "held"), nowMS: 7)) == .accepted)
            }
            if advertiseFirst { await announce() }
            await reply(peerA, envelope(1, "initial"))
            if !advertiseFirst { await announce() }
            await reply(peerA, envelope(1, "updated"))
            await reply(peerB, envelope(9, "conflict"))
            let result = try await answers.value
            #expect(result.completion == .limitReached)
            #expect(result.droppedReplies == 0)
            #expect(result.replies.map(\.context.sourceID) == [first, second])
            #expect(result.replies.allSatisfy { $0.context.isTracked == nil })
            let raw = try result.replies.map { try $0.get() }
            let projections = raw.map { try? JSONDecoder().decode(KnownReply.self, from: Data($0)) }
            #expect(projections.map { $0?.privateData.version.rawValue } == [1, nil])
            #expect(raw == [envelope(1, "updated"), envelope(9, "conflict")])
            var iterator = stream.makeAsyncIterator()
            let held = try await nextValue(&iterator)
            #expect(held.context.sourceID == first)
            #expect(held.context.isTracked == true)
            #expect(held.value == envelope(1, "held"))
            let bytes = raw.reduce(held.value.count) { $0 + $1.count }
            print("reader metrics advertiseFirst=\(advertiseFirst) elapsed=\(started.duration(to: .now)) payloadBytes=\(bytes)")
        }
        await fixture.expectRetired()
        await runtime.close()
    }
}
