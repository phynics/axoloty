// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Foundation
import Synchronization
import Testing
#if os(Linux)
import Glibc
#else
import Darwin
#endif

@testable import Axoloty
@testable import AxolotyProtocolTraceTestSupport
import AxolotyWire
@testable import AxolotyZenoh
import AxolotyZenohCore

private let faultPayloadSizes = [64 * 1024, 512 * 1024]
/// Above the 11 seconds of an idle session: a stuck send delays the report.
private let lossLimit = Duration.seconds(45)

/// A router that stops reading, or dies, while a runtime sends.
///
/// Each test has its own router. The time limits are wide, and the measured
/// times are printed.
extension ZenohLiveIntegrationTests {
    @Test("a stalled router is a lost connection, and the runtime recovers when it continues",
          .timeLimit(.minutes(2)), arguments: faultPayloadSizes)
    func stalledRouterLossAndRecovery(size: Int) async throws {
        try await withFaultFixture { fixture in
            fixture.router.stall()
            let stalled = ContinuousClock.now
            let before = try await fixture.publishUntilStuck(size: size)
            #expect(await eventually(timeout: lossLimit) { await fixture.runtime.state() == .reconnecting })
            let loss = ContinuousClock.now - stalled
            let after = try await fixture.publish(numbers: 10_000..<10_008, size: size)

            fixture.router.resume()
            let resumed = ContinuousClock.now
            #expect(await eventually(timeout: .seconds(30)) { await fixture.runtime.state() == .running })
            let recovery = ContinuousClock.now - resumed
            try await fixture.expectSentOnceAfterRecovery(after, size: size)
            print("""
            ZENOH_FAULT stall size=\(size) accepted=\(before.count) loss=\(loss) recovery=\(recovery) \
            slow=\(fixture.session.slowPublishes(since: stalled)) \(fixture.lossReport(before: before, after: after))
            """)
            await fixture.expectReportedLoss(before)
        }
    }

    @Test("stop returns while a send to a stalled router is stuck",
          .timeLimit(.minutes(2)), arguments: faultPayloadSizes)
    func stopDuringStalledSend(size: Int) async throws {
        try await withFaultFixture { fixture in
            fixture.router.stall()
            _ = try await fixture.publishUntilStuck(size: size)
            let start = ContinuousClock.now
            await fixture.runtime.stop()
            let elapsed = ContinuousClock.now - start
            print("ZENOH_FAULT stop size=\(size) elapsed=\(elapsed) slow=\(fixture.session.slowPublishes(since: start))")
            #expect(elapsed < .seconds(25))
            #expect(await fixture.runtime.state() == .stopped)
        }
    }

    @Test("a stalled router is found without traffic", .timeLimit(.minutes(2)))
    func idleStalledRouterLoss() async throws {
        try await withFaultFixture { fixture in
            fixture.router.stall()
            let stalled = ContinuousClock.now
            #expect(await eventually(timeout: lossLimit) { await fixture.runtime.state() == .reconnecting })
            print("ZENOH_FAULT idle loss=\(ContinuousClock.now - stalled)")
            fixture.router.resume()
            #expect(await eventually(timeout: .seconds(30)) { await fixture.runtime.state() == .running })
            try await fixture.expectDelivery(number: 20_000)
        }
    }

