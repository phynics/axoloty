// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Testing
import Foundation

import Axoloty
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyObjectModel
import AxolotyWire
@testable import AxolotyZenoh
@testable import AxolotyProtocolTraceTestSupport

@Suite("Zenoh soft recovery")
struct ZenohSoftRecoveryTests {
    private static let namespace = "soft-node"
    private static let actorID = "00000000-0000-4000-8000-000000000a02"
    private static let remoteSourceID = "00000000-0000-4000-8000-000000000a01"

    @Test("soft recovery releases active exact external routes without exhausting the route table")
    func softRecoveryReleasesExternalRoutes() async throws {
        let session = RecordingZenohSession()
        let now = NanosecondTestClock()
        let configuration = try ZenohBindingConfiguration()
        let binding = ZenohBinding(
            configuration: configuration,
            session: session,
            clock: { 0 },
            receivePumpIntervalNanoseconds: 60_000_000_000,
            monotonicNowNanoseconds: { now.value },
            routerLossDebounceNanoseconds: 1_000
        )
        let runtime = AxolotyRuntime(definition: try Self.makeDefinition(), transport: binding)
        try await runtime.start()
        session.connectedRouters = 1
        _ = binding.drainReceiveQueues()

        // More recoveries than route slots: a leaked subscription per episode
        // would exhaust the route table before the loop finishes.
        let cycles = ZenohBindingConfiguration.maximumExternalRouteCapacity + 2
        for cycle in 0..<cycles {
            let route = "legacy/soft-recovery/\(cycle)"
            Self.associate(route: route, session: session)
            _ = binding.drainReceiveQueues()
            try await Self.waitUntil("external route \(cycle) to be subscribed") {
                session.withOperations { Self.liveExternalSubscriptions(in: $0) } == [route]
            }
            #expect(await runtime.diagnosticsSnapshot().activeExternalSubscriptions == 1)

            // Router loss beyond the debounce, then recovery on the same session.
            session.connectedRouters = 0
            _ = binding.drainReceiveQueues()
            now.advance(by: 1_000)
            _ = binding.drainReceiveQueues()
            try await Self.waitUntil("runtime to enter reconnecting state") {
                await runtime.state() == .reconnecting
            }
            session.connectedRouters = 1
            _ = binding.drainReceiveQueues()
            try await Self.waitUntil("soft recovery to resume the runtime") {
                await runtime.state() == .running
            }
            #expect(session.withOperations { Self.liveExternalSubscriptions(in: $0) }.isEmpty)
            #expect(await runtime.diagnosticsSnapshot().activeExternalSubscriptions == 0)
        }

        // Soft recovery never tears the session down.
        #expect(session.withOperations { $0.filter { $0 == .close }.count } == 0)
        await runtime.stop()
    }

    @Test("a refused external route keeps the session and router loss is still found")
    func refusedRouteThenRouterLoss() async throws {
        let session = RecordingZenohSession()
        let now = NanosecondTestClock()
        let binding = ZenohBinding(
            configuration: try ZenohBindingConfiguration(),
            session: session,
            clock: { 0 },
            receivePumpIntervalNanoseconds: 60_000_000_000,
            monotonicNowNanoseconds: { now.value },
            routerLossDebounceNanoseconds: 1_000
        )
        let runtime = AxolotyRuntime(definition: try Self.makeDefinition(), transport: binding)
        try await runtime.start()
        session.connectedRouters = 1
        _ = binding.drainReceiveQueues()

        // The profile interest uses the first two subscriptions.
        session.subscribeFailureOnAttempt = 3
        Self.associate(route: "legacy/refused", session: session)
        _ = binding.drainReceiveQueues()
        for await diagnostic in await runtime.diagnostics() where diagnostic.detail.contains("legacy/refused") { break }
        #expect(await runtime.state() == .running)
        #expect(await runtime.diagnosticsSnapshot().transportFailures == 0)

        session.connectedRouters = 0
        _ = binding.drainReceiveQueues()
        now.advance(by: 1_000)
        _ = binding.drainReceiveQueues()
        try await Self.waitUntil("runtime to enter reconnecting state") {
            await runtime.state() == .reconnecting
        }
        session.connectedRouters = 1
        _ = binding.drainReceiveQueues()
        try await Self.waitUntil("soft recovery to resume the runtime") { await runtime.state() == .running }

        Self.associate(route: "legacy/refused", session: session)
        _ = binding.drainReceiveQueues()
        try await Self.waitUntil("the route to be subscribed") {
            await runtime.diagnosticsSnapshot().activeExternalSubscriptions == 1
        }
        await runtime.stop()
    }

