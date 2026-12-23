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

    @Test("a recovery handled before its loss is not lost", arguments: [false, true])
    func recoveryHandledBeforeLoss(recoveredOnce: Bool) async throws {
        let runtime = try await startedRuntime(TestTransport(), recoveredOnce: recoveredOnce)

        await runtime.executor.transportRecovered()
        await runtime.executor.transportFailed(lostConnection)

        #expect(await runtime.state() == .running)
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