    /// Zenoh waits 5 seconds for the router. A shorter stall loses nothing. In a
    /// longer one Zenoh closes the connection, but the router can return before
    /// the binding finds that it was away.
    @Test("a stall loses no small payload without a report", .timeLimit(.minutes(2)), arguments: [2, 8])
    func smallPayloadDuringStall(seconds: Int) async throws {
        try await withFaultFixture { fixture in
            fixture.router.stall()
            let start = ContinuousClock.now
            // Large messages fill most of the network buffers. So fewer small ones
            // wait, and they fit in the queue of the recorder after the stall.
            var accepted = try await fixture.publish(numbers: 0..<4, size: 512 * 1024)
            while accepted.count < 8_000, ContinuousClock.now - start < .seconds(seconds) {
                if try await fixture.publish(number: accepted.count, size: 2_000) { accepted.append(accepted.count) }
            }
            let elapsed = ContinuousClock.now - start
            try await Task.sleep(until: start + .seconds(seconds))
            fixture.router.resume()
            #expect(await eventually(timeout: .seconds(30)) { await fixture.runtime.state() == .running })
            try await fixture.restoreRecorder()
            try await fixture.expectDelivery(number: 20_000)
            print("""
            ZENOH_FAULT small stall=\(seconds)s accepted=\(accepted.count) in=\(elapsed) \
            longestPublish=\(fixture.session.longestPublish) \
            longestPumpGap=\(fixture.session.longestPumpGap) \(fixture.lossReport(before: accepted, after: []))
            """)
            await fixture.expectReportedLoss(accepted)
            #expect(fixture.duplicates.isEmpty)
            // The binding receives while a send waits.
            #expect(fixture.session.longestPumpGap < .seconds(2))
        }
    }

    @Test("a router that dies during a send ends open Calls and never repeats them",
          .timeLimit(.minutes(2)), arguments: faultPayloadSizes)
    func routerRestartDuringSend(size: Int) async throws {
        try await withFaultFixture(withResponder: true) { fixture in
            let runtime = fixture.runtime
            func call(_ operation: String) -> Task<Void, any Error> {
                Task {
                    _ = try await runtime.first(
                        RuntimeScopedRequest<[UInt8]>.call(
                            operation: operation, payload: TracePayloadCBOR.encode(#"{"parameters":{}}"#)
                        ),
                        deadline: .now + .seconds(90)
                    )
                }
            }
            let open = call("first")
            try await waitFor("the handler of the open Call") { fixture.calls.count(of: "first") == 1 }

            fixture.router.stall()
            let before = try await fixture.publishUntilStuck(size: size)
            let waiting = call("second")
            #expect(await eventually { await runtime.diagnosticsSnapshot().pendingRequests == 2 })
            try await fixture.killRouter()
            #expect(await eventually(timeout: lossLimit) { await runtime.state() == .reconnecting })
            await #expect(throws: RuntimeRequestError.disconnected) { try await open.value }
            await #expect(throws: RuntimeRequestError.disconnected) { try await waiting.value }
            let after = try await fixture.publish(numbers: 10_000..<10_008, size: size)

            try fixture.router.start()
            #expect(await eventually(timeout: .seconds(30)) { await runtime.state() == .running })
            try await fixture.expectSentOnceAfterRecovery(after, size: size)
            print("ZENOH_FAULT restart size=\(size) \(fixture.lossReport(before: before, after: after))")
            await fixture.expectReportedLoss(before)
            #expect(fixture.calls.count(of: "first") == 1)
            #expect(fixture.calls.count(of: "second") == 0)
        }
    }

    /// The C poll function reports no transport error, so the test injects one.
    @Test("a receive error when the router returns needs a reconnect", .timeLimit(.minutes(2)))
    func receiveErrorWhenRouterReturns() async throws {
        try await withFaultFixture { fixture in
            try await fixture.killRouter()
            #expect(await eventually(timeout: lossLimit) { await fixture.runtime.state() == .reconnecting })
            let failures = await fixture.runtime.diagnosticsSnapshot().transportFailures
            fixture.session.failFirstPollAfterRouterReturn()
            try fixture.router.start()
            #expect(await eventually(timeout: .seconds(30)) {
                await fixture.runtime.diagnosticsSnapshot().transportFailures == failures + 1
            })
            try await Task.sleep(for: .milliseconds(500))
            #expect(await fixture.runtime.state() == .reconnecting)

            await fixture.runtime.reconnect()
            #expect(await fixture.runtime.state() == .running)
            try await fixture.expectDelivery(number: 20_000)
            // The binding under test must also receive again.
            let events = fixture.received
            try await fixture.expectReceive(events)
        }
    }

    private func withFaultFixture(
        withResponder: Bool = false, _ operation: (RouterFaultFixture) async throws -> Void
    ) async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AXOLOTY_ZENOH_LIVE_ROUTER"])
        let endpoint = "tcp/127.0.0.1:\(try findUnusedLoopbackPort())"
        let fixture = try RouterFaultFixture(
            suite: self, router: FaultyRouter {
                try startDedicatedRouter(at: path, endpoint: endpoint)
            }, endpoint: endpoint, hasResponder: withResponder
        )
        do {
            try await fixture.start()
            try await operation(fixture)
            // After a long wait, Zenoh can deliver a message with other bytes in it.
            #expect(fixture.damagedArrivals == 0)
        } catch {
            await fixture.stop()
            throw error
        }
        await fixture.stop()
    }
}

