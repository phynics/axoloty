// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
@testable import AxolotyMQTT
import AxolotyObjectModel
import AxolotyProtocol
@_spi(AxolotyExperimental) import AxolotyStaticRuntime
import AxolotyTestBroker
import AxolotyTestSupport
@_spi(AxolotyRuntimeAdapter) import AxolotyWire
import Foundation
import AxolotyStackTestSupport
import Testing

extension InProcessBrokerBindingTests {
    private static let commonHostID = UUID16(parsing: "10000000-0000-4000-8000-000000000001")!
    private static let hostedHostID = UUID16(parsing: "10000000-0000-4000-8000-000000000002")!
    private static let hostedPeerID = UUID16(parsing: "10000000-0000-4000-8000-000000000003")!
    private static let hostedPeerIDString = "10000000-0000-4000-8000-000000000003"
    private static let commonResponderID = UUID16(parsing: "10000000-0000-4000-8000-000000000004")!
    private static let constrainedDscID = UUID16(parsing: "10000000-0000-4000-8000-000000000005")!
    private static let constrainedHashID = UUID16(parsing: "10000000-0000-4000-8000-000000000006")!
    private static let commonIoSourceID = "10000000-0000-4000-8000-000000000011"
    private static let commonIoActorID = "10000000-0000-4000-8000-000000000012"
    private static let hostedIoSourceID = "10000000-0000-4000-8000-000000000021"
    private static let hostedIoActorID = "10000000-0000-4000-8000-000000000022"
    private static let sharedIoSourceID = "10000000-0000-4000-8000-000000000031"
    private static let sharedIoActorID = "10000000-0000-4000-8000-000000000032"

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"))
    func mqttFilterAndRouteBoundaryAudit() throws {
        let commonFilters = ["coaty/3/common/+/+", "coaty/3/common/+/+/+"]
        let hostedFilters = ["coaty/3/hosted/+/+", "coaty/3/hosted/+/+/+"]
        let sensorFilter = "coaty/3/common/DSC/+/+"
        let legacyHashFilter = "coaty/3/common/#"

        for filter in commonFilters + hostedFilters + [sensorFilter, legacyHashFilter] {
            #expect(MQTTTopicMatcher.isValidFilter(filter))
        }

        let commonTopics = [
            "coaty/3/common/ADV:Identity/10000000-0000-4000-8000-000000000001",
            "coaty/3/common/ADV::coaty.CoatyObject/10000000-0000-4000-8000-000000000001",
            "coaty/3/common/DAD/10000000-0000-4000-8000-000000000001",
            "coaty/3/common/CHN:telemetry/10000000-0000-4000-8000-000000000001",
            "coaty/3/common/ASC:ctx/10000000-0000-4000-8000-000000000001",
            "coaty/3/common/IOV/10000000-0000-4000-8000-000000000001",
            "coaty/3/common/DSC/10000000-0000-4000-8000-000000000001/20000000-0000-4000-8000-000000000001",
            "coaty/3/common/RSV/10000000-0000-4000-8000-000000000001/20000000-0000-4000-8000-000000000001",
            "coaty/3/common/QRY/10000000-0000-4000-8000-000000000001/20000000-0000-4000-8000-000000000001",
            "coaty/3/common/RTV/10000000-0000-4000-8000-000000000001/20000000-0000-4000-8000-000000000001",
            "coaty/3/common/UPD::coaty.CoatyObject/10000000-0000-4000-8000-000000000001/20000000-0000-4000-8000-000000000001",
            "coaty/3/common/CPL/10000000-0000-4000-8000-000000000001/20000000-0000-4000-8000-000000000001",
            "coaty/3/common/CLL:op/10000000-0000-4000-8000-000000000001/20000000-0000-4000-8000-000000000001",
            "coaty/3/common/RTN/10000000-0000-4000-8000-000000000001/20000000-0000-4000-8000-000000000001",
        ]
        let hostedTopics = commonTopics.map { $0.replacingOccurrences(of: "coaty/3/common/", with: "coaty/3/hosted/") }

        for topic in hostedTopics {
            for filter in commonFilters + [sensorFilter, legacyHashFilter] {
                #expect(!MQTTTopicMatcher.matches(filter: filter, topic: topic))
            }
        }
        for topic in commonTopics {
            for filter in hostedFilters {
                #expect(!MQTTTopicMatcher.matches(filter: filter, topic: topic))
            }
            #expect(MQTTTopicMatcher.matches(filter: legacyHashFilter, topic: topic))
            let isDiscover = topic.contains("/DSC/")
            #expect(MQTTTopicMatcher.matches(filter: sensorFilter, topic: topic) == isDiscover)
        }

        // Namespace validation rejects MQTT wildcards and route separators.
        for badNamespace in ["", "common/sub", "common/#", "common/+", "a\0b", String(repeating: "n", count: 65)] {
            #expect(throws: AxolotyError.self) {
                _ = try RuntimeBuilder(sourceID: Self.commonHostID, namespace: badNamespace)
            }
        }

