// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Foundation
import Testing
#if os(Linux)
import Glibc
#else
import Darwin
#endif

import Axoloty
import AxolotyWire
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@testable import AxolotyZenoh
@testable import AxolotyProtocolTraceTestSupport

@Suite(
    "Zenoh live router integration",
    .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["AXOLOTY_ZENOH_LIVE_ENDPOINT"] != nil)
)
struct ZenohLiveIntegrationTests {
    private var endpoint: String {
        ProcessInfo.processInfo.environment["AXOLOTY_ZENOH_LIVE_ENDPOINT"] ?? ""
    }

    @Test("two Axoloty bindings exchange a profile route through zenohd")
    func axolotyToAxoloty() async throws {
        let namespace = "live-\(UUID().uuidString.lowercased())"
        let route = "axoloty/1/\(namespace)/IOV/11111111-1111-4111-8111-111111111111"
        let receiver = FrameRecorder()
        let first = try ZenohBinding(connectEndpoint: endpoint)
        let second = try ZenohBinding(connectEndpoint: endpoint)
        try await withStoppedBindings([first, second]) {
            try await first.start { _ in }
            try await second.start { frame in receiver.append(frame) }
            try await first.activateProfileInterest(namespace: namespace)
            try await second.activateProfileInterest(namespace: namespace)
            try await waitFor("both Zenoh clients to connect to zenohd") {
                bindingRouterCount(first) > 0 && bindingRouterCount(second) > 0
            }

            try await publishUntil("Axoloty-to-Axoloty delivery", receive: {
                receiver.contains(route: route, payload: [7, 0, 9])
            }) {
                try await first.perform(.publish(RuntimeOutboundMessage(route: route, payload: [7, 0, 9])))
            }
        }
    }

    @Test("an external IO route is delivered through the real router")
    func externalIORoute() async throws {
        let route = "external/live/\(UUID().uuidString.lowercased())"
        let receiver = FrameRecorder()
        let publisher = try ZenohBinding(connectEndpoint: endpoint)
        let subscriber = try ZenohBinding(connectEndpoint: endpoint)
        try await withStoppedBindings([publisher, subscriber]) {
            try await publisher.start { _ in }
            try await subscriber.start { frame in receiver.append(frame) }
            try await subscriber.perform(.externalRouteActivated(OwnedExternalRouteTransition(
                sourceID: .zero,
                actorID: .zero,
                route: Array(route.utf8)
            )))

            try await publishUntil("external route delivery", receive: {
                receiver.contains(route: route, payload: [1, 2, 3])
            }) {
                try await publisher.perform(.publish(RuntimeOutboundMessage(route: route, payload: [1, 2, 3])))
            }
        }
    }

