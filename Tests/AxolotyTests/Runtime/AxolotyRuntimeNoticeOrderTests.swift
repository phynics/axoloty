// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Dispatch
import Synchronization
import Testing
@testable import Axoloty
import AxolotyTestSupport

/// Keeps an executor busy, so tasks that reach it have to wait.
private final class ExecutorHold: Sendable {
    private let active = Mutex(false)
    private let end = DispatchSemaphore(value: 0)

    var isActive: Bool { active.withLock { $0 } }

    func block() {
        active.withLock { $0 = true }
        _ = end.wait(timeout: .now() + 5)
    }

    func release() { end.signal() }
}

private extension ProtocolExecutor {
    func stayBusy(_ hold: ExecutorHold) { hold.block() }

    /// The loss is processed and nothing restores the session.
    var waitsForRecovery: Bool { state == .reconnecting && outboundTask == nil && !isRestoringSession }
}

private let lostConnection = RuntimeTransportFailure(code: .brokerUnavailable, detail: "lost")

private func startedRuntime(_ transport: TestTransport, recoveredOnce: Bool = false) async throws -> AxolotyRuntime {
    let runtime = AxolotyRuntime(definition: try makeDefinition(), transport: transport)
    try await runtime.start()
    guard recoveredOnce else { return runtime }
    await transport.reportFailure()
    try await waitUntil("first loss") { await runtime.state() == .reconnecting }
    await transport.recover()
    try await waitUntil("first recovery") { await runtime.state() == .running }
    return runtime
}

extension AxolotyRuntimeTests {
    @Test("a recovery whose task overtakes the task of its loss is not lost", arguments: [false, true])
    func recoveryOvertakesLoss(recoveredOnce: Bool) async throws {
        let transport = TestTransport()
        let runtime = try await startedRuntime(transport, recoveredOnce: recoveredOnce)
        let failures = await runtime.diagnosticsSnapshot().transportFailures

        // A busy actor takes the waiting task with the highest priority first.
        // The task of a callback inherits the priority of the caller.
        let hold = ExecutorHold()
        let busy = Task { await runtime.executor.stayBusy(hold) }
        try await waitUntil("busy executor") { hold.isActive }
        let (reported, continuation) = AsyncStream<Void>.makeStream()
        Task.detached(priority: .low) {
            await transport.reportFailure()
            Task.detached(priority: .high) {
                await transport.recover()
                continuation.finish()
            }
        }
        for await _ in reported {}
        // Both tasks need time to reach the executor.
        try await Task.sleep(for: .milliseconds(200))
        hold.release()
        await busy.value

        try await waitUntil("recovered session") {
            guard await runtime.diagnosticsSnapshot().transportFailures == failures + 1 else { return false }
            return await runtime.state() == .running
        }
        #expect(await transport.lifecycle.filter { $0 == "start" }.count == 1)
        await runtime.stop()
    }

    @Test("each task handles the oldest notice")
    func noticesKeepTheirOrder() {
        let notices = RuntimeTransportNotices()
        let added: [RuntimeTransportNotices.Notice] = [
            .sendFailed(lostConnection, epoch: 1),
            .lost(lostConnection, callbackEpoch: 1),
            .recovered(callbackEpoch: 1),
            .lost(lostConnection, callbackEpoch: 2),
            .recovered(callbackEpoch: 2),
        ]
        for notice in added { #expect(notices.append(notice)) }
        for notice in added { #expect(notices.takeOldest() == notice) }
        #expect(notices.takeOldest() == nil)
    }

    @Test("a flapping transport keeps a bounded number of notices and tasks", arguments: [false, true])
    func flappingTransportIsBounded(endsLost: Bool) {
        let loss = RuntimeTransportNotices.Notice.lost(lostConnection, callbackEpoch: 1)
        let recovery = RuntimeTransportNotices.Notice.recovered(callbackEpoch: 1)
        let notices = RuntimeTransportNotices()
        var tasks = 0
        for _ in 0..<100 {
            for notice in [loss, recovery, recovery] where notices.append(notice) { tasks += 1 }
        }
        if endsLost, notices.append(loss) { tasks += 1 }

        var waiting: [RuntimeTransportNotices.Notice] = []
        while let notice = notices.takeOldest() { waiting.append(notice) }
        #expect(tasks == RuntimeTransportNotices.limit)
        #expect(waiting.count == RuntimeTransportNotices.limit)
        let newest = endsLost ? [recovery, loss] : [loss, recovery]
        #expect(Array(waiting.suffix(2)) == newest)
    }

    @Test("notices of an earlier epoch are ignored")
    func staleNoticesAreIgnored() async throws {
        let runtime = try await startedRuntime(TestTransport())
        let earlier = await runtime.executor.transportEpoch
        await runtime.reconnect()
        try #require(await runtime.state() == .running)

        let notices = runtime.executor.transportNotices
        #expect(notices.append(.lost(lostConnection, callbackEpoch: earlier)))
        #expect(notices.append(.sendFailed(lostConnection, epoch: earlier)))
        for _ in 0..<2 { await runtime.executor.handleOldestTransportNotice() }

        #expect(notices.takeOldest() == nil)
        #expect(await runtime.state() == .running)
        #expect(await runtime.diagnosticsSnapshot().transportFailures == 0)
        await runtime.stop()
    }

    @Test("a recovery notice while running does not hide the next loss")
    func recoveryWhileRunningKeepsNextLoss() async throws {
        let transport = TestTransport()
        let runtime = try await startedRuntime(transport)

        await transport.recover()
        await transport.reportFailure()
        try await waitUntil("loss without a recovery") { await runtime.executor.waitsForRecovery }

        await transport.recover()
        try await waitUntil("recovered session") { await runtime.state() == .running }
        await runtime.stop()
    }
}