/// A runtime that sends, and a binding that records what arrives.
private final class RouterFaultFixture: Sendable {
    let suite: ZenohLiveIntegrationTests
    let router: FaultyRouter
    let session: ObservingZenohSession
    let runtime: AxolotyRuntime
    let calls = CallRecorder()
    let received: RuntimeEventStream
    private let recorder = LiveFrameRecorder()
    private let recorderCounters = RuntimeTransportDiagnostics()
    private let recorderQueueWasFull = Mutex(false)
    private let recorderBinding: ZenohBinding
    private let responder: AxolotyRuntime?
    private let namespace = "fault-\(UUID().uuidString.lowercased())"
    private static let peer = "00000000-0000-4000-8000-000000000001"

    init(suite: ZenohLiveIntegrationTests, router: FaultyRouter, endpoint: String, hasResponder: Bool) throws {
        self.suite = suite
        self.router = router
        let limit = 1024 * 1024
        session = ObservingZenohSession()
        let configuration = try ZenohBindingConfiguration(connectEndpoints: [endpoint], maximumPayloadBytes: limit)
        let capacities = RuntimeCapacities(
            hosted: try RuntimeHostedLimits(maximumPayloadBytes: limit), base: try RuntimeCapacities()
        )
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: namespace, capacities: capacities)
        received = try builder.events(matching: .channel(identifier: "back"), buffering: .dropOldest(capacity: 4))
        runtime = AxolotyRuntime(
            definition: try builder.finish(), transport: ZenohBinding(configuration: configuration, session: session)
        )
        // It empties its queue often, because a router sends everything that
        // waited in a stall at once.
        recorderBinding = ZenohBinding(
            configuration: configuration, session: ZenohFacadeSession(), receivePumpIntervalNanoseconds: 1_000_000
        )
        guard hasResponder else {
            responder = nil
            return
        }
        var responding = try RuntimeBuilder(
            sourceID: try #require(UUID16(parsing: Self.peer)), namespace: namespace, capacities: capacities
        )
        let calls = calls
        for operation in ["first", "second"] {
            _ = try responding.respond(to: .call(operation: operation)) { _ in
                await calls.recordAndHold(operation)
                return .noResponse
            }
        }
        responder = AxolotyRuntime(
            definition: try responding.finish(), transport: ZenohBinding(configuration: configuration)
        )
    }

    func start() async throws {
        try router.start()
        try await Task.sleep(for: .milliseconds(300))
        await recorderBinding.setDiagnostics(recorderCounters)
        await recorderBinding.setFailureHandler { [weak self] failure in
            if failure.code == .capacityExceeded { self?.recorderQueueWasFull.withLock { $0 = true } }
        }
        try await startRecorder()
        try await responder?.start()
        try await runtime.start()
        try await expectDelivery(number: 30_000)
        try await expectReceive(received)
    }

    private func startRecorder() async throws {
        let recorder = recorder
        try await recorderBinding.start { frame in recorder.append(frame) }
        try await recorderBinding.activateProfileInterest(namespace: namespace)
    }

    /// Waits until no more messages arrive, and starts the recording binding
    /// again if its receive queue was full. A runtime reconnects by itself then,
    /// but a binding alone receives nothing more.
    func restoreRecorder() async throws {
        var count = -1
        while count != arrived.count {
            count = arrived.count
            try await Task.sleep(for: .milliseconds(500))
        }
        guard recorderQueueWasFull.withLock({ $0 }) else { return }
        await recorderBinding.stop()
        try await startRecorder()
    }

    func killRouter() async throws {
        // Foundation can block indefinitely in waitUntilExit() after SIGKILL
        // of a stopped process on macOS. Keep the test deadline effective.
        guard let killed = router.kill() else { return }
        try await suite.waitForProcessExit(killed, description: "the killed router to exit")
    }

    func stop() async {
        // A stuck send ends only when the router reads or dies.
        do { try await killRouter() } catch { Issue.record(error) }
        calls.release()
        await runtime.close()
        await responder?.close()
        await recorderBinding.stop()
    }

    /// Publishes until one send has waited for a second and at least eight
    /// accepted messages wait behind it.
    ///
    /// - Returns: The numbers of the accepted messages.
    func publishUntilStuck(size: Int) async throws -> [Int] {
        var accepted: [Int] = []
        let base = session.finishedPublishes
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            let waiting = accepted.count - (session.finishedPublishes - base)
            if waiting < 9 {
                if try await publish(number: accepted.count, size: size) { accepted.append(accepted.count) }
            } else if let open = session.openPublish, ContinuousClock.now - open >= .seconds(1) {
                return accepted
            } else {
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        throw ZenohLiveTestFailure.timeout("a stuck send of \(size) bytes")
    }

    func publish(numbers: Range<Int>, size: Int) async throws -> [Int] {
        for number in numbers { #expect(try await publish(number: number, size: size)) }
        return Array(numbers)
    }

    /// - Returns: `false` when the send queue is full.
    func publish(number: Int, size: Int) async throws -> Bool {
        let receipt = await runtime.publish(.channel(identifier: "fault", payload: payload(number, size: size)))
        switch receipt {
        case .accepted: return true
        case .rejected(.capacityExceeded):
            try await Task.sleep(for: .milliseconds(1))
            return false
        default: throw ZenohLiveTestFailure.timeout("an accepted message, got \(receipt)")
        }
    }

    func expectSentOnceAfterRecovery(_ numbers: [Int], size: Int) async throws {
        try await expectDelivery(number: 20_000)
        let sent = session.publishedNumbers
        for number in numbers { #expect(sent.filter { $0 == number }.count == 1) }
        #expect(duplicates.isEmpty)
    }

    /// Publishes one message until the recorder has it. A message can get lost
    /// while Zenoh still restores the subscription.
    func expectDelivery(number: Int) async throws {
        try await suite.publishUntil("message \(number)", receive: { self.arrived.contains(number) }) {
            _ = try await self.publish(number: number, size: 1_024)
        }
    }

    func expectReceive(_ events: RuntimeEventStream) async throws {
        let route = "axoloty/1/\(namespace)/CHN:back/\(Self.peer)"
        let sending = Task {
            while !Task.isCancelled {
                try await recorderBinding.perform(.publish(RuntimeOutboundMessage(
                    route: route, payload: payload(1, size: 1_024)
                )))
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        defer { sending.cancel() }
        let receiving = Task {
            for await _ in events { return true }
            return false
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            receiving.cancel()
        }
        #expect(await receiving.value, "the runtime receives nothing")
        timeout.cancel()
    }

    /// The runtime reports at least the messages that were lost with the
    /// connection. Messages from after the recovery do not belong here: they reach
    /// the router, but the recorder can still be without a connection.
    func expectReportedLoss(_ numbers: [Int]) async {
        let arrived = Set(arrived)
        let lost = numbers.filter { !arrived.contains($0) }.count
        guard !recorderQueueWasFull.withLock({ $0 }) else {
            print("ZENOH_FAULT report lost=\(lost), not compared: the queue of the recorder was full")
            return
        }
        _ = await suite.eventually { await runtime.diagnosticsSnapshot().possiblyLostFrames >= UInt64(lost) }
        let snapshot = await runtime.diagnosticsSnapshot()
        let reported = snapshot.possiblyLostFrames
        print("ZENOH_FAULT report lost=\(lost) possiblyLost=\(reported) failures=\(snapshot.transportFailures)")
        #expect(reported >= UInt64(lost))
    }

    var duplicates: [Int] {
        // The probes repeat on purpose.
        Dictionary(grouping: arrived.filter { $0 < 20_000 }, by: { $0 }).filter { $0.value.count > 1 }.keys.sorted()
    }

    func lossReport(before: [Int], after: [Int]) -> String {
        let arrived = Set(arrived)
        let lost = before.filter { !arrived.contains($0) }
        let lostAfter = after.filter { !arrived.contains($0) }
        return "lostBefore=\(lost.count)/\(before.count) lostAfter=\(lostAfter.count)/\(after.count) "
            + "handedToZenoh=\(session.publishedNumbers.count) "
            + "receiverDrops=\(recorderCounters.snapshot().receiveDrops)"
    }

    private var arrived: [Int] { arrivedPayloads.map(faultNumber) }

    /// How many messages arrived with other bytes than the runtime sent.
    var damagedArrivals: Int {
        arrivedPayloads.filter { arrived in
            // `payload(_:size:)` can be two bytes shorter than its size.
            ![0, 2].contains { payload(faultNumber(arrived), size: arrived.count + $0) == arrived }
        }.count
    }

    private var arrivedPayloads: [[UInt8]] {
        recorder.snapshot().compactMap { frame in
            guard case .profile(let route, let payload, _) = frame, route.contains("/CHN:fault/") else { return nil }
            return payload
        }
    }

    /// A Channel payload of about `size` bytes that ends in `number`.
    private func payload(_ number: Int, size: Int) -> [UInt8] {
        // The profile accepts only the shortest encoding of a length.
        let blob = size - 24
        let length: [UInt8] = blob <= 0xFFFF
            ? [0x59] + [8, 0].map { UInt8(truncatingIfNeeded: blob >> $0) }
            : [0x5A] + [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: blob >> $0) }
        return [0xA1, 0x6B] + Array("privateData".utf8) + [0xA1, 0x64] + Array("blob".utf8) + length
            + [UInt8](repeating: 0x61, count: blob - 4)
            + [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: number >> $0) }
    }
}

private func faultNumber(_ payload: [UInt8]) -> Int { payload.suffix(4).reduce(0) { $0 << 8 | Int($1) } }

/// Calls the façade and records each publish. Tests read the record from here
/// while a publish is stuck.
// @unchecked: the binding keeps the rules of the façade, and a mutex guards the record.
private final class ObservingZenohSession: ZenohBindingSession, @unchecked Sendable {
    private struct Record {
        var numbers: [Int] = []
        var finished = 0
        var open: ContinuousClock.Instant?
        var longest = Duration.zero
        var slow: [(start: ContinuousClock.Instant, duration: Duration)] = []
        var lastPump: ContinuousClock.Instant?
        var longestPumpGap = Duration.zero
        var failsAfterReturn = false
        var failsNextPoll = false
    }

    private let base = ZenohFacadeSession()
    private let record = Mutex(Record())

    var publishedNumbers: [Int] { record.withLock { $0.numbers } }
    var finishedPublishes: Int { record.withLock { $0.finished } }
    /// When the publish that runs now began.
    var openPublish: ContinuousClock.Instant? { record.withLock { $0.open } }
    var longestPublish: Duration { record.withLock { $0.longest } }

    /// The longest time between two runs of the receive pump.
    var longestPumpGap: Duration { record.withLock { $0.longestPumpGap } }

    /// The start and duration of each publish that took over 100 ms.
    func slowPublishes(since origin: ContinuousClock.Instant) -> String {
        record.withLock { $0.slow.map { "\(origin.duration(to: $0.start))+\($0.duration)" }.joined(separator: ",") }
    }

    func failFirstPollAfterRouterReturn() { record.withLock { $0.failsAfterReturn = true } }

    func open(configuration: ZenohBindingConfiguration) -> ZenohResult { base.open(configuration: configuration) }

    func close() -> ZenohResult { base.close() }

    func publish(route: [UInt8], payload: [UInt8]) -> ZenohResult {
        let start = ContinuousClock.now
        record.withLock {
            $0.open = start
            $0.numbers.append(faultNumber(payload))
        }
        let result = base.publish(route: route, payload: payload)
        record.withLock {
            $0.open = nil
            $0.finished += 1
            let duration = ContinuousClock.now - start
            $0.longest = max($0.longest, duration)
            if duration > .milliseconds(100) { $0.slow.append((start, duration)) }
        }
        return result
    }

    func subscribe(route: [UInt8]) throws(AxolotyError) -> Int { try base.subscribe(route: route) }
    func unsubscribe(_ subscription: Int) -> ZenohResult { base.unsubscribe(subscription) }

    func poll(_ subscription: Int, into storage: inout ZenohFrameStorage) -> ZenohPollResult {
        let fails = record.withLock { record in
            defer { record.failsNextPoll = false }
            return record.failsNextPoll
        }
        return fails ? .result(.transportError) : base.poll(subscription, into: &storage)
    }

    func connectedRouterCount() -> ZenohRouterCountResult {
        record.withLock {
            let now = ContinuousClock.now
            if let last = $0.lastPump { $0.longestPumpGap = max($0.longestPumpGap, now - last) }
            $0.lastPump = now
        }
        let result = base.connectedRouterCount()
        if case .count(let count) = result, count > 0 {
            record.withLock { record in
                guard record.failsAfterReturn else { return }
                record.failsAfterReturn = false
                record.failsNextPoll = true
            }
        }
        return result
    }

    func lostRouterCount() -> UInt32 { base.lostRouterCount() }
    func memoryStats() -> ZenohSessionMemoryStats? { base.memoryStats() }
}

/// A router process that a test can stall, continue, kill and start again.
private final class FaultyRouter: Sendable {
    private let launch: @Sendable () throws -> Process
    private let process = Mutex<Process?>(nil)

    init(launch: @escaping @Sendable () throws -> Process) {
        self.launch = launch
    }

    func start() throws {
        let router = try launch()
        process.withLock { $0 = router }
    }

    /// Stops the router, and kills it after 75 seconds. A stuck send ignores
    /// the cancellation of a test, so without this a failed test would hang.
    func stall() {
        guard let pid = process.withLock({ $0?.processIdentifier }) else { return }
        send(SIGSTOP)
        DispatchQueue.global().asyncAfter(deadline: .now() + 75) { [weak self] in
            self?.kill(matching: pid)
        }
    }

    func resume() { send(SIGCONT) }

    @discardableResult
    func kill(matching pid: Int32? = nil) -> Process? {
        process.withLock { current in
            guard let router = current, pid == nil || router.processIdentifier == pid else { return nil }
            current = nil
            send(SIGKILL, to: router)
            return router
        }
    }

    private func send(_ signal: Int32) {
        process.withLock { router in
            if let router { send(signal, to: router) }
        }
    }

    private func send(_ signal: Int32, to router: Process) {
        guard router.isRunning else { return }
        #if os(Linux)
        _ = Glibc.kill(router.processIdentifier, signal)
        #else
        _ = Darwin.kill(router.processIdentifier, signal)
        #endif
    }

    deinit { kill() }
}

/// Counts the Calls of a responder and keeps each handler open.
private final class CallRecorder: Sendable {
    private let counts = Mutex<[String: Int]>([:])
    private let gate = AsyncStream<Void>.makeStream()

    func count(of operation: String) -> Int { counts.withLock { $0[operation, default: 0] } }
    func release() { gate.continuation.finish() }

    func recordAndHold(_ operation: String) async {
        counts.withLock { $0[operation, default: 0] += 1 }
        for await _ in gate.stream {}
    }
}
#endif