    @Test("the real router reports receive-queue saturation and oversized frames")
    func routerQueueSaturationAndOversizedFrame() async throws {
        let route = "external/live/bounds/\(UUID().uuidString.lowercased())"
        let blockedReceiver = BlockingFrameReceiver()
        let binding = try ZenohBinding(connectEndpoint: endpoint)
        try await withStoppedBindings([binding]) {
            let counters = RuntimeTransportDiagnostics()
            await binding.setDiagnostics(counters)
            try await binding.start { frame in blockedReceiver.append(frame) }
            try await binding.perform(.externalRouteActivated(OwnedExternalRouteTransition(
                sourceID: .zero,
                actorID: .zero,
                route: Array(route.utf8)
            )))
            try await waitFor("bounded receiver connection to zenohd") { bindingRouterCount(binding) > 0 }

            let (publisher, _) = try makeCPeer(mode: "flood", route: route)
            publisher.standardOutput = FileHandle.nullDevice
            try publisher.run()
            try await waitForProcessExit(publisher, description: "native burst publisher")
            #expect(publisher.terminationStatus == 0)

            let callbackBlocked = blockedReceiver.waitForFirstFrame()
            blockedReceiver.release()
            #expect(callbackBlocked, "burst did not reach the receive callback")
            try await waitFor("full bounded queue to be drained") {
                counters.snapshot().receivedFrames > 1
            }
            try await waitFor("native queue-full notification") {
                counters.snapshot().receiveDrops > 0
            }

            let snapshot = counters.snapshot()
            #expect(blockedReceiver.frameCount > 0)
            #expect(blockedReceiver.frameCount < 256, "native queue saturation did not drop any burst publications")
            #expect(snapshot.receiveDrops > 0, "native subscriber queue did not report its dropped newest frames")
            #expect(snapshot.receivedFrames == UInt64(blockedReceiver.frameCount))
        }

        let oversizedRoute = "external/live/oversized/\(UUID().uuidString.lowercased())"
        let oversizedBinding = try ZenohBinding(connectEndpoint: endpoint)
        let oversizedCounters = RuntimeTransportDiagnostics()
        await oversizedBinding.setDiagnostics(oversizedCounters)
        try await withStoppedBindings([oversizedBinding]) {
            try await oversizedBinding.start { _ in }
            try await oversizedBinding.perform(.externalRouteActivated(OwnedExternalRouteTransition(
                sourceID: .zero,
                actorID: .zero,
                route: Array(oversizedRoute.utf8)
            )))
            try await waitFor("oversized-sample receiver connection to zenohd") {
                bindingRouterCount(oversizedBinding) > 0
            }

            let (oversizedPublisher, _) = try makeCPeer(mode: "oversized", route: oversizedRoute)
            oversizedPublisher.standardOutput = FileHandle.nullDevice
            try oversizedPublisher.run()
            try await waitForProcessExit(oversizedPublisher, description: "native oversized publisher")
            #expect(oversizedPublisher.terminationStatus == 0)
            try await waitFor("oversized native sample diagnostic") {
                oversizedCounters.snapshot().oversizedSamples == 1
            }
            #expect(oversizedCounters.snapshot().receivedFrames == 0)
            #expect(oversizedCounters.snapshot().receiveDrops == 0)
        }
    }

    @Test("an independent C Zenoh client publishes to Axoloty")
    func cClientToAxoloty() async throws {
        let route = "external/c-peer/\(UUID().uuidString.lowercased())"
        let receiver = FrameRecorder()
        let binding = try ZenohBinding(connectEndpoint: endpoint)
        try await withStoppedBindings([binding]) {
            try await binding.start { frame in receiver.append(frame) }
            try await binding.perform(.externalRouteActivated(OwnedExternalRouteTransition(
                sourceID: .zero,
                actorID: .zero,
                route: Array(route.utf8)
            )))

            try await waitFor("Axoloty client connection") { bindingRouterCount(binding) > 0 }
            try await publishFromCPeerUntilReceived(route: route, receiver: receiver)
            #expect(receiver.contains(route: route, payload: Array("independent-c-peer".utf8)))
        }
    }

    private func publishFromCPeerUntilReceived(route: String, receiver: FrameRecorder) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            let (peer, _) = try makeCPeer(mode: "publish", route: route)
            try peer.run()
            peer.waitUntilExit()
            if peer.terminationStatus != 0 {
                Issue.record("independent C publisher exited with status \(peer.terminationStatus)")
                return
            }
            if receiver.contains(route: route, payload: Array("independent-c-peer".utf8)) { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw ZenohLiveTestFailure.timeout("independent C route delivery")
    }

    @Test("an independent C Zenoh client receives an Axoloty publication")
    func axolotyToCClient() async throws {
        let route = "external/c-subscriber/\(UUID().uuidString.lowercased())"
        let (peer, outputPipe) = try makeCPeer(mode: "subscribe", route: route)
        try peer.run()
        let output = CPeerOutput(pipe: outputPipe)
        defer {
            if peer.isRunning { peer.terminate() }
            peer.waitUntilExit()
        }
        try await waitFor("independent C subscriber readiness") { output.text.contains("READY") }

        let binding = try ZenohBinding(connectEndpoint: endpoint)
        try await withStoppedBindings([binding]) {
            try await binding.start { _ in }
            try await waitFor("Axoloty client connection") { bindingRouterCount(binding) > 0 }
            let payload = Array("axoloty-to-c-peer".utf8)
            try await publishUntil("Axoloty-to-C route delivery", receive: {
                output.text.contains("RECEIVED axoloty-to-c-peer")
            }) {
                try await binding.perform(.publish(RuntimeOutboundMessage(route: route, payload: payload)))
            }
        }
        #expect(output.text.contains("RECEIVED axoloty-to-c-peer"))
        try await waitFor("C peer shutdown") { !peer.isRunning }
        #expect(peer.terminationStatus == 0)
    }

