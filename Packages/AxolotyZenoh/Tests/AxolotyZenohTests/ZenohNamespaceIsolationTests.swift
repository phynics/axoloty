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
import AxolotyObjectModel
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@_spi(AxolotyExperimental) import AxolotyStaticRuntime
import AxolotyWire
@testable import AxolotyZenoh
@testable import AxolotyZenohCore
@testable import AxolotyProtocolTraceTestSupport

extension ZenohLiveIntegrationTests {
    private static let isoCommonID = UUID16(parsing: "30000000-0000-4000-8000-000000000001")!
    private static let isoHostedID = UUID16(parsing: "30000000-0000-4000-8000-000000000002")!
    private static let isoHostedPeerID = UUID16(parsing: "30000000-0000-4000-8000-000000000003")!
    private static let isoConstrainedID = UUID16(parsing: "30000000-0000-4000-8000-000000000004")!
    private static let isoConstrainedFramedID = UUID16(parsing: "30000000-0000-4000-8000-000000000005")!
    private static let isoLeasedPeerID = UUID16(parsing: "30000000-0000-4000-8000-000000000006")!
    private static let isoLeasedPeerIDString = "30000000-0000-4000-8000-000000000006"
    private static let isoConstrainedIDString = "30000000-0000-4000-8000-000000000004"
    private static let isoCommonIoSourceID = "30000000-0000-4000-8000-000000000011"
    private static let isoCommonIoActorID = "30000000-0000-4000-8000-000000000012"
    private static let isoHostedIoSourceID = "30000000-0000-4000-8000-000000000021"
    private static let isoHostedIoActorID = "30000000-0000-4000-8000-000000000022"
    private static let isoSharedIoSourceID = "30000000-0000-4000-8000-000000000031"
    private static let isoSharedIoActorID = "30000000-0000-4000-8000-000000000032"