        // MQTTBinding route classification never admits foreign coaty/3 namespaces as external routes.
        let binding = try MQTTBinding(configuration: MQTTBindingConfiguration(host: "127.0.0.1", port: 1883))
        let foreignIov = Array("coaty/3/hosted/IOV/10000000-0000-4000-8000-000000000002".utf8)
        let foreignClass = foreignIov.withUnsafeBufferPointer { buffer in
            binding.classifyRoute(ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
        }
        #expect(foreignClass == .unrelated)

        for external in ["external/common/sensor", "external/hosted/blob", "external/shared/io"] {
            let bytes = Array(external.utf8)
            let result = bytes.withUnsafeBufferPointer { buffer in
                binding.classifyRoute(ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
            }
            #expect(result == .external)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"), LargeStack())
    func mqttTopologyANamespaceIsolationBeforeAndAfterReconnect() async throws {
        let timeout = Duration.seconds(30)
        let eightMiB = 8 * 1024 * 1024
        let initialBroker = TestMQTTBroker(configuration: .init(excludesPublisherFromDelivery: true))
        let port = try initialBroker.start()
        var broker: TestMQTTBroker? = initialBroker
        defer { broker?.stop() }

        // In one process: two independently owned hosted runtimes (common 2 KiB + hosted 8 MiB),
        // one hosted peer (8 MiB), one common responder, and two constrained clients.
        let commonRig = try makeMQTTHostRig(
            port: port, namespace: "common", sourceID: Self.commonHostID, name: "app-common",
            payloadLimit: WireBufferConfig.maxPayloadSize, channelID: "telemetry",
            ioSourceID: Self.commonIoSourceID, ioActorID: Self.commonIoActorID, sharedActorID: Self.sharedIoActorID
        )
        let commonResponderRig = try makeMQTTHostRig(
            port: port, namespace: "common", sourceID: Self.commonResponderID, name: "common-responder",
            payloadLimit: WireBufferConfig.maxPayloadSize, channelID: "telemetry",
            ioSourceID: nil, ioActorID: nil, sharedActorID: nil
        )
        let hostedRig = try makeMQTTHostRig(
            port: port, namespace: "hosted", sourceID: Self.hostedHostID, name: "app-hosted",
            payloadLimit: eightMiB, channelID: "large",
            ioSourceID: Self.hostedIoSourceID, ioActorID: Self.hostedIoActorID, sharedActorID: Self.sharedIoActorID
        )
        let hostedPeerRig = try makeMQTTHostRig(
            port: port, namespace: "hosted", sourceID: Self.hostedPeerID, name: "hosted-peer",
            payloadLimit: eightMiB, channelID: "large",
            ioSourceID: nil, ioActorID: nil, sharedActorID: nil
        )

        let constrainedDsc = try ConstrainedMQTTClient(port: port, filter: "coaty/3/common/DSC/+/+")
        let constrainedHash = try ConstrainedMQTTClient(port: port, filter: "coaty/3/common/#")
        var static2k = try StaticRuntime<16, 2048>(
            registryID: ObjectID(uuid: Self.constrainedDscID),
            wireCodec: WireCodec(profile: .coaty3JSON)
        )
        var staticFramed = try StaticFramedRuntime<16, 8056, 512>(
            registryID: ObjectID(uuid: Self.constrainedHashID),
            wireCodec: WireCodec(profile: .coaty3JSON)
        )

        do {
            try await withTimeout("start Topology A MQTT participants", timeout: timeout) {
                try await commonRig.runtime.start()
                try await commonResponderRig.runtime.start()
                try await hostedRig.runtime.start()
                try await hostedPeerRig.runtime.start()
                try await constrainedDsc.start()
                try await constrainedHash.start()
            }

            try await waitUntil("broker registers all six MQTT profile filters", timeout: timeout) {
                let filters = Set(initialBroker.subscriptions().map(\.filter))
                return filters.isSuperset(of: [
                    "coaty/3/common/+/+",
                    "coaty/3/common/+/+/+",
                    "coaty/3/hosted/+/+",
                    "coaty/3/hosted/+/+/+",
                    "coaty/3/common/DSC/+/+",
                    "coaty/3/common/#",
                ])
            }

            // 1. Common discovery, presence, requests, telemetry + hosted 8 MiB exchange before reconnect.
            try await exerciseCommonAndHostedExchange(
                commonRig: commonRig,
                commonResponderRig: commonResponderRig,
                hostedRig: hostedRig,
                hostedPeerRig: hostedPeerRig,
                constrainedDsc: constrainedDsc,
                constrainedHash: constrainedHash,
                static2k: &static2k,
                staticFramed: &staticFramed,
                eightMiB: eightMiB,
                phaseLabel: "initial",
                timeout: timeout
            )

            // 2. Pre-publication rejection on common (> 2,048 B) emits nothing to broker.
            let over2kFrame = try Self.encodedChannelJSON(count: WireBufferConfig.maxPayloadSize + 1)
            let over2kQuery = Self.encodedPaddedJSON(key: "objectTypes", valuePrefix: #"["#, valueSuffix: #"]"#, totalBytes: 2_049)
            let over2kResolve = Self.encodedPaddedAdvertise(objectID: "10000000-0000-4000-8000-000000000099", totalBytes: 2_049)
            initialBroker.clearInspection()
            #expect(await commonRig.runtime.publish(.channel(identifier: "telemetry", payload: over2kFrame)) == .rejected(.capacityExceeded))
            let rejectedCorr = UUID16(parsing: "10000000-0000-4000-8000-0000000000aa")!
            #expect(await commonRig.runtime.request(.discover(correlationID: rejectedCorr, payload: over2kQuery, timeoutMS: 5_000)) == .rejected(.capacityExceeded))
            #expect(await commonRig.runtime.respond(.resolve(correlationID: rejectedCorr, payload: over2kResolve)) == .rejected(.capacityExceeded))
            #expect(initialBroker.publishedFrames().filter { $0.topic.hasPrefix("coaty/3/common/") }.isEmpty)

            // 3. Defensive receive rejection on common AxolotyRuntime, StaticRuntime<16, 2048>, and StaticFramedRuntime<16, 8056, 512>.
            try await verifyDefensiveReceiveRejection(
                commonRuntime: commonRig.runtime,
                static2k: &static2k,
                staticFramed: &staticFramed,
                eightMiBFrame: try Self.encodedChannelJSON(count: eightMiB)
            )

            // 4. Broker stop & restart on the same port -> reconnect -> re-verify isolation and traffic.
            let connectionsBeforeRestart = initialBroker.connections().filter(\.active)
            #expect(connectionsBeforeRestart.count >= 6)
            for conn in connectionsBeforeRestart {
                try? initialBroker.injectDisconnect(connectionID: conn.id)
            }
            try await waitUntil("runtimes enter reconnecting after broker drop", timeout: timeout) {
                let s1 = await commonRig.runtime.state() == .reconnecting
                let s2 = await commonResponderRig.runtime.state() == .reconnecting
                let s3 = await hostedRig.runtime.state() == .reconnecting
                let s4 = await hostedPeerRig.runtime.state() == .reconnecting
                return s1 && s2 && s3 && s4
            }
            initialBroker.stop()
            let restartedBroker = TestMQTTBroker(configuration: .init(port: port, excludesPublisherFromDelivery: true))
            broker = restartedBroker
            try restartedBroker.start()

            await commonRig.runtime.reconnect()
            await commonResponderRig.runtime.reconnect()
            await hostedRig.runtime.reconnect()
            await hostedPeerRig.runtime.reconnect()
            await constrainedDsc.stop()
            await constrainedHash.stop()
            try await constrainedDsc.start()
            try await constrainedHash.start()

            try await waitUntil("all runtimes running and subscribed after broker restart", timeout: timeout) {
                let s1 = await commonRig.runtime.state() == .running
                let s2 = await commonResponderRig.runtime.state() == .running
                let s3 = await hostedRig.runtime.state() == .running
                let s4 = await hostedPeerRig.runtime.state() == .running
                let filters = Set(restartedBroker.subscriptions().map(\.filter))
                return s1 && s2 && s3 && s4 && filters.isSuperset(of: [
                    "coaty/3/common/+/+",
                    "coaty/3/common/+/+/+",
                    "coaty/3/hosted/+/+",
                    "coaty/3/hosted/+/+/+",
                    "coaty/3/common/DSC/+/+",
                    "coaty/3/common/#",
                ])
            }

            try await exerciseCommonAndHostedExchange(
                commonRig: commonRig,
                commonResponderRig: commonResponderRig,
                hostedRig: hostedRig,
                hostedPeerRig: hostedPeerRig,
                constrainedDsc: constrainedDsc,
                constrainedHash: constrainedHash,
                static2k: &static2k,
                staticFramed: &staticFramed,
                eightMiB: eightMiB,
                phaseLabel: "post-reconnect",
                timeout: timeout
            )

            // 5. External IO route boundary audit: distinct routes isolate; shared route name bypasses
            // namespace isolation at the broker and triggers defensive receive rejection on common.
            try await verifyMQTTExternalRouteBoundary(
                broker: restartedBroker,
                commonRig: commonRig,
                hostedRig: hostedRig,
                hostedPeerRig: hostedPeerRig,
                static2k: &static2k,
                timeout: timeout
            )

            await commonRig.runtime.close()
            await commonResponderRig.runtime.close()
            await hostedRig.runtime.close()
            await hostedPeerRig.runtime.close()
            await constrainedDsc.stop()
            await constrainedHash.stop()

            #expect(await hostedRig.runtime.diagnosticsSnapshot().ingressRetention?.bytes == 0)
            #expect(await hostedRig.runtime.diagnosticsSnapshot().outboundRetention?.bytes == 0)
            #expect(await hostedPeerRig.runtime.diagnosticsSnapshot().outboundRetention?.bytes == 0)
        } catch {
            await commonRig.runtime.close()
            await commonResponderRig.runtime.close()
            await hostedRig.runtime.close()
            await hostedPeerRig.runtime.close()
            await constrainedDsc.stop()
            await constrainedHash.stop()
            throw error
        }
    }

    private func makeMQTTHostRig(
        port: Int,
        namespace: String,
        sourceID: UUID16,
        name: String,
        payloadLimit: Int,
        channelID: String,
        ioSourceID: String?,
        ioActorID: String?,
        sharedActorID: String?
    ) throws -> MQTTHostRig {
        let baseConfig = try MQTTBindingConfiguration(
            host: "127.0.0.1",
            port: UInt16(port),
            connectionTimeoutMS: 10_000,
            operationTimeoutMS: 10_000
        )
        let config = payloadLimit == WireBufferConfig.maxPayloadSize
            ? baseConfig
            : try MQTTBindingConfiguration(maximumPayloadBytes: payloadLimit, base: baseConfig)
        let binding = try MQTTBinding(configuration: config)
        let capacities: RuntimeCapacities
        if payloadLimit > WireBufferConfig.maxPayloadSize {
            let limits = try RuntimeHostedLimits(maximumPayloadBytes: payloadLimit)
            capacities = RuntimeCapacities(hosted: limits, base: try RuntimeCapacities())
        } else {
            capacities = try RuntimeCapacities()
        }
        let identity = try RuntimeIdentity(id: sourceID, name: name)
        var builder = try RuntimeBuilder(identity: identity, namespace: namespace, capacities: capacities)
        let channelStream = try builder.events(matching: .channel(identifier: channelID))
        let resolveStream = try builder.events(matching: .family(.resolve))
        let retrieveStream = try builder.events(matching: .family(.retrieve))
        let returnStream = try builder.events(matching: .family(.returnEvent))
        let advertiseStream = try builder.events(matching: .family(.advertise))
        let ioValueStream = try builder.events(matching: .family(.ioValue))

        if sourceID == Self.commonResponderID {
            _ = try builder.respond(to: .discover) { _ in
                .response(Array(#"{"object":{"objectId":"10000000-0000-4000-8000-0000000000d1","coreType":"CoatyObject","objectType":"coaty.CoatyObject","name":"common-node"}}"#.utf8))
            }
            _ = try builder.respond(to: .query) { _ in
                .response(Array(#"{"objects":[{"objectId":"10000000-0000-4000-8000-0000000000d1","coreType":"CoatyObject","objectType":"coaty.CoatyObject","name":"common-node"}]}"#.utf8))
            }
            _ = try builder.respond(to: .call(operation: "ping")) { _ in
                .response(Array(#"{"result":{"ok":true}}"#.utf8))
            }
        } else if sourceID == Self.hostedPeerID {
            _ = try builder.respond(to: .discover) { _ in
                .response(Array(#"{"object":{"objectId":"10000000-0000-4000-8000-0000000000f1","coreType":"CoatyObject","objectType":"coaty.CoatyObject","name":"hosted-peer"}}"#.utf8))
            }
        }

        let ioCollector = MQTTIoCollector()
        if let ioSourceID, let ioActorID, let sharedActorID {
            let sourceJSON = #"{"objectId":"\#(ioSourceID)","objectType":"coaty.IoSource","name":"src-\#(namespace)","coreType":"IoSource","valueType":"com.example.raw"}"#
            let actorJSON = #"{"objectId":"\#(ioActorID)","objectType":"coaty.IoActor","name":"act-\#(namespace)","coreType":"IoActor","valueType":"com.example.raw"}"#
            let sharedJSON = #"{"objectId":"\#(sharedActorID)","objectType":"coaty.IoActor","name":"shared-\#(namespace)","coreType":"IoActor","valueType":"com.example.raw"}"#
            try Array(sourceJSON.utf8).withUnsafeBufferPointer { buffer in
                let metadata = try Object<IoSourceMetadata>(decoding: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
                _ = try builder.dynamicIoSource(metadata: metadata, representation: .binary)
            }
            try Array(actorJSON.utf8).withUnsafeBufferPointer { buffer in
                let metadata = try Object<IoActorMetadata>(decoding: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
                _ = try builder.dynamicIoActor(metadata: metadata, representation: .binary) { value, context in
                    guard case .binary(let bytes) = value else { return }
                    await ioCollector.recordDistinct(routeKind: context.routeKind, payload: bytes.withBytes { $0.ownedBytes() })
                }
            }
            try Array(sharedJSON.utf8).withUnsafeBufferPointer { buffer in
                let metadata = try Object<IoActorMetadata>(decoding: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
                _ = try builder.dynamicIoActor(metadata: metadata, representation: .binary) { value, context in
                    guard case .binary(let bytes) = value else { return }
                    await ioCollector.recordShared(routeKind: context.routeKind, payload: bytes.withBytes { $0.ownedBytes() })
                }
            }
        }

        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: binding)
        return MQTTHostRig(
            runtime: runtime,
            binding: binding,
            channelStream: channelStream,
            resolveStream: resolveStream,
            retrieveStream: retrieveStream,
            returnStream: returnStream,
            advertiseStream: advertiseStream,
            ioValueStream: ioValueStream,
            ioCollector: ioCollector
        )
    }

    private func exerciseCommonAndHostedExchange(
        commonRig: MQTTHostRig,
        commonResponderRig: MQTTHostRig,
        hostedRig: MQTTHostRig,
        hostedPeerRig: MQTTHostRig,
        constrainedDsc: ConstrainedMQTTClient,
        constrainedHash: ConstrainedMQTTClient,
        static2k: inout StaticRuntime<16, 2048>,
        staticFramed: inout StaticFramedRuntime<16, 8056, 512>,
        eightMiB: Int,
        phaseLabel: String,
        timeout: Duration
    ) async throws {
        var commonChannels = commonRig.channelStream.makeAsyncIterator()
        var commonResolves = commonRig.resolveStream.makeAsyncIterator()
        var commonRetrieves = commonRig.retrieveStream.makeAsyncIterator()
        var commonReturns = commonRig.returnStream.makeAsyncIterator()
        var hostedChannels = hostedRig.channelStream.makeAsyncIterator()
        var hostedResolves = hostedRig.resolveStream.makeAsyncIterator()

        let dscCountBefore = await constrainedDsc.frameCount
        let hashCountBefore = await constrainedHash.frameCount
        let commonOversizedBefore = await commonRig.runtime.diagnosticsSnapshot().oversizedSamples
        let dscOversizedBefore = await constrainedDsc.oversizedCount
        let hashOversizedBefore = await constrainedHash.oversizedCount

        // Use the SAME correlation ID simultaneously on common and hosted to prove independent ledgers.
        let suffix = phaseLabel == "initial" ? "1" : "2"
        let sharedCorrelation = UUID16(parsing: "20000000-0000-4000-8000-00000000000\(suffix)")!
        let commonDiscoverPayload = Array(#"{"objectTypes":["coaty.CoatyObject"]}"#.utf8)
        #expect(await commonRig.runtime.request(.discover(correlationID: sharedCorrelation, payload: commonDiscoverPayload, timeoutMS: 10_000)) == .accepted)
        #expect(await hostedRig.runtime.request(.discover(correlationID: sharedCorrelation, payload: commonDiscoverPayload, timeoutMS: 10_000)) == .accepted)

        let commonResolve = try await nextValue(&commonResolves, timeout: timeout)
        let hostedResolve = try await nextValue(&hostedResolves, timeout: timeout)
        #expect(commonResolve.context.namespace == "common")
        #expect(commonResolve.context.sourceID == Self.commonResponderID)
        #expect(hostedResolve.context.namespace == "hosted")
        #expect(hostedResolve.context.sourceID == Self.hostedPeerID)
        #expect(await commonRig.runtime.cancel(correlationID: sharedCorrelation))
        #expect(await hostedRig.runtime.cancel(correlationID: sharedCorrelation))

        // Query/Retrieve and Call/Return on common.
        let queryCorr = UUID16(parsing: "20000000-0000-4000-8000-00000000001\(suffix)")!
        let callCorr = UUID16(parsing: "20000000-0000-4000-8000-00000000002\(suffix)")!
        #expect(await commonRig.runtime.request(.query(correlationID: queryCorr, payload: Array("{}".utf8), timeoutMS: 10_000)) == .accepted)
        let retrieve = try await nextValue(&commonRetrieves, timeout: timeout)
        #expect(retrieve.context.sourceID == Self.commonResponderID)
        #expect(await commonRig.runtime.cancel(correlationID: queryCorr))

        #expect(await commonRig.runtime.request(.call(correlationID: callCorr, operation: "ping", payload: Array("{}".utf8), timeoutMS: 10_000)) == .accepted)
        let rtn = try await nextValue(&commonReturns, timeout: timeout)
        #expect(rtn.context.sourceID == Self.commonResponderID)
        #expect(await commonRig.runtime.cancel(correlationID: callCorr))

        // Common Channel telemetry.
        let commonTelemetry = Array(#"{"privateData":{"phase":"\#(phaseLabel)","tempC":22}}"#.utf8)
        #expect(await commonResponderRig.runtime.publish(.channel(identifier: "telemetry", payload: commonTelemetry)) == .accepted)
        let commonChannel = try await nextValue(&commonChannels, timeout: timeout)
        #expect(commonChannel.value == commonTelemetry)

        // Hosted 8 MiB exchange.
        let largeFrame = try Self.encodedChannelJSON(count: eightMiB)
        #expect(largeFrame.count == eightMiB)
        #expect(await hostedPeerRig.runtime.publish(.channel(identifier: "large", payload: largeFrame)) == .accepted)
        let hostedLarge = try await nextValue(&hostedChannels, timeout: timeout)
        #expect(hostedLarge.value.count == eightMiB)
        #expect(hostedLarge.context.namespace == "hosted")

        // Wait for constrained receivers to observe the common traffic and verify ZERO hosted matches.
        try await waitUntil("constrained MQTT receivers observe common \(phaseLabel) traffic", timeout: timeout) {
            let hasDsc = await constrainedDsc.contains(topicPrefix: "coaty/3/common/DSC/", from: dscCountBefore)
            let hasHash = await constrainedHash.contains(topicPrefix: "coaty/3/common/CHN:telemetry/", from: hashCountBefore)
            return hasDsc && hasHash
        }

        // Feed the real common frames received by constrained clients into StaticRuntime & StaticFramedRuntime.
        let dscFrames = await constrainedDsc.frames(from: dscCountBefore)
        let hashFrames = await constrainedHash.frames(from: hashCountBefore)
        #expect(!dscFrames.isEmpty)
        #expect(!hashFrames.isEmpty)
        for frame in dscFrames {
            #expect(frame.topic.hasPrefix("coaty/3/common/DSC/"))
            #expect(!frame.topic.hasPrefix("coaty/3/hosted/"))
            let outcome = frame.topic.utf8Bytes.withUnsafeBufferPointer { t in
                frame.payload.withUnsafeBufferPointer { p in
                    static2k.receive(
                        topic: ByteSlice(bytes: t.baseAddress!, length: t.count),
                        payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                        nowMS: 10
                    )
                }
            }
            #expect(outcome == .accepted || outcome == .ignored)
            _ = static2k.drain { _ in }
        }
        for frame in hashFrames {
            #expect(frame.topic.hasPrefix("coaty/3/common/"))
            #expect(!frame.topic.hasPrefix("coaty/3/hosted/"))
            if frame.topic.contains("/CHN:telemetry/") {
                let outcome = frame.topic.utf8Bytes.withUnsafeBufferPointer { t in
                    frame.payload.withUnsafeBufferPointer { p in
                        staticFramed.receive(
                            topic: ByteSlice(bytes: t.baseAddress!, length: t.count),
                            payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                            nowMS: 11
                        )
                    }
                }
                #expect(outcome == .accepted)
                _ = staticFramed.drain { _ in }
            }
        }

        // Assert zero hosted-large match and zero oversized samples at common/constrained receivers.
        #expect(await commonRig.runtime.diagnosticsSnapshot().oversizedSamples == commonOversizedBefore)
        #expect(await constrainedDsc.oversizedCount == dscOversizedBefore)
        #expect(await constrainedHash.oversizedCount == hashOversizedBefore)
        #expect(await constrainedDsc.frames(from: dscCountBefore).allSatisfy { !$0.topic.hasPrefix("coaty/3/hosted/") })
        #expect(await constrainedHash.frames(from: hashCountBefore).allSatisfy { !$0.topic.hasPrefix("coaty/3/hosted/") })
    }

    private func verifyDefensiveReceiveRejection(
        commonRuntime: AxolotyRuntime,
        static2k: inout StaticRuntime<16, 2048>,
        staticFramed: inout StaticFramedRuntime<16, 8056, 512>,
        eightMiBFrame: [UInt8]
    ) async throws {
        let over2k = try Self.encodedChannelJSON(count: 2_049)
        let exact8056 = try Self.encodedChannelJSON(count: 8_056)
        let over8056 = try Self.encodedChannelJSON(count: 8_057)
        let commonTopic = "coaty/3/common/CHN:defensive/\(Self.hostedPeerIDString)"
        let externalRoute = "external/common/defensive"

        // Host common AxolotyRuntime defensive rejection.
        #expect(await commonRuntime.receive(.profile(route: commonTopic, payload: over2k, nowMS: 1)) == .rejected(.capacityExceeded))
        #expect(await commonRuntime.receive(.profile(route: commonTopic, payload: eightMiBFrame, nowMS: 2)) == .rejected(.capacityExceeded))
        #expect(await commonRuntime.receive(.externalIo(route: externalRoute, payload: over2k, nowMS: 3)) == .rejected(.capacityExceeded))

        // StaticRuntime<16, 2048> defensive rejection.
        let staticStateBefore = static2k.state
        for oversized in [over2k, eightMiBFrame] {
            let topicOutcome = Array(commonTopic.utf8).withUnsafeBufferPointer { t in
                oversized.withUnsafeBufferPointer { p in
                    static2k.receive(
                        topic: ByteSlice(bytes: t.baseAddress!, length: t.count),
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
        #expect(static2k.state == staticStateBefore)
        #expect(static2k.actionCount == 0)

        // StaticFramedRuntime<16, 8056, 512> accepts 8,056 B and rejects 8,057 B and 8 MiB atomically.
        let exactFramedOutcome = Array(commonTopic.utf8).withUnsafeBufferPointer { t in
            exact8056.withUnsafeBufferPointer { p in
                staticFramed.receive(
                    topic: ByteSlice(bytes: t.baseAddress!, length: t.count),
                    payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                    nowMS: 6
                )
            }
        }
        #expect(exactFramedOutcome == .accepted)
        _ = staticFramed.drain { _ in }

        let framedStateBefore = staticFramed.state
        for oversized in [over8056, eightMiBFrame] {
            let outcome = Array(commonTopic.utf8).withUnsafeBufferPointer { t in
                oversized.withUnsafeBufferPointer { p in
                    staticFramed.receive(
                        topic: ByteSlice(bytes: t.baseAddress!, length: t.count),
                        payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                        nowMS: 7
                    )
                }
            }
            #expect(outcome == ProtocolProcessOutcome.rejected(.capacityExceeded))
        }
        #expect(staticFramed.state == framedStateBefore)
        #expect(staticFramed.actionCount == 0)
    }

    private func verifyMQTTExternalRouteBoundary(
        broker: TestMQTTBroker,
        commonRig: MQTTHostRig,
        hostedRig: MQTTHostRig,
        hostedPeerRig: MQTTHostRig,
        static2k: inout StaticRuntime<16, 2048>,
        timeout: Duration
    ) async throws {
        let commonDistinctRoute = "external/common/sensor"
        let hostedDistinctRoute = "external/hosted/blob"
        let sharedExternalRoute = "external/shared/io"

        // 1. Distinct external routes isolate cleanly.
        let commonAsc = #"{"ioSourceId":"\#(Self.commonIoSourceID)","ioActorId":"\#(Self.commonIoActorID)","associatingRoute":"\#(commonDistinctRoute)"}"#
        let hostedAsc = #"{"ioSourceId":"\#(Self.hostedIoSourceID)","ioActorId":"\#(Self.hostedIoActorID)","associatingRoute":"\#(hostedDistinctRoute)"}"#
        #expect(await commonRig.runtime.receive(.profile(
            route: "coaty/3/common/ASC:ctx/\(Self.commonIoSourceID)", payload: Array(commonAsc.utf8), nowMS: 20
        )) == .accepted)
        #expect(await hostedRig.runtime.receive(.profile(
            route: "coaty/3/hosted/ASC:ctx/\(Self.hostedIoSourceID)", payload: Array(hostedAsc.utf8), nowMS: 20
        )) == .accepted)
        try await waitUntil("distinct external routes subscribed", timeout: timeout) {
            let filters = Set(broker.subscriptions().map(\.filter))
            let commonActive = await commonRig.runtime.diagnosticsSnapshot().activeExternalSubscriptions == 1
            let hostedActive = await hostedRig.runtime.diagnosticsSnapshot().activeExternalSubscriptions == 1
            return filters.contains(commonDistinctRoute) && filters.contains(hostedDistinctRoute) && commonActive && hostedActive
        }

        var hostedIov = hostedRig.ioValueStream.makeAsyncIterator()
        let commonSmallExternal = Array(#"{"ok":true}"#.utf8)
        let oversizedForCommon = Array(repeating: UInt8(0x5A), count: 4_096)
        let commonOversizedBefore = await commonRig.runtime.diagnosticsSnapshot().oversizedSamples
        try await hostedPeerRig.binding.perform(.publish(
            try RuntimeOutboundMessage(route: hostedDistinctRoute, payload: oversizedForCommon, maximumPayloadBytes: 4_096)
        ))
        try await hostedPeerRig.binding.perform(.publish(
            try RuntimeOutboundMessage(route: commonDistinctRoute, payload: commonSmallExternal)
        ))
        let hostedDistinctEvent = try await nextValue(&hostedIov, timeout: timeout)
        #expect(hostedDistinctEvent.context.route == .external)
        #expect(hostedDistinctEvent.value == oversizedForCommon)
        try await waitUntil("common distinct external IO route delivered", timeout: timeout) {
            await commonRig.ioCollector.distinctPayloads.contains(commonSmallExternal)
        }
        #expect(!(await commonRig.ioCollector.distinctPayloads.contains(oversizedForCommon)))
        #expect(!(await hostedRig.ioCollector.distinctPayloads.contains(commonSmallExternal)))
        #expect(await commonRig.runtime.diagnosticsSnapshot().oversizedSamples == commonOversizedBefore)

        // 2. Shared external route name bypasses namespace isolation at the broker and triggers defensive receive rejection.
        let commonSharedAsc = #"{"ioSourceId":"\#(Self.sharedIoSourceID)","ioActorId":"\#(Self.sharedIoActorID)","associatingRoute":"\#(sharedExternalRoute)"}"#
        let hostedSharedAsc = #"{"ioSourceId":"\#(Self.sharedIoSourceID)","ioActorId":"\#(Self.sharedIoActorID)","associatingRoute":"\#(sharedExternalRoute)"}"#
        #expect(await commonRig.runtime.receive(.profile(
            route: "coaty/3/common/ASC:ctx/\(Self.sharedIoSourceID)", payload: Array(commonSharedAsc.utf8), nowMS: 21
        )) == .accepted)
        #expect(await hostedRig.runtime.receive(.profile(
            route: "coaty/3/hosted/ASC:ctx/\(Self.sharedIoSourceID)", payload: Array(hostedSharedAsc.utf8), nowMS: 21
        )) == .accepted)
        try await waitUntil("both namespaces subscribed to shared external route", timeout: timeout) {
            let subCount = broker.subscriptions().filter { $0.filter == sharedExternalRoute }.count
            let commonActive = await commonRig.runtime.diagnosticsSnapshot().activeExternalSubscriptions == 2
            let hostedActive = await hostedRig.runtime.diagnosticsSnapshot().activeExternalSubscriptions == 2
            return subCount == 2 && commonActive && hostedActive
        }

        try await hostedPeerRig.binding.perform(.publish(
            try RuntimeOutboundMessage(route: sharedExternalRoute, payload: oversizedForCommon, maximumPayloadBytes: 4_096)
        ))
        let hostedSharedEvent = try await nextValue(&hostedIov, timeout: timeout)
        #expect(hostedSharedEvent.context.route == .external)
        #expect(hostedSharedEvent.value == oversizedForCommon)
        try await waitUntil("common binding defensively rejects oversized shared external IO", timeout: timeout) {
            await commonRig.runtime.diagnosticsSnapshot().oversizedSamples >= commonOversizedBefore + 1
        }
        #expect(await commonRig.ioCollector.sharedPayloads.isEmpty)
        #expect(await commonRig.runtime.state() == .running)

        // StaticRuntime defensive rejection on that shared external route.
        let staticRejected = Array(sharedExternalRoute.utf8).withUnsafeBufferPointer { r in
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

    private static func encodedChannelJSON(count: Int) throws -> [UInt8] {
        let codec = WireCodec(profile: .coaty3JSON, maximumPayloadBytes: count)
        let prefix = Array(#"{"blob":""#.utf8)
        let suffix = Array(#""}"#.utf8)
        let overhead = Array(#"{"privateData":}"#.utf8).count
        var field = [UInt8](repeating: 0x61, count: count - overhead)
        field.replaceSubrange(0..<prefix.count, with: prefix)
        field.replaceSubrange((field.count - suffix.count)..<field.count, with: suffix)
        let data = try OwnedChannelWireData(codec: codec, object: nil, objects: nil, privateData: field)
        return try OwnedWireEvent.channel(data).encodedBytes(capacity: count)
    }

    private static func encodedPaddedJSON(key: String, valuePrefix: String, valueSuffix: String, totalBytes: Int) -> [UInt8] {
        let fixed = "{\"\(key)\":\(valuePrefix)\"\"\(valueSuffix)}".utf8.count
        let pad = max(0, totalBytes - fixed)
        return Array("{\"\(key)\":\(valuePrefix)\"\(String(repeating: "a", count: pad))\"\(valueSuffix)}".utf8)
    }

    private static func encodedPaddedAdvertise(objectID: String, totalBytes: Int) -> [UInt8] {
        let fixed = #"{"object":{"objectId":"\#(objectID)","coreType":"CoatyObject","objectType":"coaty.CoatyObject","name":""}}"#.utf8.count
        let pad = max(0, totalBytes - fixed)
        return Array(#"{"object":{"objectId":"\#(objectID)","coreType":"CoatyObject","objectType":"coaty.CoatyObject","name":"\#(String(repeating: "a", count: pad))"}}"#.utf8)
    }
}

private struct MQTTHostRig {
    let runtime: AxolotyRuntime
    let binding: MQTTBinding
    let channelStream: RuntimeEventStream
    let resolveStream: RuntimeEventStream
    let retrieveStream: RuntimeEventStream
    let returnStream: RuntimeEventStream
    let advertiseStream: RuntimeEventStream
    let ioValueStream: RuntimeEventStream
    let ioCollector: MQTTIoCollector
}

private actor MQTTIoCollector {
    private(set) var distinctPayloads: [[UInt8]] = []
    private(set) var sharedPayloads: [[UInt8]] = []

    func recordDistinct(routeKind: IoRouteKind, payload: [UInt8]) {
        _ = routeKind
        distinctPayloads.append(payload)
    }

    func recordShared(routeKind: IoRouteKind, payload: [UInt8]) {
        _ = routeKind
        sharedPayloads.append(payload)
    }
}

private struct CapturedMQTTFrame: Sendable {
    let topic: String
    let payload: [UInt8]
}

private extension String {
    var utf8Bytes: [UInt8] { Array(utf8) }
}

private final class ConstrainedMQTTClient: @unchecked Sendable {
    private let filter: String
    private let delegate = RuntimeMQTTDelegate()
    private let client: RuntimeMQTTClient
    private let inbox = ConstrainedMQTTInbox()

    init(port: Int, filter: String) throws {
        self.filter = filter
        let config = try MQTTBindingConfiguration(
            host: "127.0.0.1",
            port: UInt16(port),
            connectionTimeoutMS: 10_000,
            operationTimeoutMS: 10_000
        )
        self.client = try RuntimeMQTTClient(configuration: config, delegate: delegate)
    }

    func start() async throws {
        let inbox = self.inbox
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            delegate.setReceive { topic, payload, _ in
                Task { await inbox.append(topic: topic, payload: payload) }
            }
            delegate.setOversizedReceive { _, _ in
                Task { await inbox.recordOversized() }
            }
            delegate.setStartContinuation(continuation)
            delegate.armStartTimeout(milliseconds: 10_000)
            client.connect(will: nil)
        }
        #expect(try await client.subscribe(filter))
    }

    func stop() async {
        await client.disconnect()
        delegate.clearReceive()
    }

    var frameCount: Int { get async { await inbox.frames.count } }
    var oversizedCount: Int { get async { await inbox.oversized } }

    func frames(from index: Int) async -> [CapturedMQTTFrame] {
        let all = await inbox.frames
        guard index < all.count else { return [] }
        return Array(all[index...])
    }

    func contains(topicPrefix: String, from index: Int = 0) async -> Bool {
        await frames(from: index).contains { $0.topic.hasPrefix(topicPrefix) }
    }
}

private actor ConstrainedMQTTInbox {
    private(set) var frames: [CapturedMQTTFrame] = []
    private(set) var oversized = 0

    func append(topic: String, payload: [UInt8]) {
        frames.append(CapturedMQTTFrame(topic: topic, payload: payload))
    }

    func recordOversized() {
        oversized += 1
    }
}