    @Test("graceful shutdown closes the router session")
    func gracefulShutdown() async throws {
        let binding = try ZenohBinding(connectEndpoint: endpoint)
        try await binding.start { _ in }
        try await waitFor("client connection before graceful stop") { bindingRouterCount(binding) > 0 }
        await binding.stop()
        #expect(bindingRouterCount(binding) == 0)
    }

    @Test("an abruptly closed owner session expires its leases at the observer")
    func presenceExpiryAfterAbruptOwnerClose() async throws {
        let namespace = "presence-live-\(UUID().uuidString.lowercased())"
        let ownerID = try #require(UUID16(parsing: "00000000-0000-4000-8000-0000000007a1"))
        let observerID = try #require(UUID16(parsing: "00000000-0000-4000-8000-0000000007a2"))
        let leaseMS: UInt32 = 2_000
        let presence = try RuntimePresenceConfiguration(leaseMS: leaseMS)

        let ownerBinding = try ZenohBinding(connectEndpoint: endpoint)
        let observerBinding = try ZenohBinding(connectEndpoint: endpoint)
        let owner = AxolotyRuntime(
            definition: try RuntimeBuilder(
                identity: try RuntimeIdentity(id: ownerID, name: "live-owner"),
                namespace: namespace,
                presence: presence
            ).finish(),
            transport: ownerBinding
        )
        let observer = AxolotyRuntime(
            definition: try RuntimeBuilder(
                sourceID: observerID,
                namespace: namespace,
                presence: presence
            ).finish(),
            transport: observerBinding
        )
        try await owner.start()
        try await observer.start()
        var expiries = await observer.presenceExpiries().makeAsyncIterator()

        try await waitFor("the observer receives the leased identity") {
            let snapshot = await observer.diagnosticsSnapshot()
            return snapshot.lastPresence?.sourceID == ownerID
                && snapshot.lastPresence?.objectID == ownerID
        }

        // Close the owner session without a Deadvertise. This is the live
        // host-leg equivalent of an owner that vanishes with no last will.
        await ownerBinding.stop()

        try await waitFor("the observer to expire the absent owner", timeout: .seconds(10)) {
            await observer.diagnosticsSnapshot().activeObjects == 0
        }
        let expiry = try #require(await expiries.next())
        #expect(expiry.sourceID == ownerID)
        #expect(expiry.objectID == ownerID)

        await owner.stop()
        await observer.stop()
        await observerBinding.stop()
    }

