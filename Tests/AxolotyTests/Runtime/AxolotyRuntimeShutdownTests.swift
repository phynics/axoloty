// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Synchronization
import Testing
@testable import Axoloty
import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire

private let shutdownChannel = channel("accepted")

private func channel(_ identifier: String) -> RuntimeOneWayOperation {
    .channel(identifier: identifier, payload: Array(#"{"privateData":{}}"#.utf8))
}

private extension ProtocolExecutor {
    func setShutdownDeadline(_ deadline: Duration) { shutdownDeadline = deadline }
}

/// What the runtime owns; ``identity`` adds withdrawals to the shutdown.
enum ShutdownRuntime: CaseIterable, Sendable {
    case bare
    case identity

    func definition() throws -> RuntimeDefinition {
        switch self {
        case .bare: return try makeDefinition()
        case .identity:
            return try RuntimeBuilder(
                identity: try RuntimeIdentity(id: .zero, name: "shutdown"), namespace: "test"
            ).finish()
        }
    }
}

extension AxolotyRuntimeTests {
    @Test("stopping while a module starts leaves no module running")
    func stopDuringModuleStart() async throws {
        let steps = Mutex<[String]>([])
        let gate = AsyncStream<Void>.makeStream()
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "test")
        try builder.registerRuntimeModule(RuntimeModuleRegistration(
            start: { _ in
                steps.withLock { $0.append("first starts") }
                for await _ in gate.stream {}
                steps.withLock { $0.append("first started") }
            },
            run: { _ in steps.withLock { $0.append("first runs") } },
            stop: { _ in steps.withLock { $0.append("first stops") } }
        ), key: "first")
        try builder.registerRuntimeModule(RuntimeModuleRegistration(
            start: { _ in steps.withLock { $0.append("second starts") } },
            run: { _ in steps.withLock { $0.append("second runs") } }
        ), key: "second")
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())

        let start = Task { try await runtime.start() }
        try await withTimeout("the first module to start") {
            while steps.withLock({ $0.isEmpty }) { await Task.yield() }
        }
        await runtime.stop()
        gate.continuation.finish()
        await #expect(throws: AxolotyError.self) { try await start.value }

        #expect(steps.withLock { $0 } == ["first starts", "first stops", "first started", "first stops"])
        #expect(await runtime.executor.runtimeModuleTasks.isEmpty)
        #expect(await runtime.state() == .stopped)
    }

    @Test("start throws when a stop begins before the last module has started")
    func stopBeginsDuringModuleStart() async throws {
        // The stop needs some steps until it reaches the modules. Repeat, so that
        // the module start also ends before that.
        for _ in 0..<20 {
            let started = Mutex<AxolotyRuntime?>(nil)
            var builder = try RuntimeBuilder(sourceID: .zero, namespace: "test")
            try builder.registerRuntimeModule(RuntimeModuleRegistration(
                start: { _ in
                    guard let runtime = started.withLock({ $0 }) else { return }
                    Task { await runtime.stop() }
                    while await runtime.state() == .running { await Task.yield() }
                },
                run: { _ in }
            ), key: "module")
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())
            started.withLock { $0 = runtime }

            await #expect(throws: AxolotyError.self) { try await runtime.start() }
            await runtime.stop()
            #expect(await runtime.executor.runtimeModuleTasks.isEmpty)
        }
    }

    @Test("stop sends every accepted message before it closes the transport", arguments: ShutdownRuntime.allCases)
    func stopSendsAcceptedMessages(_ kind: ShutdownRuntime) async throws {
        let transport = StuckSendTransport { $0.route.contains("CHN:") }
        let runtime = AxolotyRuntime(definition: try kind.definition(), transport: transport)
        try await runtime.start()
        for _ in 0..<3 { #expect(await runtime.publish(shutdownChannel) == .accepted) }
        try await waitUntil("in-flight send") { await transport.waitingToSend() }

        let stopping = Task { await runtime.stop() }
        try await waitUntil("shutdown to begin") { await runtime.state() == .stopping }
        await transport.releaseSend()
        await stopping.value

        #expect(await runtime.state() == .stopped)
        let sent = ["CHN", "CHN", "CHN"]
        #expect(await transport.calls == (kind == .bare
            ? sent + ["deactivate", "stop"]
            : ["ADV"] + sent + ["DAD", "deactivate", "stop"]))
        #expect(await transport.overlappingSends == 0)
        #expect(await runtime.diagnosticsSnapshot().diagnosticsEmitted == 0)
    }

    @Test("a send that never finishes ends at the shutdown deadline", arguments: ShutdownRuntime.allCases)
    func stuckSendEndsAtShutdownDeadline(_ kind: ShutdownRuntime) async throws {
        let transport = StuckSendTransport { $0.route.contains("CHN:") }
        let runtime = AxolotyRuntime(definition: try kind.definition(), transport: transport)
        await runtime.executor.setShutdownDeadline(.milliseconds(50))
        try await runtime.start()
        var diagnostics = await runtime.diagnostics().makeAsyncIterator()
        for _ in 0..<3 { #expect(await runtime.publish(shutdownChannel) == .accepted) }
        try await waitUntil("in-flight send") { await transport.waitingToSend() }

        try await withTimeout("stop") { await runtime.stop() }

        #expect(await runtime.state() == .stopped)
        #expect(await transport.calls == (kind == .bare ? ["stop"] : ["ADV", "stop"]))
        #expect(await transport.overlappingSends == 0)
        let diagnostic = try await nextValue(&diagnostics)
        #expect(diagnostic.kind == .transportFailed)
        #expect(diagnostic.detail == "stop closed the transport with 3 accepted messages unsent")
        #expect(await runtime.diagnosticsSnapshot().diagnosticsEmitted == 1)
    }

    @Test("a withdrawal that never finishes ends at the shutdown deadline")
    func stuckWithdrawalEndsAtShutdownDeadline() async throws {
        let transport = StuckSendTransport { isDeadvertiseRoute($0.route) }
        let runtime = AxolotyRuntime(definition: try ShutdownRuntime.identity.definition(), transport: transport)
        await runtime.executor.setShutdownDeadline(.milliseconds(50))
        try await runtime.start()
        #expect(await runtime.publish(shutdownChannel) == .accepted)

        try await withTimeout("stop") { await runtime.stop() }

        #expect(await runtime.state() == .stopped)
        #expect(await transport.calls == ["ADV", "CHN", "stop"])
    }

    @Test("stop sends the messages that a reconnect left waiting for the outbound queue")
    func stopSendsMessagesAcceptedWhileReconnecting() async throws {
        let builder = try RuntimeBuilder(
            sourceID: .zero, namespace: "test", capacities: try RuntimeCapacities(dispatch: 2)
        )
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        await transport.blockNextPublication()
        for name in ["a", "b"] { #expect(await runtime.publish(channel(name)) == .accepted) }
        try await waitUntil("in-flight send") { await transport.waitingForPublication() }
        await transport.reportFailure()
        try await waitUntil("lost session") { await runtime.state() == .reconnecting }
        for name in ["c", "d"] { #expect(await runtime.publish(channel(name)) == .accepted) }
        await transport.releasePublication()
        await transport.blockNextPublication()
        await runtime.reconnect()
        try await waitUntil("replayed send") { await transport.waitingForPublication() }

        let stopping = Task { await runtime.stop() }
        try await waitUntil("shutdown to begin") { await runtime.state() == .stopping }
        await transport.releasePublication()
        await stopping.value

        #expect(await transport.publications().map(\.route) == ["a", "b", "c", "d"].map {
            "coaty/3/test/CHN:\($0)/00000000-0000-0000-0000-000000000000"
        })
        #expect(await transport.deactivationPublicationCounts.last == 4)
    }

    @Test("stop withdraws after the advertisement in flight", arguments: RuntimeReadinessAttempt.allCases)
    func stopWaitsForAdvertisementInFlight(_ kind: RuntimeReadinessAttempt) async throws {
        var builder = try RuntimeBuilder(
            identity: try RuntimeIdentity(id: .zero, name: "shutdown"), namespace: "test"
        )
        for id in ["00000000-0000-4000-8000-000000000821", "00000000-0000-4000-8000-000000000822"] {
            _ = try builder.ioActor(metadata: runtimeIoActorMetadata(id), as: Bool.self) { _, _ in }
        }
        let transport = StuckSendTransport { _ in false }
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        if kind == .reconnect { try await runtime.start() }
        let earlierCalls = await transport.calls.count
        await transport.block { $0.route.contains("ADV:IoActor") }
        let attempt = Task {
            switch kind {
            case .start: try await runtime.start()
            case .reconnect: await runtime.reconnect()
            }
        }
        try await waitUntil("advertisement in flight") { await transport.waitingToSend() }

        let stopping = Task { await runtime.stop() }
        try await waitUntil("shutdown to begin") { await runtime.state() == .stopping }
        await transport.releaseSend()
        await stopping.value
        _ = await attempt.result

        #expect(await runtime.state() == .stopped)
        #expect(await transport.overlappingSends == 0)
        // The second actor is not advertised any more. Peers still know it from
        // before the reconnect, so there it is withdrawn too.
        let calls = Array(await transport.calls.dropFirst(earlierCalls))
        #expect(calls == (kind == .start
            ? ["ADV", "ADV", "DAD", "DAD", "deactivate", "stop"]
            : ["deactivate", "stop", "ADV", "ADV", "DAD", "DAD", "DAD", "deactivate", "stop"]))
    }

    @Test("a recovery during a reconnect advertises after the advertisement in flight")
    func recoveryWaitsForAdvertisementInFlight() async throws {
        let transport = StuckSendTransport { _ in false }
        let runtime = AxolotyRuntime(definition: try ShutdownRuntime.identity.definition(), transport: transport)
        try await runtime.start()
        await transport.block { isAdvertiseRoute($0.route) }
        let reconnecting = Task { await runtime.reconnect() }
        try await waitUntil("advertisement in flight") { await transport.waitingToSend() }
        let epoch = await runtime.executor.transportEpoch

        await transport.recover()
        try await waitUntil("soft recovery") { await runtime.executor.transportEpoch > epoch }
        await transport.releaseSend()
        await reconnecting.value

        try await waitUntil("recovered session") { await runtime.state() == .running }
        #expect(await transport.overlappingSends == 0)
        await runtime.stop()
    }
}
