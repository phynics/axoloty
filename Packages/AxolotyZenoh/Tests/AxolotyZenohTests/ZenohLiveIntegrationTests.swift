// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Foundation
import Testing
#if os(Linux)
import Glibc
#else
import Darwin
#endif

@testable import Axoloty
import AxolotyWire
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@testable import AxolotyZenoh
@testable import AxolotyZenohCore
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
        let receiver = LiveFrameRecorder()
        let first = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint]))
        let second = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint]))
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
        let receiver = LiveFrameRecorder()
        let publisher = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint]))
        let subscriber = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint]))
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
        let binding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint]))
        try await withStoppedBindings([binding]) {
            let counters = RuntimeTransportDiagnostics()
            await binding.setDiagnostics(counters)
            let failures = LiveFailureRecorder()
            await binding.setFailureHandler { failures.append($0) }
            try await binding.start { frame in blockedReceiver.append(frame) }
            try await binding.perform(.externalRouteActivated(OwnedExternalRouteTransition(
                sourceID: .zero,
                actorID: .zero,
                route: Array(route.utf8)
            )))
            try await waitFor("bounded receiver connection to zenohd") { bindingRouterCount(binding) > 0 }

            let burst = 4_000
            let (publisher, _) = try makeCPeer(mode: "flood", route: route, count: burst)
            publisher.standardOutput = FileHandle.nullDevice
            try publisher.run()
            try await waitForProcessExit(publisher, description: "native burst publisher")
            #expect(publisher.terminationStatus == 0)

            let callbackBlocked = await blockedReceiver.waitForFirstFrame()
            blockedReceiver.release()
            #expect(callbackBlocked, "burst did not reach the receive callback")
            try await waitFor("full bounded queue to be drained") {
                counters.snapshot().receivedFrames > 1
            }
            // The binding reports the failure last, after the frames before it.
            try await waitFor("native queue-full notification") {
                counters.snapshot().receiveDrops > 0 && !failures.codes.isEmpty
            }

            let snapshot = counters.snapshot()
            #expect(blockedReceiver.frameCount > 0)
            #expect(blockedReceiver.frameCount < burst, "native queue saturation did not drop any burst publications")
            #expect(snapshot.receiveDrops > 0, "native subscriber queue did not report its dropped newest frames")
            #expect(snapshot.receivedFrames == UInt64(blockedReceiver.frameCount))
            // The application learns about the gap: the connection counts as lost.
            #expect(failures.codes == [.capacityExceeded])
        }

        let oversizedRoute = "external/live/oversized/\(UUID().uuidString.lowercased())"
        let oversizedBinding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint]))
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

    @Test("a burst of 200 frames arrives complete and in order")
    func burstArrivesCompleteAndInOrder() async throws {
        let route = "external/live/burst/\(UUID().uuidString.lowercased())"
        let receiver = LiveFrameRecorder()
        let counters = RuntimeTransportDiagnostics()
        let binding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint]))
        try await withStoppedBindings([binding]) {
            await binding.setDiagnostics(counters)
            try await binding.start { frame in receiver.append(frame) }
            try await binding.perform(.externalRouteActivated(OwnedExternalRouteTransition(
                sourceID: .zero, actorID: .zero, route: Array(route.utf8)
            )))
            try await waitFor("burst receiver connection") { bindingRouterCount(binding) > 0 }

            try await flood([route], count: 200)
            _ = await eventually { receiver.snapshot().count >= 200 }

            #expect(receiver.sequences(route: route) == Array(0..<200))
            #expect(counters.snapshot().receiveDrops == 0)
        }
    }

    @Test("a runtime receives the simultaneous bursts of three publishers")
    func runtimeReceivesSimultaneousBursts() async throws {
        let namespace = "burst-\(UUID().uuidString.lowercased())"
        let routes = (1...3).map {
            "axoloty/1/\(namespace)/CHN:burst/00000000-0000-4000-8000-00000000000\($0)"
        }
        let binding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint]))
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: namespace)
        // The runtime does not wait for the reader of a stream. Without
        // `dropOldest` a slow test machine could end the runtime.
        let events = try builder.events(
            matching: .channel(identifier: "burst"), buffering: .dropOldest(capacity: 64)
        )
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: binding)
        let reader = Task {
            var last: [UInt8: Int] = [:]
            for await event in events {
                let source = event.context.sourceID.bytes.15
                let sequence = burstSequence(event.value)
                #expect(sequence > last[source, default: -1])
                last[source] = sequence
            }
            // The newest event is never dropped, and it is the last one of a publisher.
            return last.values.contains(199)
        }
        try await withStoppedRuntime(runtime, otherBindings: []) {
            try await runtime.start()
            try await waitFor("burst runtime connection") { bindingRouterCount(binding) > 0 }

            let room = try #require(binding.stateLock.withLock { binding.receiveRoom })
            let emptyQueueRoom = room()
            try await flood(routes, count: 200)
            _ = await eventually { await runtime.diagnosticsSnapshot().receivedFrames >= 600 }
            try await waitFor("the runtime to process the burst") { room() >= emptyQueueRoom }

            let snapshot = await runtime.diagnosticsSnapshot()
            #expect(snapshot.receivedFrames == 600)
            #expect(snapshot.receiveDrops == 0)
            #expect(await runtime.state() == .running)
        }
        await runtime.close()
        #expect(await reader.value, "the last frame of a publisher did not reach the application")
    }

    @Test("a hosted runtime keeps the newest 32 events of a burst that nobody reads")
    func hostedRuntimeSurvivesUnreadBurst() async throws {
        let namespace = "burst-\(UUID().uuidString.lowercased())"
        let route = "axoloty/1/\(namespace)/CHN:burst/00000000-0000-4000-8000-000000000001"
        let binding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint], maximumPayloadBytes: 65_536))
        let capacities = RuntimeCapacities(
            hosted: try RuntimeHostedLimits(maximumPayloadBytes: 65_536), base: try RuntimeCapacities()
        )
        let runtime = AxolotyRuntime(
            definition: try RuntimeBuilder(
                sourceID: .zero, namespace: namespace, capacities: capacities
            ).finish(),
            transport: binding
        )
        try await withStoppedRuntime(runtime, otherBindings: []) {
            try await runtime.start()
            try await waitFor("burst runtime connection") { bindingRouterCount(binding) > 0 }
            // All observations of a hosted runtime share 32 payloads.
            let kept = try await runtime.observe(
                .channel(identifier: "burst"), overflow: .lossy(capacity: 64)
            ) { events in
                try await flood([route], count: 200)
                try await waitFor("the runtime to drop 168 events") {
                    await runtime.diagnosticsSnapshot().dispatchSaturation == 168
                }
                var iterator = events.makeAsyncIterator()
                var sequences: [Int] = []
                for _ in 0..<32 { await iterator.next().map { sequences.append(burstSequence($0.value)) } }
                return sequences
            }
            #expect(kept == Array(168..<200))
            let snapshot = await runtime.diagnosticsSnapshot()
            #expect(snapshot.receivedFrames == 200)
            #expect(snapshot.receiveDrops == 0)
            #expect(await runtime.state() == .running)
        }
    }

    /// Publishes `count` frames without a pause on every route at the same time.
    private func flood(_ routes: [String], count: Int) async throws {
        let publishers = try routes.map { try makeCPeer(mode: "flood", route: $0, count: count).0 }
        for publisher in publishers {
            publisher.standardOutput = FileHandle.nullDevice
            try publisher.run()
        }
        for publisher in publishers {
            try await waitForProcessExit(publisher, description: "burst publisher")
            #expect(publisher.terminationStatus == 0)
        }
    }

    @Test("application code written on contracts runs through the real router")
    func typedContractsThroughRouter() async throws {
        try await CarrierSwitchingProofTests().runContractWorkflow(
            namespace: "live-contracts-\(UUID().uuidString.lowercased())",
            reader: try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint])),
            provider: try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint])),
            callAttempts: 10
        )
    }

    @Test("an independent C Zenoh client publishes to Axoloty")
    func cClientToAxoloty() async throws {
        let route = "external/c-peer/\(UUID().uuidString.lowercased())"
        let receiver = LiveFrameRecorder()
        let binding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint]))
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

    private func publishFromCPeerUntilReceived(route: String, receiver: LiveFrameRecorder) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            let (peer, _) = try makeCPeer(mode: "publish", route: route)
            try peer.run()
            try await waitForProcessExit(peer, description: "C publisher shutdown")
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
            outputPipe.fileHandleForReading.readabilityHandler = nil
            if peer.isRunning { peer.terminate() }
        }
        try await waitFor("independent C subscriber readiness") { output.text.contains("READY") }

        let binding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint]))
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
        let binding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint]))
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

        let ownerBinding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint]))
        let observerBinding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint]))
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

    @Test("qualifies 8 MiB exact, +1 over-limit, small-op progress, and teardown through zenohd")
    func hosted8MiBRoundTripControlProgressAndShutdown() async throws {
        try await exerciseLiveHostedQualification(limit: 8 * 1024 * 1024, useReferenceConfig: false)
    }

    @Test("qualifies 64 MiB reference exact, +1 over-limit, small-op progress, and teardown through zenohd")
    func hosted64MiBQualificationAndCleanup() async throws {
        try await exerciseLiveHostedQualification(
            limit: ZenohFrameStorage.hostedReferencePayloadCapacity,
            useReferenceConfig: true
        )
    }

    @Test("recovers an 8 MiB hosted runtime and binding across router kill and restart")
    func hosted8MiBRouterRestartRecovery() async throws {
        let routerPath = try #require(ProcessInfo.processInfo.environment["AXOLOTY_ZENOH_LIVE_ROUTER"])
        let port = try findUnusedLoopbackPort()
        let dedicatedEndpoint = "tcp/127.0.0.1:\(port)"
        let initialRouter = try startDedicatedRouter(at: routerPath, endpoint: dedicatedEndpoint)
        var restartedRouter: Process?
        defer {
            await stopRouter(initialRouter)
            if let restartedRouter { await stopRouter(restartedRouter) }
        }
        try await Task.sleep(for: .milliseconds(300))

        let eightMiB = 8 * 1024 * 1024
        let namespace = "live-restart-8m-\(UUID().uuidString.lowercased())"
        let limits = try RuntimeHostedLimits(maximumPayloadBytes: eightMiB)
        let capacities = RuntimeCapacities(hosted: limits, base: try RuntimeCapacities())
        let senderBinding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [dedicatedEndpoint], maximumPayloadBytes: eightMiB))
        let receiverBinding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [dedicatedEndpoint], maximumPayloadBytes: eightMiB))

        let sender = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: .zero, namespace: namespace, capacities: capacities).finish(),
            transport: senderBinding
        )
        var receiverBuilder = try RuntimeBuilder(sourceID: .zero, namespace: namespace, capacities: capacities)
        let inboundChannel = try receiverBuilder.events(matching: .channel(identifier: "recovery"))
        let receiver = AxolotyRuntime(definition: try receiverBuilder.finish(), transport: receiverBinding)

        try await sender.start()
        try await receiver.start()
        var iterator = inboundChannel.makeAsyncIterator()
        try await waitFor("8 MiB bindings connected to dedicated router") {
            bindingObservedRouter(senderBinding) && bindingRouterCount(receiverBinding) > 0
        }

        kill(initialRouter.processIdentifier, SIGKILL)
        try await waitForProcessExit(initialRouter, description: "initial router shutdown")
        let enteredRecovery = await eventually { await sender.state() == .reconnecting }
        #expect(enteredRecovery)

        let replacement = try startDedicatedRouter(at: routerPath, endpoint: dedicatedEndpoint)
        restartedRouter = replacement
        let recovered = await eventually {
            await sender.state() == .running && bindingRouterCount(senderBinding) > 0 && bindingRouterCount(receiverBinding) > 0
        }
        #expect(recovered)

        let payload = hostedChannelCBORFrame(count: eightMiB)
        #expect(payload.count == eightMiB)
        // Wait for router subscription propagation after restart using a tiny ready ping.
        let readyPayload: [UInt8] = [0xA1, 0x6B] + Array("privateData".utf8) + [0xA1, 0x65] + Array("ready".utf8) + [0xF5]
        let pinger = Task {
            while !Task.isCancelled {
                _ = await sender.publish(.channel(identifier: "recovery", payload: readyPayload))
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { pinger.cancel() }
        let readyEvent = try await waitForLiveEvent(&iterator, matching: readyPayload, timeout: .seconds(15))
        #expect(readyEvent.value == readyPayload)
        pinger.cancel()

        let deliveredTask = Task { try await waitForLiveEvent(&iterator, matching: payload, timeout: .seconds(45)) }
        let receipt = await sender.publish(.channel(identifier: "recovery", payload: payload))
        #expect(receipt == .accepted)
        let event = try await deliveredTask.value
        #expect(event.value.count == eightMiB)

        await sender.stop()
        await receiver.stop()
        #expect(senderBinding.retentionSnapshot().activeCSampleAllocations == 0)
        #expect(receiverBinding.retentionSnapshot().readySampleBytes == 0)
        #expect(receiverBinding.retentionSnapshot().pollBatchBytes == 0)
    }

    @Test("the runtime enters soft recovery and resumes after router restart")
    func routerRestartRecovery() async throws {
        let namespace = "restart-\(UUID().uuidString.lowercased())"
        let receiver = LiveFrameRecorder()
        let binding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint]))
        let subscriber = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint]))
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
            defer { await stopRouter(router) }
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
                // Zenoh can still restore the subscription of the receiver, and
                // a message that arrives before that is lost.
                messageResumed = await eventually {
                    _ = await runtime.publish(.channel(identifier: "restart-proof", payload: payload))
                    return receiver.contains(payload: payload)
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
            try await waitForProcessExit(router, description: "replacement router shutdown")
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

    func eventually(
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

    func publishUntil(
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

    func waitFor(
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

    func stopRouter(_ router: Process) async {
        guard router.isRunning else { return }
        kill(router.processIdentifier, SIGKILL)
        do {
            try await waitForProcessExit(router, description: "router shutdown")
        } catch {
            Issue.record(error)
        }
    }

    // On macOS waitUntilExit() can block a cooperative thread even after
    // Foundation has reported the child's termination status.
    func waitForProcessExit(
        _ process: Process,
        description: String,
        timeout: Duration = .seconds(10)
    ) async throws {
        do {
            try await waitFor(description, timeout: timeout) { !process.isRunning }
        } catch {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            throw error
        }
    }

    private func bindingRouterCount(_ binding: ZenohBinding) -> UInt32 {
        binding.stateLock.withLock {
            if case let .count(count) = binding.session.connectedRouterCount() { return count }
            return 0
        }
    }

    private func bindingObservedRouter(_ binding: ZenohBinding) -> Bool {
        binding.stateLock.withLock { binding.hasObservedRouter }
    }

    private func makeCPeer(
        mode: String, route: String, sizeBytes: Int? = nil, count: Int? = nil
    ) throws -> (Process, Pipe) {
        let executable = try #require(ProcessInfo.processInfo.environment["AXOLOTY_ZENOH_LIVE_C_PEER"])
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        var arguments = [mode, endpoint, route]
        if let argument = sizeBytes ?? count {
            arguments.append(String(argument))
        }
        process.arguments = arguments
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        return (process, outputPipe)
    }

    private func exerciseLiveHostedQualification(limit: Int, useReferenceConfig: Bool) async throws {
        let namespace = "live-hosted-\(limit)-\(UUID().uuidString.lowercased())"
        let limits = useReferenceConfig
            ? RuntimeHostedLimits.qualificationReference
            : try RuntimeHostedLimits(maximumPayloadBytes: limit)
        let capacities = RuntimeCapacities(hosted: limits, base: try RuntimeCapacities())

        let senderConfig = useReferenceConfig
            ? try ZenohBindingConfiguration.qualificationReference(connectEndpoints: [endpoint])
            : try ZenohBindingConfiguration(connectEndpoints: [endpoint], maximumPayloadBytes: limit)
        let receiverConfig = useReferenceConfig
            ? try ZenohBindingConfiguration.qualificationReference(connectEndpoints: [endpoint])
            : try ZenohBindingConfiguration(connectEndpoints: [endpoint], maximumPayloadBytes: limit)

        let senderBinding = ZenohBinding(configuration: senderConfig)
        let receiverBinding = ZenohBinding(configuration: receiverConfig)

        let sender = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: .zero, namespace: namespace, capacities: capacities).finish(),
            transport: senderBinding
        )
        var receiverBuilder = try RuntimeBuilder(sourceID: .zero, namespace: namespace, capacities: capacities)
        let largeStream = try receiverBuilder.events(matching: .channel(identifier: "large"))
        let smallStream = try receiverBuilder.events(matching: .channel(identifier: "control"))
        let externalOversizedRoute = "external/live/hosted-over/\(UUID().uuidString.lowercased())"
        let receiver = AxolotyRuntime(definition: try receiverBuilder.finish(), transport: receiverBinding)

        let rssStart = liveMemoryLine()
        try await sender.start()
        try await receiver.start()
        var largeIterator = largeStream.makeAsyncIterator()
        var smallIterator = smallStream.makeAsyncIterator()

        try await waitFor("hosted Zenoh bindings connected to zenohd") {
            bindingRouterCount(senderBinding) > 0 && bindingRouterCount(receiverBinding) > 0
        }
        try await receiverBinding.perform(.externalRouteActivated(OwnedExternalRouteTransition(
            sourceID: .zero,
            actorID: .zero,
            route: Array(externalOversizedRoute.utf8)
        )))

        // 1. Outbound one-byte-over rejection.
        let exactPayload = hostedChannelCBORFrame(count: limit)
        let overPayload = hostedChannelCBORFrame(count: limit + 1)
        #expect(exactPayload.count == limit)
        #expect(overPayload.count == limit + 1)
        #expect(await sender.publish(.channel(identifier: "large", payload: overPayload)) == .rejected(.capacityExceeded))

        // 2. Inbound one-byte-over rejection from independent C peer through zenohd.
        let allocBeforeOver = ZenohSession.processAllocationStats().totalAllocations
        let overDeadline = ContinuousClock.now + .seconds(20)
        var observedOversized: UInt64 = 0
        while ContinuousClock.now < overDeadline {
            let (overPeer, _) = try makeCPeer(mode: "oversized", route: externalOversizedRoute, sizeBytes: limit + 1)
            overPeer.standardOutput = FileHandle.nullDevice
            try overPeer.run()
            try await waitForProcessExit(overPeer, description: "hosted oversized C peer", timeout: .seconds(30))
            #expect(overPeer.terminationStatus == 0)
            if await eventually(timeout: .seconds(1), condition: {
                let count = await receiver.diagnosticsSnapshot().oversizedSamples
                observedOversized = count
                return count >= 1
            }) {
                break
            }
        }
        #expect(observedOversized >= 1)
        #expect(ZenohSession.processAllocationStats().totalAllocations == allocBeforeOver)

        // Ensure profile subscriptions have propagated through zenohd before sending the single large frame.
        let readyPayload: [UInt8] = [0xA1, 0x6B] + Array("privateData".utf8) + [0xA1, 0x65] + Array("ready".utf8) + [0xF5]
        let pinger = Task {
            while !Task.isCancelled {
                _ = await sender.publish(.channel(identifier: "control", payload: readyPayload))
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { pinger.cancel() }
        let readyEvent = try await waitForLiveEvent(&smallIterator, matching: readyPayload, timeout: .seconds(15))
        #expect(readyEvent.value == readyPayload)
        pinger.cancel()

        // 3. Exact-limit round-trip + concurrent small control message progress.
        let smallPayload: [UInt8] = [0xA1, 0x6B] + Array("privateData".utf8) + [0xA1, 0x62, 0x6F, 0x6B, 0xF5]
        let roundStart = ContinuousClock.now
        let largeWaiter = Task { try await waitForLiveEvent(&largeIterator, matching: exactPayload, timeout: .seconds(60)) }
        let smallWaiter = Task { try await waitForLiveEvent(&smallIterator, matching: smallPayload, timeout: .seconds(45)) }

        #expect(await sender.publish(.channel(identifier: "large", payload: exactPayload)) == .accepted)
        let controlStart = ContinuousClock.now
        #expect(await sender.publish(.channel(identifier: "control", payload: smallPayload)) == .accepted)

        let deliveredSmall = try await smallWaiter.value
        let controlElapsed = controlStart.duration(to: .now)
        let deliveredLarge = try await largeWaiter.value
        let totalElapsed = roundStart.duration(to: .now)

        #expect(deliveredSmall.value == smallPayload)
        #expect(deliveredLarge.value.count == limit)
        #expect(deliveredLarge.value.first == exactPayload.first)
        #expect(deliveredLarge.value.last == exactPayload.last)

        let rssMid = liveMemoryLine()
        let receiverRetention = receiverBinding.retentionSnapshot()
        #expect(receiverRetention.peakPollBatchBytes <= receiverRetention.pollBatchByteLimit)

        await sender.stop()
        await receiver.stop()

        let senderDiag = await sender.diagnosticsSnapshot()
        let receiverDiag = await receiver.diagnosticsSnapshot()
        #expect(senderDiag.outboundRetention?.bytes == 0)
        #expect(receiverDiag.ingressRetention?.bytes == 0)
        let finalRetention = receiverBinding.retentionSnapshot()
        #expect(finalRetention.readySampleFrames == 0)
        #expect(finalRetention.readySampleBytes == 0)
        #expect(finalRetention.pollBatchFrames == 0)
        #expect(finalRetention.pollBatchBytes == 0)
        #expect(finalRetention.activeCSampleAllocations == 0)
        #expect(finalRetention.activeCSampleBytes == 0)
        let rssEnd = liveMemoryLine()
        print("ZENOH_LIVE_HOSTED limit=\(limit) controlElapsed=\(controlElapsed) totalElapsed=\(totalElapsed) peakReadyBytes=\(finalRetention.peakReadySampleBytes) peakBatchBytes=\(finalRetention.peakPollBatchBytes) start=(\(rssStart)) mid=(\(rssMid)) end=(\(rssEnd))")
    }

    private func hostedChannelCBORFrame(count: Int) -> [UInt8] {
        // map(1) + "privateData"(12) + map(1) + "blob"(5) + bstr32(5) = 24 bytes header.
        let headerBytes = 24
        let blobLength = max(0, count - headerBytes)
        var frame = [UInt8](repeating: 0x61, count: headerBytes + blobLength)
        let prefix: [UInt8] = [0xA1, 0x6B] + Array("privateData".utf8) + [0xA1, 0x64] + Array("blob".utf8) + [0x5A] +
            [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: blobLength >> $0) }
        frame.replaceSubrange(0..<prefix.count, with: prefix)
        return frame
    }

    private func waitForLiveEvent(
        _ iterator: inout RuntimeEventStream.AsyncIterator,
        matching expectedPayload: [UInt8],
        timeout: Duration
    ) async throws -> RuntimeEventValue {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            guard let event = await iterator.next() else {
                throw ZenohLiveTestFailure.timeout("event stream closed before delivery")
            }
            if event.value == expectedPayload {
                return event
            }
        }
        throw ZenohLiveTestFailure.timeout("channel delivery")
    }

    private func liveMemoryLine() -> String {
        #if os(Linux)
        guard let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8) else { return "" }
        return status.split(separator: "\n")
            .filter { $0.hasPrefix("VmRSS:") || $0.hasPrefix("VmHWM:") }
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .joined(separator: " ")
        #else
        return ""
        #endif
    }

    func findUnusedLoopbackPort() throws -> UInt16 {
        #if os(Linux)
        let sock = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard sock >= 0 else { throw ZenohLiveTestFailure.timeout("socket allocation") }
        defer { close(sock) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(sock, $0, length)
            }
        }
        guard bound == 0 else { throw ZenohLiveTestFailure.timeout("ephemeral port bind") }
        let read = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(sock, $0, &length)
            }
        }
        guard read == 0 else { throw ZenohLiveTestFailure.timeout("getsockname") }
        return UInt16(bigEndian: addr.sin_port)
    }

    func startDedicatedRouter(at path: String, endpoint: String) throws -> Process {
        let router = Process()
        router.executableURL = URL(fileURLWithPath: path)
        router.arguments = ["-l", endpoint]
        router.standardOutput = FileHandle.nullDevice
        router.standardError = FileHandle.nullDevice
        try router.run()
        return router
    }
}