    @Test("the runtime enters soft recovery and resumes after router restart")
    func routerRestartRecovery() async throws {
        let namespace = "restart-\(UUID().uuidString.lowercased())"
        let receiver = FrameRecorder()
        let binding = try ZenohBinding(connectEndpoint: endpoint)
        let subscriber = try ZenohBinding(connectEndpoint: endpoint)
        let builder = try RuntimeBuilder(sourceID: .zero, namespace: namespace)
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: binding)
        try await withStoppedRuntime(runtime, otherBindings: [subscriber]) {
            print("ZENOH_LIVE_RESTART_STAGE starting-runtime")
            try await runtime.start()
            print("ZENOH_LIVE_RESTART_STAGE runtime-started state=\(await runtime.state())")
            try await subscriber.start { frame in receiver.append(frame) }
            try await subscriber.activateProfileInterest(namespace: namespace)
            print("ZENOH_LIVE_RESTART_STAGE subscriber-started")
            try await waitFor("router presence before interruption") {
                bindingObservedRouter(binding) && bindingRouterCount(subscriber) > 0
            }
            print("ZENOH_LIVE_RESTART_STAGE router-observed")

            let correlationID = try #require(UUID16(parsing: "22222222-2222-4222-8222-222222222222"))
            let queryPayload = TracePayloadCBOR.encode("{}")
            let requestReceipt = await runtime.request(.query(
                correlationID: correlationID,
                payload: queryPayload,
                timeoutMS: 30_000
            ))
            #expect(requestReceipt == .accepted)
            let queryRoutePrefix = "axoloty/1/\(namespace)/QRY/"
            try await waitFor("one correlated Query through zenohd") {
                receiver.count(routePrefix: queryRoutePrefix) == 1
                    && receiver.snapshot().contains { frame in
                        guard case let .profile(route, _, _) = frame else { return false }
                        return route.contains("22222222-2222-4222-8222-222222222222")
                    }
            }
            print("ZENOH_LIVE_RESTART_STAGE query-observed correlation=22222222-2222-4222-8222-222222222222")

            let pid = try #require(Int32(ProcessInfo.processInfo.environment["AXOLOTY_ZENOH_LIVE_ROUTER_PID"] ?? ""))
            guard kill(pid, SIGKILL) == 0 else {
                throw ZenohLiveTestFailure.routerKillFailed(String(cString: strerror(errno)))
            }
            print("ZENOH_LIVE_RESTART_STAGE router-killed")
            let sessionsDetectedLoss = await eventually {
                bindingRouterCount(binding) == 0 && bindingRouterCount(subscriber) == 0
            }
            print("ZENOH_LIVE_RESTART_STAGE sessions-detected-loss=\(sessionsDetectedLoss)")
            let runtimeEnteredRecovery = await eventually { await runtime.state() == .reconnecting }
            print("ZENOH_LIVE_RESTART_STAGE runtime-entered-recovery=\(runtimeEnteredRecovery)")

            let routerPath = try #require(ProcessInfo.processInfo.environment["AXOLOTY_ZENOH_LIVE_ROUTER"])
            let router = Process()
            router.executableURL = URL(fileURLWithPath: routerPath)
            router.arguments = ["-l", endpoint]
            router.standardOutput = FileHandle.nullDevice
            router.standardError = FileHandle.nullDevice
            try router.run()
            print("ZENOH_LIVE_RESTART_STAGE router-restarted pid=\(router.processIdentifier)")
            defer {
                if router.isRunning { kill(router.processIdentifier, SIGKILL) }
                router.waitUntilExit()
            }
            let routerRestored = await eventually {
                bindingRouterCount(binding) > 0 && bindingRouterCount(subscriber) > 0
            }
            print("ZENOH_LIVE_RESTART_STAGE router-restored=\(routerRestored)")
            let runtimeRecovered = await eventually {
                await runtime.state() == .running && bindingRouterCount(binding) > 0
            }
            print("ZENOH_LIVE_RESTART_STAGE runtime-recovered=\(runtimeRecovered)")
            // The runtime is composed with the CBOR `axoloty/1` Zenoh binding,
            // so the channel envelope must be CBOR, not the `coaty/3` JSON text.
            let payload = TracePayloadCBOR.encode(#"{"privateData":{"sequence":7}}"#)
            let messageResumed: Bool
            if runtimeRecovered {
                let receipt = await runtime.publish(.channel(identifier: "restart-proof", payload: payload))
                if receipt == .accepted {
                    messageResumed = await eventually { receiver.contains(payload: payload) }
                } else {
                    messageResumed = false
                }
            } else {
                messageResumed = false
            }
            print("ZENOH_LIVE_RESTART_STAGE message-resumed=\(messageResumed)")
            let queryCountAfterRecovery = receiver.count(routePrefix: queryRoutePrefix)
            await runtime.stop()
            print("ZENOH_LIVE_RESTART_STAGE runtime-stopped")
            await subscriber.stop()
            print("ZENOH_LIVE_RESTART_STAGE subscriber-stopped")
            if router.isRunning { kill(router.processIdentifier, SIGKILL) }
            router.waitUntilExit()
            print("ZENOH_LIVE_RESTART_STAGE router-stopped")
            #expect(sessionsDetectedLoss, "Zenoh sessions did not report router absence")
            #expect(runtimeEnteredRecovery, "runtime did not enter reconnecting before router restart")
            #expect(routerRestored, "sessions did not reconnect to the restarted router")
            #expect(runtimeRecovered, "runtime did not recover automatically after router return")
            #expect(messageResumed, "runtime publication was not received after router recovery")
            #expect(queryCountAfterRecovery == 1, "accepted Query was replayed or its correlation was duplicated after recovery")
            #expect(!router.isRunning)
        }
    }