    @Test("a reconnect replaces a receive loop that ended")
    func reconnectReplacesEndedReceiveLoop() async throws {
        let session = RecordingZenohSession()
        session.connectedRouters = 1
        let binding = ZenohBinding(
            configuration: try ZenohBindingConfiguration(),
            session: session,
            clock: { 0 },
            receivePumpIntervalNanoseconds: 1_000_000,
            routerLossDebounceNanoseconds: 1_000
        )
        let runtime = AxolotyRuntime(definition: try Self.makeDefinition(), transport: binding)
        try await runtime.start()
        try await Self.waitUntil("the receive loop to see the router") { session.pollCount > 0 }
        session.connectedRouters = 0
        try await Self.waitUntil("runtime to enter reconnecting state") {
            await runtime.state() == .reconnecting
        }

        // The router returns in the poll that ends the loop.
        session.pollFailureOnRouterReturn = .transportError
        session.connectedRouters = 1
        try await Self.waitUntil("the failed poll to be reported") {
            await runtime.diagnosticsSnapshot().transportFailures == 2
        }
        let pollCount = session.pollCount
        for _ in 0..<40 {
            #expect(await runtime.state() == .reconnecting)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(session.pollCount == pollCount)

        await runtime.reconnect()
        #expect(await runtime.state() == .running)
        Self.associate(route: "legacy/after-reconnect", session: session)
        try await Self.waitUntil("the new loop to deliver a frame") {
            await runtime.diagnosticsSnapshot().activeExternalSubscriptions == 1
        }
        session.connectedRouters = 0
        try await Self.waitUntil("the new loop to report a router loss") {
            await runtime.state() == .reconnecting
        }
        session.connectedRouters = 1
        try await Self.waitUntil("the new loop to report a recovery") {
            await runtime.state() == .running
        }
        #expect(session.withOperations { $0.filter { $0 == .close }.count } == 1)
        await runtime.stop()
    }

    private static func associate(route: String, session: RecordingZenohSession) {
        let json = #"{"ioSourceId":"\#(remoteSourceID)","ioActorId":"\#(actorID)","associatingRoute":"\#(route)"}"#
        session.enqueuePublication(
            route: "axoloty/1/\(namespace)/ASC:test/\(remoteSourceID)", payload: TracePayloadCBOR.encode(json)
        )
    }

    private static func makeDefinition() throws -> RuntimeDefinition {
        let identity = try RuntimeIdentity(id: .zero, name: "soft-recovery")
        var builder = try RuntimeBuilder(identity: identity, namespace: namespace)
        let actorJSON: StaticString = "{\"objectId\":\"00000000-0000-4000-8000-000000000a02\",\"objectType\":\"coaty.IoActor\",\"name\":\"actor\",\"coreType\":\"IoActor\",\"valueType\":\"com.example.Bool\"}"
        _ = try builder.ioActor(
            metadata: try Object<IoActorMetadata>(decoding: ByteSlice(
                bytes: actorJSON.utf8Start,
                length: actorJSON.utf8CodeUnitCount
            )),
            as: Bool.self
        ) { _, _ in }
        return try builder.finish()
    }

    /// Returns external routes subscribed and not yet unsubscribed.
    private static func liveExternalSubscriptions(in operations: [RecordingZenohSession.Operation]) -> [String] {
        var live: [Int: String] = [:]
        for operation in operations {
            switch operation {
            case let .subscribe(route, id):
                let text = String(decoding: route, as: UTF8.self)
                if !text.hasPrefix("axoloty/1/") { live[id] = text }
            case let .unsubscribe(id):
                live[id] = nil
            default:
                break
            }
        }
        return live.sorted { $0.key < $1.key }.map(\.value)
    }

    private static func waitUntil(
        _ description: String,
        timeout: Duration = .seconds(5),
        condition: () async throws -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("timed out waiting for \(description)")
        throw CancellationError()
    }
}
#endif