enum ZenohLiveTestFailure: Error, LocalizedError {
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
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            guard let self else { return }
            self.lock.withLock { self.storage += String(decoding: data, as: UTF8.self) }
        }
    }

    var text: String { lock.withLock { storage } }
}

final class LiveFrameRecorder: @unchecked Sendable {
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

    /// Returns the sequence numbers of the burst frames received on `route`.
    func sequences(route: String) -> [Int] {
        snapshot().compactMap { frame in
            guard case .externalIo(route, let payload, _) = frame else { return nil }
            return burstSequence(payload)
        }
    }

    func append(_ frame: RuntimeInboundFrame) { lock.withLock { storage.append(frame) }
    }
}

/// Reads the number at the end of a payload from the `flood` mode of the C peer.
private func burstSequence(_ payload: [UInt8]) -> Int {
    payload.suffix(2).reduce(0) { $0 << 8 | Int($1) } - 256
}

private final class LiveFailureRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [RuntimeTransportFailure] = []

    var codes: [AxolotyError.RuntimeErrorCode] { lock.withLock { storage.map(\.code) } }

    func append(_ failure: RuntimeTransportFailure) { lock.withLock { storage.append(failure) } }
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

    func waitForFirstFrame() async -> Bool {
        await firstFrame.signalled(within: .seconds(15))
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
        let firstReceiver = LiveFrameRecorder()
        let secondReceiver = LiveFrameRecorder()
        let hub = try ZenohBinding(configuration: ZenohBindingConfiguration(mode: .peer, multicastScoutingEnabled: true))
        let first = try ZenohBinding(configuration: ZenohBindingConfiguration(mode: .peer, multicastScoutingEnabled: true))
        let second = try ZenohBinding(configuration: ZenohBindingConfiguration(mode: .peer, multicastScoutingEnabled: true))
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

    /// Peers that share gossip and multicast needed about 10 seconds for all links
    /// on macOS (#1280). Each peer sends one message only, so a missing link fails.
    @Test("four peers have all links soon after the start")
    func fourPeersLinkSoon() async throws {
        let route = "external/peer/\(UUID().uuidString.lowercased())"
        let recorders = (0..<4).map { _ in LiveFrameRecorder() }
        let bindings = try (0..<4).map { _ in try ZenohBinding(configuration: ZenohBindingConfiguration(mode: .peer)) }
        try await withStoppedBindings(bindings) {
            for (binding, recorder) in zip(bindings, recorders) {
                try await binding.start { frame in recorder.append(frame) }
                try await binding.perform(.externalRouteActivated(transition(route)))
            }
            try await Task.sleep(for: .seconds(3))
            for (index, binding) in bindings.enumerated() {
                try await binding.perform(.publish(RuntimeOutboundMessage(route: route, payload: [UInt8(index)])))
            }
            try await Task.sleep(for: .seconds(1))
            for (receiver, recorder) in recorders.enumerated() {
                for sender in 0..<4 where sender != receiver {
                    #expect(
                        recorder.contains(route: route, payload: [UInt8(sender)]),
                        "peer \(receiver) did not receive the message of peer \(sender)"
                    )
                }
            }
        }
    }

    func transition(_ route: String) throws(ProtocolError) -> OwnedExternalRouteTransition {
        try OwnedExternalRouteTransition(sourceID: .zero, actorID: .zero, route: Array(route.utf8))
    }

    func withStoppedBindings(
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

    func publishUntil(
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