    private func eventually(
        timeout: Duration = .seconds(12),
        condition: () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    private func publishUntil(
        _ description: String,
        timeout: Duration = .seconds(20),
        receive: @escaping () async -> Bool,
        publish: @escaping () async throws -> Void
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try await publish()
            if await receive() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw ZenohLiveTestFailure.timeout(description)
    }

    private func withStoppedBindings(
        _ bindings: [ZenohBinding],
        operation: () async throws -> Void
    ) async throws {
        do {
            try await operation()
        } catch {
            for binding in bindings { await binding.stop() }
            throw error
        }
        for binding in bindings { await binding.stop() }
    }

    private func withStoppedRuntime(
        _ runtime: AxolotyRuntime,
        otherBindings: [ZenohBinding],
        operation: () async throws -> Void
    ) async throws {
        do {
            try await operation()
        } catch {
            print("ZENOH_LIVE_RESTART_STAGE cleanup-after-error")
            await runtime.stop()
            print("ZENOH_LIVE_RESTART_STAGE runtime-stopped-after-error")
            for binding in otherBindings { await binding.stop() }
            throw error
        }
        await runtime.stop()
        for binding in otherBindings { await binding.stop() }
    }

    private func waitFor(
        _ description: String,
        timeout: Duration = .seconds(12),
        condition: @escaping () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw ZenohLiveTestFailure.timeout(description)
    }

    private func waitForProcessExit(
        _ process: Process,
        description: String,
        timeout: Duration = .seconds(10)
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while process.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard !process.isRunning else {
            process.terminate()
            process.waitUntilExit()
            throw ZenohLiveTestFailure.timeout(description)
        }
        process.waitUntilExit()
    }

    private func bindingRouterCount(_ binding: ZenohBinding) -> UInt32 {
        ZenohBinding.sessionRegistryLock.withLock {
            if case let .count(count) = binding.session.connectedRouterCount() { return count }
            return 0
        }
    }

    private func bindingObservedRouter(_ binding: ZenohBinding) -> Bool {
        ZenohBinding.sessionRegistryLock.withLock { binding.hasObservedRouter }
    }

    private func makeCPeer(mode: String, route: String) throws -> (Process, Pipe) {
        let executable = try #require(ProcessInfo.processInfo.environment["AXOLOTY_ZENOH_LIVE_C_PEER"])
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = [mode, endpoint, route]
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        return (process, outputPipe)
    }
}

private enum ZenohLiveTestFailure: Error, LocalizedError {
    case timeout(String)
    case routerKillFailed(String)

    var errorDescription: String? {
        switch self {
        case let .timeout(description): "Timed out waiting for \(description)"
        case let .routerKillFailed(reason): "Could not kill zenohd for restart scenario: \(reason)"
        }
    }
}

private final class CPeerOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = ""

    init(pipe: Pipe) {
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            guard let self else { return }
            self.lock.withLock { self.storage += String(decoding: data, as: UTF8.self) }
        }
    }

    var text: String { lock.withLock { storage } }
}