    @Test("qualifies Topology A namespace isolation (2 KiB common vs 8 MiB hosted) before and after router restart")
    func topologyANamespaceIsolationBeforeAndAfterRouterRestart() async throws {
        let routerPath = try #require(ProcessInfo.processInfo.environment["AXOLOTY_ZENOH_LIVE_ROUTER"])
        let port = try isoUnusedLoopbackPort()
        let dedicatedEndpoint = "tcp/127.0.0.1:\(port)"
        let initialRouter = try isoStartRouter(at: routerPath, endpoint: dedicatedEndpoint)
        var restartedRouter: Process?
        defer {
            if initialRouter.isRunning { kill(initialRouter.processIdentifier, SIGKILL) }
            initialRouter.waitUntilExit()
            if let restartedRouter {
                if restartedRouter.isRunning { kill(restartedRouter.processIdentifier, SIGKILL) }
                restartedRouter.waitUntilExit()
            }
        }
        try await Task.sleep(for: .milliseconds(300))

        let eightMiB = 8 * 1024 * 1024
        let commonNamespace = "common"
        let hostedNamespace = "hosted"
        let presence = try RuntimePresenceConfiguration(leaseMS: 2_000)

        let commonBinding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [dedicatedEndpoint]))
        let hostedBinding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [dedicatedEndpoint], maximumPayloadBytes: eightMiB))
        let hostedPeerBinding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [dedicatedEndpoint], maximumPayloadBytes: eightMiB))

        let hostedLimits = try RuntimeHostedLimits(maximumPayloadBytes: eightMiB)
        let hostedCapacities = RuntimeCapacities(hosted: hostedLimits, base: try RuntimeCapacities())

        var commonBuilder = try RuntimeBuilder(
            identity: try RuntimeIdentity(id: Self.isoCommonID, name: "app-common"),
            namespace: commonNamespace,
            presence: presence
        )
        let commonChannels = try commonBuilder.events(matching: .channel(identifier: "telemetry"))
        let commonResolves = try commonBuilder.events(matching: .family(.resolve))
        let commonRetrieves = try commonBuilder.events(matching: .family(.retrieve))
        let commonReturns = try commonBuilder.events(matching: .family(.returnEvent))
        let commonIovEvents = try commonBuilder.events(matching: .family(.ioValue))
        try isoRegisterIOEndpoints(
            &commonBuilder,
            sourceID: Self.isoCommonIoSourceID,
            actorID: Self.isoCommonIoActorID,
            sharedSourceID: Self.isoSharedIoSourceID,
            sharedActorID: Self.isoSharedIoActorID,
            namespace: commonNamespace
        )
        let commonRuntime = AxolotyRuntime(definition: try commonBuilder.finish(), transport: commonBinding)

        var hostedBuilder = try RuntimeBuilder(
            identity: try RuntimeIdentity(id: Self.isoHostedID, name: "app-hosted"),
            namespace: hostedNamespace,
            capacities: hostedCapacities,
            presence: presence
        )
        let hostedChannels = try hostedBuilder.events(matching: .channel(identifier: "large"))
        let hostedSmallChannels = try hostedBuilder.events(matching: .channel(identifier: "ready"))
        let hostedReady2Channels = try hostedBuilder.events(matching: .channel(identifier: "ready2"))
        let hostedResolves = try hostedBuilder.events(matching: .family(.resolve))
        let hostedIovEvents = try hostedBuilder.events(matching: .family(.ioValue))
        try isoRegisterIOEndpoints(
            &hostedBuilder,
            sourceID: Self.isoHostedIoSourceID,
            actorID: Self.isoHostedIoActorID,
            sharedSourceID: Self.isoSharedIoSourceID,
            sharedActorID: Self.isoSharedIoActorID,
            namespace: hostedNamespace
        )
        let hostedRuntime = AxolotyRuntime(definition: try hostedBuilder.finish(), transport: hostedBinding)

        var hostedPeerBuilder = try RuntimeBuilder(
            identity: try RuntimeIdentity(id: Self.isoHostedPeerID, name: "hosted-peer"),
            namespace: hostedNamespace,
            capacities: hostedCapacities,
            presence: presence
        )
        _ = try hostedPeerBuilder.respond(to: .discover) { _ in
            .response(TracePayloadCBOR.encode(#"{"object":{"objectId":"30000000-0000-4000-8000-0000000000f1","coreType":"CoatyObject","objectType":"coaty.CoatyObject","name":"hosted-peer"}}"#))
        }
        let hostedPeer = AxolotyRuntime(definition: try hostedPeerBuilder.finish(), transport: hostedPeerBinding)

        // Session 4 (4/4 in-process ZenohSession slots): constrained 2 KiB observer holding
        // narrow DSC/*/* plus broader */*, */*/*, and /** subscriptions on `common`.
        var constrained = ConstrainedZenohRig(endpoint: dedicatedEndpoint)
        var static2k = try StaticRuntime<16, 2048>(
            registryID: ObjectID(uuid: Self.isoConstrainedID),
            wireCodec: WireCodec(profile: .axoloty1CBOR)
        )
        var staticFramed = try StaticFramedRuntime<16, 8056, 512>(
            registryID: ObjectID(uuid: Self.isoConstrainedFramedID),
            wireCodec: WireCodec(profile: .axoloty1CBOR)
        )

        do {
            try await commonRuntime.start()
            try await hostedRuntime.start()
            try await hostedPeer.start()
            try constrained.openAndSubscribe(namespace: commonNamespace)

            let connectDeadline = ContinuousClock.now + .seconds(12)
            var allConnected = false
            while ContinuousClock.now < connectDeadline {
                if Self.isoRouterCount(commonBinding) > 0 &&
                    Self.isoRouterCount(hostedBinding) > 0 &&
                    Self.isoRouterCount(hostedPeerBinding) > 0 &&
                    constrained.connectedRouterCount > 0 {
                    allConnected = true
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard allConnected else { throw IsoTestError.timeout("all four Zenoh sessions connected to dedicated router") }

            var commonChIt = commonChannels.makeAsyncIterator()
            var commonResIt = commonResolves.makeAsyncIterator()
            var commonRetIt = commonRetrieves.makeAsyncIterator()
            var commonRtnIt = commonReturns.makeAsyncIterator()
            var commonIovIt = commonIovEvents.makeAsyncIterator()
            var hostedChIt = hostedChannels.makeAsyncIterator()
            var hostedReadyIt = hostedSmallChannels.makeAsyncIterator()
            var hostedReady2It = hostedReady2Channels.makeAsyncIterator()
            var hostedResIt = hostedResolves.makeAsyncIterator()
            var hostedIovIt = hostedIovEvents.makeAsyncIterator()
            var commonExpiries = await commonRuntime.presenceExpiries().makeAsyncIterator()

            // Wait for hosted presence isolation: hostedRuntime observes hostedPeer; commonRuntime
            // keeps only its own local presence record.
            let commonActiveBaseline = await commonRuntime.diagnosticsSnapshot().activeObjects
            try await isoWaitFor("hosted peer axoloty/1 presence observed on hosted only") {
                await hostedRuntime.diagnosticsSnapshot().lastPresence?.sourceID == Self.isoHostedPeerID
            }
            let commonPresence = await commonRuntime.diagnosticsSnapshot()
            #expect(commonPresence.activeObjects == commonActiveBaseline)
            #expect(commonPresence.lastPresence?.sourceID != Self.isoHostedPeerID)

            // Wait for Zenoh router subscription propagation on both namespaces.
            try await isoWaitForConstrainedDelivery(commonRuntime: commonRuntime, constrained: &constrained)
            constrained.clearObserved()
            try await isoWaitForCommonRuntimeReceives(commonRuntime: commonRuntime, constrained: &constrained)
            try await isoWaitForHostedReadyDelivery(
                sender: hostedPeer,
                hostedRuntime: hostedRuntime,
                channelID: "ready"
            )

            try await isoPingHostedReady(
                sender: hostedPeer,
                iterator: &hostedReadyIt,
                channelID: "ready"
            )

            // 1. Common discovery (answered by StaticRuntime<16, 2048>), Query, Call, Channel,
            //    axoloty/1 presence expiry, and hosted 8 MiB exchange before router restart.
            try await isoExerciseRound(
                commonRuntime: commonRuntime,
                hostedRuntime: hostedRuntime,
                hostedPeer: hostedPeer,
                constrained: &constrained,
                static2k: &static2k,
                staticFramed: &staticFramed,
                commonChIt: &commonChIt,
                commonResIt: &commonResIt,
                commonRetIt: &commonRetIt,
                commonRtnIt: &commonRtnIt,
                hostedChIt: &hostedChIt,
                hostedResIt: &hostedResIt,
                eightMiB: eightMiB,
                phase: "initial"
            )

            // Verify axoloty/1 presence lease admission and expiry on `common` without touching `hosted`.
            let leasedPayload = TracePayloadCBOR.encode(
                #"{"object":{"objectId":"30000000-0000-4000-8000-0000000000a9","coreType":"CoatyObject","objectType":"coaty.CoatyObject","name":"leased-common"},"leaseMs":2000,"ownerEpoch":1}"#
            )
            constrained.publish(
                route: "axoloty/1/common/ADV:CoatyObject/\(Self.isoLeasedPeerIDString)",
                payload: leasedPayload
            )
            try await isoWaitFor("common runtime records leased peer object") {
                await commonRuntime.diagnosticsSnapshot().activeObjects == commonActiveBaseline + 1
            }
            try await isoWaitFor("common runtime expires leased peer object", timeout: .seconds(10)) {
                await commonRuntime.diagnosticsSnapshot().activeObjects == commonActiveBaseline
            }
            let expired = try #require(await commonExpiries.next())
            #expect(expired.sourceID == Self.isoLeasedPeerID)
            #expect(await hostedRuntime.diagnosticsSnapshot().activeObjects >= 1)

            // 2. Pre-publication rejection on common (> 2,048 B).
            let over2kChannel = isoChannelCBORFrame(count: WireBufferConfig.maxPayloadSize + 1)
            let over2kRequest = isoPaddedDiscoverCBOR(count: WireBufferConfig.maxPayloadSize + 1)
            let over2kResolve = isoPaddedAdvertiseCBOR(objectID: "30000000-0000-4000-8000-000000000099", count: WireBufferConfig.maxPayloadSize + 1)
            let badCorr = UUID16(parsing: "30000000-0000-4000-8000-0000000000aa")!
            #expect(await commonRuntime.publish(.channel(identifier: "telemetry", payload: over2kChannel)) == .rejected(.capacityExceeded))
            #expect(await commonRuntime.request(.discover(correlationID: badCorr, payload: over2kRequest, timeoutMS: 5_000)) == .rejected(.capacityExceeded))
            #expect(await commonRuntime.respond(.resolve(correlationID: badCorr, payload: over2kResolve)) == .rejected(.capacityExceeded))

            // 3. Defensive receive rejection (commonRuntime, StaticRuntime<16, 2048>, StaticFramedRuntime<16, 8056, 512>).
            try await isoVerifyDefensiveReceiveRejection(
                commonRuntime: commonRuntime,
                static2k: &static2k,
                staticFramed: &staticFramed,
                eightMiBFrame: isoChannelCBORFrame(count: eightMiB)
            )

            // 4. Kill and restart zenohd on the same endpoint -> verify recovery and post-restart isolation.
            kill(initialRouter.processIdentifier, SIGKILL)
            initialRouter.waitUntilExit()
            let reconnectDeadline = ContinuousClock.now + .seconds(12)
            var reconnecting = false
            while ContinuousClock.now < reconnectDeadline {
                let commonReconnecting = await commonRuntime.state() == .reconnecting
                let hostedReconnecting = await hostedRuntime.state() == .reconnecting
                let peerReconnecting = await hostedPeer.state() == .reconnecting
                if commonReconnecting && hostedReconnecting && peerReconnecting {
                    reconnecting = true
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard reconnecting else { throw IsoTestError.timeout("runtimes enter reconnecting after zenohd SIGKILL") }

            let replacement = try isoStartRouter(at: routerPath, endpoint: dedicatedEndpoint)
            restartedRouter = replacement
            let recoverDeadline = ContinuousClock.now + .seconds(15)
            var recovered = false
            while ContinuousClock.now < recoverDeadline {
                let commonRunning = await commonRuntime.state() == .running
                let hostedRunning = await hostedRuntime.state() == .running
                let peerRunning = await hostedPeer.state() == .running
                if commonRunning && hostedRunning && peerRunning && constrained.connectedRouterCount > 0 {
                    recovered = true
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard recovered else { throw IsoTestError.timeout("all Zenoh runtimes recover to running") }

            // Wait for router subscription restoration in both directions before re-running the round.
            try await isoWaitForConstrainedDelivery(commonRuntime: commonRuntime, constrained: &constrained)
            constrained.clearObserved()
            try await isoWaitForCommonRuntimeReceives(commonRuntime: commonRuntime, constrained: &constrained)
            try await isoWaitForHostedReadyDelivery(
                sender: hostedPeer,
                hostedRuntime: hostedRuntime,
                channelID: "ready2"
            )
            try await isoPingHostedReady(sender: hostedPeer, iterator: &hostedReady2It, channelID: "ready2")

            try await isoExerciseRound(
                commonRuntime: commonRuntime,
                hostedRuntime: hostedRuntime,
                hostedPeer: hostedPeer,
                constrained: &constrained,
                static2k: &static2k,
                staticFramed: &staticFramed,
                commonChIt: &commonChIt,
                commonResIt: &commonResIt,
                commonRetIt: &commonRetIt,
                commonRtnIt: &commonRtnIt,
                hostedChIt: &hostedChIt,
                hostedResIt: &hostedResIt,
                eightMiB: eightMiB,
                phase: "post-restart"
            )

            // 5. External IO route boundary audit on Zenoh.
            try await isoVerifyExternalRouteBoundary(
                commonRuntime: commonRuntime,
                hostedRuntime: hostedRuntime,
                hostedPeerBinding: hostedPeerBinding,
                commonIovIt: &commonIovIt,
                hostedIovIt: &hostedIovIt,
                static2k: &static2k
            )

            constrained.close()
            await commonRuntime.stop()
            await hostedRuntime.stop()
            await hostedPeer.stop()

            #expect(await hostedRuntime.diagnosticsSnapshot().ingressRetention?.bytes == 0)
            #expect(await hostedRuntime.diagnosticsSnapshot().outboundRetention?.bytes == 0)
            #expect(await hostedPeer.diagnosticsSnapshot().outboundRetention?.bytes == 0)
            #expect(hostedBinding.retentionSnapshot().readySampleBytes == 0)
            #expect(hostedBinding.retentionSnapshot().pollBatchBytes == 0)
            #expect(ZenohSession.processAllocationStats().activeAllocations == 0)
        } catch {
            constrained.close()
            await commonRuntime.stop()
            await hostedRuntime.stop()
            await hostedPeer.stop()
            throw error
        }
    }

    private func isoExerciseRound(
        commonRuntime: AxolotyRuntime,
        hostedRuntime: AxolotyRuntime,
        hostedPeer: AxolotyRuntime,
        constrained: inout ConstrainedZenohRig,
        static2k: inout StaticRuntime<16, 2048>,
        staticFramed: inout StaticFramedRuntime<16, 8056, 512>,
        commonChIt: inout RuntimeEventStream.AsyncIterator,
        commonResIt: inout RuntimeEventStream.AsyncIterator,
        commonRetIt: inout RuntimeEventStream.AsyncIterator,
        commonRtnIt: inout RuntimeEventStream.AsyncIterator,
        hostedChIt: inout RuntimeEventStream.AsyncIterator,
        hostedResIt: inout RuntimeEventStream.AsyncIterator,
        eightMiB: Int,
        phase: String
    ) async throws {
        let commonOversizedBefore = await commonRuntime.diagnosticsSnapshot().oversizedSamples
        let constrainedOversizedBefore = constrained.oversizedCount
        let suffix = phase == "initial" ? "1" : "2"

        // Simultaneous Discover with identical correlationID on common and hosted.
        let sharedCorr = UUID16(parsing: "40000000-0000-4000-8000-00000000000\(suffix)")!
        let discoverPayload = TracePayloadCBOR.encode(#"{"objectTypes":["coaty.CoatyObject"]}"#)
        #expect(await commonRuntime.request(.discover(correlationID: sharedCorr, payload: discoverPayload, timeoutMS: 10_000)) == .accepted)
        #expect(await hostedRuntime.request(.discover(correlationID: sharedCorr, payload: discoverPayload, timeoutMS: 10_000)) == .accepted)

        // Constrained DSC responder receives common Discover on axoloty/1/common/DSC/*/*,
        // runs StaticRuntime<16, 2048>, and publishes CBOR RSV back.
        try await isoPollUntil("constrained DSC receives common Discover in \(phase)", constrained: &constrained) { rig in
            rig.dscFrames.contains { $0.route.hasPrefix("axoloty/1/common/DSC/") }
        }
        if let dscFrame = constrained.dscFrames.last(where: { $0.route.hasPrefix("axoloty/1/common/DSC/") }) {
            let dscOutcome = Array(dscFrame.route.utf8).withUnsafeBufferPointer { r in
                dscFrame.payload.withUnsafeBufferPointer { p in
                    static2k.receive(
                        topic: ByteSlice(bytes: r.baseAddress!, length: r.count),
                        payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                        nowMS: 10
                    )
                }
            }
            #expect(dscOutcome == .accepted)
            _ = static2k.drain { _ in }
            let resolvePayload = TracePayloadCBOR.encode(
                #"{"object":{"objectId":"30000000-0000-4000-8000-0000000000d1","coreType":"CoatyObject","objectType":"coaty.CoatyObject","name":"static-common"}}"#
            )
            let corrHex = dscFrame.route.split(separator: "/").last.map(String.init) ?? ""
            constrained.publish(
                route: "axoloty/1/common/RSV/\(Self.isoConstrainedIDString)/\(corrHex)",
                payload: resolvePayload
            )
        }

        let commonResolve = try await isoNextEvent(&commonResIt, label: "common Resolve \(phase)")
        let hostedResolve = try await isoNextEvent(&hostedResIt, label: "hosted Resolve \(phase)")
        #expect(commonResolve.context.namespace == "common")
        #expect(commonResolve.context.sourceID == Self.isoConstrainedID)
        #expect(hostedResolve.context.namespace == "hosted")
        #expect(hostedResolve.context.sourceID == Self.isoHostedPeerID)
        #expect(await commonRuntime.cancel(correlationID: sharedCorr))
        #expect(await hostedRuntime.cancel(correlationID: sharedCorr))

        // Common Query/Retrieve and Call/Return.
        let queryCorr = UUID16(parsing: "40000000-0000-4000-8000-00000000001\(suffix)")!
        let callCorr = UUID16(parsing: "40000000-0000-4000-8000-00000000002\(suffix)")!
        #expect(await commonRuntime.request(.query(correlationID: queryCorr, payload: TracePayloadCBOR.encode("{}"), timeoutMS: 10_000)) == .accepted)
        try await isoPollUntil("constrained observes common QRY in \(phase)", constrained: &constrained) { rig in
            rig.wildcardFrames.contains { $0.route.hasPrefix("axoloty/1/common/QRY/") }
        }
        let qryHex = constrained.wildcardFrames.last(where: { $0.route.hasPrefix("axoloty/1/common/QRY/") })!
            .route.split(separator: "/").last.map(String.init)!
        constrained.publish(
            route: "axoloty/1/common/RTV/\(Self.isoConstrainedIDString)/\(qryHex)",
            payload: TracePayloadCBOR.encode(#"{"objects":[]}"#)
        )
        let retrieve = try await isoNextEvent(&commonRetIt, label: "common Retrieve \(phase)")
        #expect(retrieve.context.sourceID == Self.isoConstrainedID)
        #expect(await commonRuntime.cancel(correlationID: queryCorr))

        #expect(await commonRuntime.request(.call(correlationID: callCorr, operation: "ping", payload: TracePayloadCBOR.encode("{}"), timeoutMS: 10_000)) == .accepted)
        try await isoPollUntil("constrained observes common CLL in \(phase)", constrained: &constrained) { rig in
            rig.wildcardFrames.contains { $0.route.hasPrefix("axoloty/1/common/CLL:ping/") }
        }
        let cllHex = constrained.wildcardFrames.last(where: { $0.route.hasPrefix("axoloty/1/common/CLL:ping/") })!
            .route.split(separator: "/").last.map(String.init)!
        constrained.publish(
            route: "axoloty/1/common/RTN/\(Self.isoConstrainedIDString)/\(cllHex)",
            payload: TracePayloadCBOR.encode(#"{"result":{"ok":true}}"#)
        )
        let rtn = try await isoNextEvent(&commonRtnIt, label: "common Return \(phase)")
        #expect(rtn.context.sourceID == Self.isoConstrainedID)
        #expect(await commonRuntime.cancel(correlationID: callCorr))

        // Common Channel telemetry -> received by commonRuntime AND fed into StaticFramedRuntime.
        let telemetry = TracePayloadCBOR.encode(#"{"privateData":{"phase":"\#(phase)","tempC":21}}"#)
        let telemetryRoute = "axoloty/1/common/CHN:telemetry/\(Self.isoConstrainedIDString)"
        constrained.publish(route: telemetryRoute, payload: telemetry)
        let commonChannel = try await isoNextEvent(&commonChIt, label: "common Channel \(phase)")
        #expect(commonChannel.value == telemetry)
        let framedOutcome = Array(telemetryRoute.utf8).withUnsafeBufferPointer { r in
            telemetry.withUnsafeBufferPointer { p in
                staticFramed.receive(
                    topic: ByteSlice(bytes: r.baseAddress!, length: r.count),
                    payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                    nowMS: 12
                )
            }
        }
        #expect(framedOutcome == .accepted)
        _ = staticFramed.drain { _ in }

        // Hosted 8 MiB CBOR Channel exchange.
        let largeFrame = isoChannelCBORFrame(count: eightMiB)
        #expect(largeFrame.count == eightMiB)
        let publisher = Task { await hostedPeer.publish(.channel(identifier: "large", payload: largeFrame)) }
        let deliveredLarge = try await isoWaitForMatchingEvent(&hostedChIt, payload: largeFrame, label: "hosted 8 MiB \(phase)")
        #expect(await publisher.value == .accepted)
        #expect(deliveredLarge.value.count == eightMiB)

        // Drain all constrained subscriptions (DSC/*/*, */*, */*/*, /**) and verify ZERO hosted matches.
        try await Task.sleep(for: .milliseconds(100))
        constrained.pollAll()
        #expect(await commonRuntime.diagnosticsSnapshot().oversizedSamples == commonOversizedBefore)
        #expect(constrained.oversizedCount == constrainedOversizedBefore)
        #expect(constrained.observedRoutes.allSatisfy { !$0.hasPrefix("axoloty/1/hosted/") })
    }

    private func isoVerifyDefensiveReceiveRejection(
        commonRuntime: AxolotyRuntime,
        static2k: inout StaticRuntime<16, 2048>,
        staticFramed: inout StaticFramedRuntime<16, 8056, 512>,
        eightMiBFrame: [UInt8]
    ) async throws {
        let over2k = isoChannelCBORFrame(count: 2_049)
        let exact8056 = isoChannelCBORFrame(count: 8_056)
        let over8056 = isoChannelCBORFrame(count: 8_057)
        let commonRoute = "axoloty/1/common/CHN:defensive/\(Self.isoConstrainedIDString)"
        let externalRoute = "external/common/defensive"

        #expect(await commonRuntime.receive(.profile(route: commonRoute, payload: over2k, nowMS: 1)) == .rejected(.capacityExceeded))
        #expect(await commonRuntime.receive(.profile(route: commonRoute, payload: eightMiBFrame, nowMS: 2)) == .rejected(.capacityExceeded))
        #expect(await commonRuntime.receive(.externalIo(route: externalRoute, payload: over2k, nowMS: 3)) == .rejected(.capacityExceeded))

        let staticBefore = static2k.state
        for oversized in [over2k, eightMiBFrame] {
            let topicOutcome = Array(commonRoute.utf8).withUnsafeBufferPointer { r in
                oversized.withUnsafeBufferPointer { p in
                    static2k.receive(
                        topic: ByteSlice(bytes: r.baseAddress!, length: r.count),
                        payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                        nowMS: 4
                    )
                }
            }
            #expect(topicOutcome == ProtocolProcessOutcome.rejected(.capacityExceeded))
            let extOutcome = Array(externalRoute.utf8).withUnsafeBufferPointer { r in
                oversized.withUnsafeBufferPointer { p in
                    static2k.receive(
                        externalRoute: ByteSlice(bytes: r.baseAddress!, length: r.count),
                        payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                        nowMS: 5,
                        classifier: ExactProtocolRouteClassifier(externalRoute: "external/common/defensive")
                    )
                }
            }
            #expect(extOutcome == ProtocolProcessOutcome.rejected(.capacityExceeded))
        }
        #expect(static2k.state == staticBefore)
        #expect(static2k.actionCount == 0)

        let accepted8056 = Array(commonRoute.utf8).withUnsafeBufferPointer { r in
            exact8056.withUnsafeBufferPointer { p in
                staticFramed.receive(
                    topic: ByteSlice(bytes: r.baseAddress!, length: r.count),
                    payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                    nowMS: 6
                )
            }
        }
        #expect(accepted8056 == .accepted)
        _ = staticFramed.drain { _ in }

        let framedBefore = staticFramed.state
        for oversized in [over8056, eightMiBFrame] {
            let outcome = Array(commonRoute.utf8).withUnsafeBufferPointer { r in
                oversized.withUnsafeBufferPointer { p in
                    staticFramed.receive(
                        topic: ByteSlice(bytes: r.baseAddress!, length: r.count),
                        payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                        nowMS: 7
                    )
                }
            }
            #expect(outcome == ProtocolProcessOutcome.rejected(.capacityExceeded))
        }
        #expect(staticFramed.state == framedBefore)
        #expect(staticFramed.actionCount == 0)
    }

    private func isoVerifyExternalRouteBoundary(
        commonRuntime: AxolotyRuntime,
        hostedRuntime: AxolotyRuntime,
        hostedPeerBinding: ZenohBinding,
        commonIovIt: inout RuntimeEventStream.AsyncIterator,
        hostedIovIt: inout RuntimeEventStream.AsyncIterator,
        static2k: inout StaticRuntime<16, 2048>
    ) async throws {
        let commonDistinct = "external/common/sensor"
        let hostedDistinct = "external/hosted/blob"
        let sharedRoute = "external/shared/io"

        let commonAsc = TracePayloadCBOR.encode(#"{"ioSourceId":"\#(Self.isoCommonIoSourceID)","ioActorId":"\#(Self.isoCommonIoActorID)","associatingRoute":"\#(commonDistinct)"}"#)
        let hostedAsc = TracePayloadCBOR.encode(#"{"ioSourceId":"\#(Self.isoHostedIoSourceID)","ioActorId":"\#(Self.isoHostedIoActorID)","associatingRoute":"\#(hostedDistinct)"}"#)
        #expect(await commonRuntime.receive(.profile(
            route: "axoloty/1/common/ASC:ctx/\(Self.isoCommonIoSourceID)", payload: commonAsc, nowMS: 20
        )) == .accepted)
        #expect(await hostedRuntime.receive(.profile(
            route: "axoloty/1/hosted/ASC:ctx/\(Self.isoHostedIoSourceID)", payload: hostedAsc, nowMS: 20
        )) == .accepted)

        try await isoWaitFor("distinct Zenoh external routes subscribed") {
            let cActive = await commonRuntime.diagnosticsSnapshot().activeExternalSubscriptions == 1
            let hActive = await hostedRuntime.diagnosticsSnapshot().activeExternalSubscriptions == 1
            return cActive && hActive
        }

        let oversizedForCommon = Array(repeating: UInt8(0x5A), count: 4_096)
        let sharedOversized = Array(repeating: UInt8(0x5B), count: 4_096)
        let smallCommon = Array("ok".utf8)
        let commonOversizedBefore = await commonRuntime.diagnosticsSnapshot().oversizedSamples

        let hostedDistinctMsg = try RuntimeOutboundMessage(
            route: hostedDistinct, payload: oversizedForCommon, maximumPayloadBytes: 4_096
        )
        let commonDistinctMsg = try RuntimeOutboundMessage(route: commonDistinct, payload: smallCommon)
        let distinctPinger = Task {
            while !Task.isCancelled {
                try? await hostedPeerBinding.perform(.publish(hostedDistinctMsg))
                try? await hostedPeerBinding.perform(.publish(commonDistinctMsg))
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { distinctPinger.cancel() }
        let hostedEvent = try await isoWaitForMatchingEvent(&hostedIovIt, payload: oversizedForCommon, label: "hosted distinct external IO")
        let commonEvent = try await isoWaitForMatchingEvent(&commonIovIt, payload: smallCommon, label: "common distinct external IO")
        distinctPinger.cancel()
        #expect(hostedEvent.value == oversizedForCommon)
        #expect(commonEvent.value == smallCommon)
        #expect(await commonRuntime.diagnosticsSnapshot().oversizedSamples == commonOversizedBefore)

        // Shared external route name bypasses namespace isolation and triggers defensive receive rejection on common.
        let commonSharedAsc = TracePayloadCBOR.encode(#"{"ioSourceId":"\#(Self.isoSharedIoSourceID)","ioActorId":"\#(Self.isoSharedIoActorID)","associatingRoute":"\#(sharedRoute)"}"#)
        let hostedSharedAsc = TracePayloadCBOR.encode(#"{"ioSourceId":"\#(Self.isoSharedIoSourceID)","ioActorId":"\#(Self.isoSharedIoActorID)","associatingRoute":"\#(sharedRoute)"}"#)
        #expect(await commonRuntime.receive(.profile(
            route: "axoloty/1/common/ASC:ctx/\(Self.isoSharedIoSourceID)", payload: commonSharedAsc, nowMS: 21
        )) == .accepted)
        #expect(await hostedRuntime.receive(.profile(
            route: "axoloty/1/hosted/ASC:ctx/\(Self.isoSharedIoSourceID)", payload: hostedSharedAsc, nowMS: 21
        )) == .accepted)
        try await isoWaitFor("both runtimes subscribed to shared Zenoh external route") {
            let cActive = await commonRuntime.diagnosticsSnapshot().activeExternalSubscriptions == 2
            let hActive = await hostedRuntime.diagnosticsSnapshot().activeExternalSubscriptions == 2
            return cActive && hActive
        }

        let sharedOversizedMsg = try RuntimeOutboundMessage(
            route: sharedRoute, payload: sharedOversized, maximumPayloadBytes: 4_096
        )
        let sharedPinger = Task {
            while !Task.isCancelled {
                try? await hostedPeerBinding.perform(.publish(sharedOversizedMsg))
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { sharedPinger.cancel() }
        let sharedEvent = try await isoWaitForMatchingEvent(&hostedIovIt, payload: sharedOversized, label: "hosted shared external IO")
        #expect(sharedEvent.value == sharedOversized)
        try await isoWaitFor("common ZenohBinding drops oversized shared external IO before C malloc") {
            await commonRuntime.diagnosticsSnapshot().oversizedSamples >= commonOversizedBefore + 1
        }
        sharedPinger.cancel()
        #expect(await commonRuntime.state() == .running)

        let staticRejected = Array(sharedRoute.utf8).withUnsafeBufferPointer { r in
            oversizedForCommon.withUnsafeBufferPointer { p in
                static2k.receive(
                    externalRoute: ByteSlice(bytes: r.baseAddress!, length: r.count),
                    payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                    nowMS: 22,
                    classifier: ExactProtocolRouteClassifier(externalRoute: "external/shared/io")
                )
            }
        }
        #expect(staticRejected == ProtocolProcessOutcome.rejected(.capacityExceeded))
    }

    private func isoWaitForConstrainedDelivery(
        commonRuntime: AxolotyRuntime,
        constrained: inout ConstrainedZenohRig,
        timeout: Duration = .seconds(15)
    ) async throws {
        let payload = TracePayloadCBOR.encode(#"{"privateData":{"ping":true}}"#)
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            _ = await commonRuntime.publish(.channel(identifier: "ping", payload: payload))
            constrained.pollAll()
            if constrained.observedRoutes.contains(where: { $0.hasPrefix("axoloty/1/common/CHN:ping/") }) {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw IsoTestError.timeout("constrained session receives common channel after router start or restart")
    }

    private func isoWaitForCommonRuntimeReceives(
        commonRuntime: AxolotyRuntime,
        constrained: inout ConstrainedZenohRig,
        timeout: Duration = .seconds(15)
    ) async throws {
        let before = await commonRuntime.diagnosticsSnapshot().receivedFrames
        let payload = TracePayloadCBOR.encode(#"{"privateData":{"ping":true}}"#)
        let route = "axoloty/1/common/CHN:ping/\(Self.isoConstrainedIDString)"
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            constrained.publish(route: route, payload: payload)
            if await commonRuntime.diagnosticsSnapshot().receivedFrames > before { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw IsoTestError.timeout("common runtime receive path after router start or restart")
    }

    private func isoWaitForHostedReadyDelivery(
        sender: AxolotyRuntime,
        hostedRuntime: AxolotyRuntime,
        channelID: String,
        timeout: Duration = .seconds(15)
    ) async throws {
        let before = await hostedRuntime.diagnosticsSnapshot().receivedFrames
        let payload: [UInt8] = [0xA1, 0x6B] + Array("privateData".utf8) + [0xA1, 0x65] + Array("ready".utf8) + [0xF5]
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            _ = await sender.publish(.channel(identifier: channelID, payload: payload))
            if await hostedRuntime.diagnosticsSnapshot().receivedFrames > before { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw IsoTestError.timeout("hosted runtime receives \(channelID) after router start or restart")
    }

    private func isoPingHostedReady(
        sender: AxolotyRuntime,
        iterator: inout RuntimeEventStream.AsyncIterator,
        channelID: String
    ) async throws {
        let readyPayload: [UInt8] = [0xA1, 0x6B] + Array("privateData".utf8) + [0xA1, 0x65] + Array("ready".utf8) + [0xF5]
        let pinger = Task {
            while !Task.isCancelled {
                _ = await sender.publish(.channel(identifier: channelID, payload: readyPayload))
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { pinger.cancel() }
        let ready = try await isoWaitForMatchingEvent(&iterator, payload: readyPayload, label: "hosted ready ping")
        #expect(ready.value == readyPayload)
        pinger.cancel()
    }

    private static func isoRouterCount(_ binding: ZenohBinding) -> UInt32 {
        binding.stateLock.withLock {
            if case let .count(count) = binding.session.connectedRouterCount() { return count }
            return 0
        }
    }

    private func isoPollUntil(
        _ description: String,
        timeout: Duration = .seconds(12),
        constrained: inout ConstrainedZenohRig,
        condition: (inout ConstrainedZenohRig) -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            constrained.pollAll()
            if condition(&constrained) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw IsoTestError.timeout(description)
    }

    private func isoRegisterIOEndpoints(
        _ builder: inout RuntimeBuilder,
        sourceID: String,
        actorID: String,
        sharedSourceID: String,
        sharedActorID: String,
        namespace: String
    ) throws {
        let sourceJSON = #"{"objectId":"\#(sourceID)","objectType":"coaty.IoSource","name":"src-\#(namespace)","coreType":"IoSource","valueType":"com.example.raw"}"#
        let actorJSON = #"{"objectId":"\#(actorID)","objectType":"coaty.IoActor","name":"act-\#(namespace)","coreType":"IoActor","valueType":"com.example.raw"}"#
        let sharedSourceJSON = #"{"objectId":"\#(sharedSourceID)","objectType":"coaty.IoSource","name":"shared-src-\#(namespace)","coreType":"IoSource","valueType":"com.example.raw"}"#
        let sharedActorJSON = #"{"objectId":"\#(sharedActorID)","objectType":"coaty.IoActor","name":"shared-act-\#(namespace)","coreType":"IoActor","valueType":"com.example.raw"}"#
        try Array(sourceJSON.utf8).withUnsafeBufferPointer { buffer in
            let metadata = try Object<IoSourceMetadata>(decoding: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
            _ = try builder.dynamicIoSource(metadata: metadata, representation: .binary)
        }
        try Array(actorJSON.utf8).withUnsafeBufferPointer { buffer in
            let metadata = try Object<IoActorMetadata>(decoding: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
            _ = try builder.dynamicIoActor(metadata: metadata, representation: .binary) { _, _ in }
        }
        try Array(sharedSourceJSON.utf8).withUnsafeBufferPointer { buffer in
            let metadata = try Object<IoSourceMetadata>(decoding: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
            _ = try builder.dynamicIoSource(metadata: metadata, representation: .binary)
        }
        try Array(sharedActorJSON.utf8).withUnsafeBufferPointer { buffer in
            let metadata = try Object<IoActorMetadata>(decoding: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
            _ = try builder.dynamicIoActor(metadata: metadata, representation: .binary) { _, _ in }
        }
    }

    private func isoWaitFor(
        _ description: String,
        timeout: Duration = .seconds(12),
        condition: @escaping () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw IsoTestError.timeout(description)
    }

    private func isoNextEvent(
        _ iterator: inout RuntimeEventStream.AsyncIterator,
        label: String,
        timeout: Duration = .seconds(30)
    ) async throws -> RuntimeEventValue {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            guard let event = await iterator.next() else {
                throw IsoTestError.timeout("\(label) stream closed")
            }
            return event
        }
        throw IsoTestError.timeout(label)
    }

    private func isoWaitForMatchingEvent(
        _ iterator: inout RuntimeEventStream.AsyncIterator,
        payload: [UInt8],
        label: String,
        timeout: Duration = .seconds(45)
    ) async throws -> RuntimeEventValue {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            guard let event = await iterator.next() else {
                throw IsoTestError.timeout("\(label) stream closed")
            }
            if event.value == payload { return event }
        }
        throw IsoTestError.timeout(label)
    }

    private func isoCBORHead(major: UInt8, length: Int) -> [UInt8] {
        let prefix = major << 5
        if length < 24 { return [prefix | UInt8(length)] }
        if length <= 0xFF { return [prefix | 24, UInt8(length)] }
        if length <= 0xFFFF { return [prefix | 25, UInt8(length >> 8), UInt8(length & 0xFF)] }
        return [prefix | 26] + [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: length >> $0) }
    }

    private func isoChannelCBORFrame(count: Int) -> [UInt8] {
        // {"privateData":{"blob":h'61...'}} with deterministic shortest-form CBOR heads.
        let fixedPrefix = [0xA1, 0x6B] + Array("privateData".utf8) + [0xA1, 0x64] + Array("blob".utf8)
        var head = isoCBORHead(major: 2, length: max(0, count - fixedPrefix.count))
        var blobCount = max(0, count - fixedPrefix.count - head.count)
        for _ in 0..<3 {
            let nextHead = isoCBORHead(major: 2, length: blobCount)
            let nextCount = max(0, count - fixedPrefix.count - nextHead.count)
            if nextHead == head && nextCount == blobCount { break }
            head = nextHead
            blobCount = nextCount
        }
        let prefix = fixedPrefix + head
        let padding = max(0, count - prefix.count)
        return prefix + [UInt8](repeating: 0x61, count: padding)
    }

    private func isoPaddedDiscoverCBOR(count: Int) -> [UInt8] {
        // {"objectTypes":["aaaa..."]} with a deterministic shortest-form text head.
        let fixedPrefix = [0xA1, 0x6B] + Array("objectTypes".utf8) + [0x81]
        let textHeadOverhead = count > 0xFFFF ? 5 : (count > 0xFF ? 3 : (count >= 24 + 1 ? 2 : 1))
        let textLength = max(0, count - fixedPrefix.count - textHeadOverhead)
        let prefix = fixedPrefix + isoCBORHead(major: 3, length: textLength)
        let padding = max(0, count - prefix.count)
        return Array((prefix + [UInt8](repeating: 0x61, count: padding)).prefix(count))
    }

    private func isoPaddedAdvertiseCBOR(objectID: String, count: Int) -> [UInt8] {
        let head = Array("{\"object\":{\"objectId\":\"\(objectID)\",\"coreType\":\"CoatyObject\",\"objectType\":\"coaty.CoatyObject\",\"name\":\"".utf8)
        let tail = Array("\"}}".utf8)
        let json = String(decoding: head + Array(repeating: 0x61, count: max(0, count - head.count - tail.count)) + tail, as: UTF8.self)
        let encoded = TracePayloadCBOR.encode(json)
        if encoded.count >= count { return encoded }
        return isoChannelCBORFrame(count: count)
    }

    private func isoUnusedLoopbackPort() throws -> UInt16 {
        let sock = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        guard sock >= 0 else { throw IsoTestError.timeout("socket allocation") }
        defer { close(sock) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, length) }
        }
        guard bound == 0 else { throw IsoTestError.timeout("ephemeral port bind") }
        let read = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &length) }
        }
        guard read == 0 else { throw IsoTestError.timeout("getsockname") }
        return UInt16(bigEndian: addr.sin_port)
    }

    private func isoStartRouter(at path: String, endpoint: String) throws -> Process {
        let router = Process()
        router.executableURL = URL(fileURLWithPath: path)
        router.arguments = ["-l", endpoint]
        router.standardOutput = FileHandle.nullDevice
        router.standardError = FileHandle.nullDevice
        try router.run()
        return router
    }
}

private enum IsoTestError: Error {
    case timeout(String)
}

private struct CapturedZenohFrame {
    let route: String
    let payload: [UInt8]
}

private struct ConstrainedZenohRig: ~Copyable {
    let endpoint: String
    var session = ZenohSession()
    var subDsc: ZenohSubscription?
    var subOneWay: ZenohSubscription?
    var subCorrelated: ZenohSubscription?
    var subSubtree: ZenohSubscription?
    var dscFrames: [CapturedZenohFrame] = []
    var wildcardFrames: [CapturedZenohFrame] = []
    var observedRoutes: [String] = []
    var oversizedCount = 0

    init(endpoint: String) {
        self.endpoint = endpoint
    }

    mutating func openAndSubscribe(namespace: String) throws {
        let endpointBytes = Array(endpoint.utf8)
        let openResult: ZenohResult = endpointBytes.withUnsafeBufferPointer { buf in
            let config = ZenohConfiguration(
                mode: .client,
                connectEndpoint: ByteSlice(bytes: buf.baseAddress!, length: buf.count),
                multicastScoutingEnabled: false
            )
            return session.open(configuration: config)
        }
        #expect(openResult == .success)

        subDsc = try subscribe("axoloty/1/\(namespace)/DSC/*/*")
        subOneWay = try subscribe("axoloty/1/\(namespace)/*/*")
        subCorrelated = try subscribe("axoloty/1/\(namespace)/*/*/*")
        subSubtree = try subscribe("axoloty/1/\(namespace)/**")
    }

    private func subscribe(_ route: String) throws -> ZenohSubscription {
        let bytes = Array(route.utf8)
        let res = bytes.withUnsafeBufferPointer { buf in
            session.subscribe(key: ByteSlice(bytes: buf.baseAddress!, length: buf.count))
        }
        guard case let .subscribed(sub) = res else {
            throw IsoTestError.timeout("failed to subscribe \(route): \(res)")
        }
        return sub
    }

    var connectedRouterCount: UInt32 {
        if case let .count(count) = session.connectedRouterCount() { return count }
        return 0
    }

    func publish(route: String, payload: [UInt8]) {
        let rBytes = Array(route.utf8)
        let res: ZenohResult = rBytes.withUnsafeBufferPointer { rBuf in
            payload.withUnsafeBufferPointer { pBuf in
                let pSlice = pBuf.baseAddress.map { ByteSlice(bytes: $0, length: pBuf.count) } ?? .empty
                return session.publish(key: ByteSlice(bytes: rBuf.baseAddress!, length: rBuf.count), payload: pSlice)
            }
        }
        #expect(res == .success)
    }

    mutating func pollAll() {
        var storage = ZenohFrameStorage()
        for (sub, isDsc) in [(subDsc, true), (subOneWay, false), (subCorrelated, false), (subSubtree, false)] {
            guard let sub else { continue }
            drainLoop: while true {
                switch session.poll(from: sub, into: &storage) {
                case .frame:
                    let key = storage.withKeyBytes { $0.ownedBytes() }
                    let payload = storage.takePayloadBytes()
                    let route = String(decoding: key, as: UTF8.self)
                    observedRoutes.append(route)
                    let captured = CapturedZenohFrame(route: route, payload: payload)
                    if isDsc { dscFrames.append(captured) }
                    else { wildcardFrames.append(captured) }
                case .result(.frameTooLarge):
                    oversizedCount += 1
                case .result(.queueEmpty):
                    break drainLoop
                case .result:
                    break drainLoop
                }
            }
        }
    }

    mutating func clearObserved() {
        dscFrames.removeAll()
        wildcardFrames.removeAll()
        observedRoutes.removeAll()
    }

    mutating func close() {
        _ = session.close()
    }
}
#endif