private final class FrameRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [RuntimeInboundFrame] = []

    func contains(route: String, payload: [UInt8]) -> Bool {
        lock.withLock {
            storage.contains { frame in
                switch frame {
                case let .profile(frameRoute, framePayload, _), let .externalIo(frameRoute, framePayload, _):
                    return frameRoute == route && framePayload == payload
                }
            }
        }
    }

    func contains(payload: [UInt8]) -> Bool {
        lock.withLock {
            storage.contains { frame in
                switch frame {
                case let .profile(_, framePayload, _), let .externalIo(_, framePayload, _):
                    return framePayload == payload
                }
            }
        }
    }

    func count(routePrefix: String) -> Int {
        lock.withLock {
            storage.reduce(into: 0) { count, frame in
                guard case let .profile(route, _, _) = frame, route.hasPrefix(routePrefix) else { return }
                count += 1
            }
        }
    }

    func snapshot() -> [RuntimeInboundFrame] { lock.withLock { storage } }

    func append(_ frame: RuntimeInboundFrame) { lock.withLock { storage.append(frame) }
    }
}

private final class BlockingFrameReceiver: @unchecked Sendable {
    private let lock = NSLock()
    private let firstFrame = DispatchSemaphore(value: 0)
    private let resume = DispatchSemaphore(value: 0)
    private var count = 0

    var frameCount: Int { lock.withLock { count } }

    func append(_: RuntimeInboundFrame) {
        let isFirst = lock.withLock {
            count += 1
            return count == 1
        }
        guard isFirst else { return }
        firstFrame.signal()
        _ = resume.wait(timeout: .now() + .seconds(15))
    }

    func waitForFirstFrame() -> Bool {
        firstFrame.wait(timeout: .now() + .seconds(15)) == .success
    }

    func release() { resume.signal() }
}

/// Opt-in routerless peer scenario.
///
/// Set `AXOLOTY_ZENOH_LIVE_PEER` to run it. The scenario uses no `zenohd`:
/// every binding opens in peer mode with multicast scouting, so the peers
/// discover each other on the local link and form a routerless topology.
@Suite(
    "Zenoh live peer integration",
    .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["AXOLOTY_ZENOH_LIVE_PEER"] != nil)
)
struct ZenohPeerLiveIntegrationTests {
    @Test("routerless peers exchange a route and one peer leaving does not stop delivery")
    func routerlessPeerDelivery() async throws {
        let route = "external/peer/\(UUID().uuidString.lowercased())"
        let firstReceiver = FrameRecorder()
        let secondReceiver = FrameRecorder()
        let hub = try ZenohBinding(mode: .peer, multicastScoutingEnabled: true)
        let first = try ZenohBinding(mode: .peer, multicastScoutingEnabled: true)
        let second = try ZenohBinding(mode: .peer, multicastScoutingEnabled: true)
        try await withStoppedBindings([hub, first, second]) {
            try await hub.start { _ in }
            try await first.start { frame in firstReceiver.append(frame) }
            try await second.start { frame in secondReceiver.append(frame) }
            try await first.perform(.externalRouteActivated(transition(route)))
            try await second.perform(.externalRouteActivated(transition(route)))

            try await publishUntil("routerless peer delivery to both peers", receive: {
                firstReceiver.contains(route: route, payload: [4, 5, 6])
                    && secondReceiver.contains(route: route, payload: [4, 5, 6])
            }) {
                try await hub.perform(.publish(RuntimeOutboundMessage(route: route, payload: [4, 5, 6])))
            }

            await first.stop()
            try await publishUntil("delivery to the remaining peer", receive: {
                secondReceiver.contains(route: route, payload: [7, 8, 9])
            }) {
                try await hub.perform(.publish(RuntimeOutboundMessage(route: route, payload: [7, 8, 9])))
            }
        }
    }

    private func transition(_ route: String) throws(ProtocolError) -> OwnedExternalRouteTransition {
        try OwnedExternalRouteTransition(sourceID: .zero, actorID: .zero, route: Array(route.utf8))
    }

    private func withStoppedBindings(
        _ bindings: [ZenohBinding],
        operation: () async throws -> Void
    ) async throws {
        do {
            try await operation()
        } catch {
            for binding in bindings { await binding.stop() }
            throw error
        }
        for binding in bindings { await binding.stop() }
    }

    private func publishUntil(
        _ description: String,
        timeout: Duration = .seconds(20),
        receive: @escaping () async -> Bool,
        publish: @escaping () async throws -> Void
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try await publish()
            if await receive() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw ZenohLiveTestFailure.timeout(description)
    }
}
#endif
