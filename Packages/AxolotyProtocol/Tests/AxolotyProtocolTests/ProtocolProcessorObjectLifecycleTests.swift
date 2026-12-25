// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
import AxolotyProtocol
import AxolotyWire

extension ProtocolProcessorTests {
    @Test("Advertise reserves canonical core and object-type publications atomically")
    func advertiseFiltersAreAtomic() throws {
        let payload = Array(#"{"object":{"objectId":"11111111-1111-4111-8111-111111111111","coreType":"CoatyObject","objectType":"com.coaty.test.WireFixture","name":"wire-fixture"}}"#.utf8)
        try payload.withUnsafeBufferPointer { buffer in
            let operation = try ProtocolLocalOperation(
                capability: .advertise,
                sourceID: Self.source,
                payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            )
            var saturatedProcessor = ProtocolProcessor<1>()
            var saturatedSink = InlineProtocolActionSink<1>()
            #expect(saturatedProcessor.processOutbound(operation, sink: &saturatedSink) == .rejected(.capacityExceeded))
            #expect(saturatedProcessor.state.activeObjects == 0)
            #expect(saturatedSink.count == 0)

            var processor = ProtocolProcessor<1>()
            var sink = InlineProtocolActionSink<2>()
            #expect(processor.processOutbound(operation, sink: &sink) == .accepted)
            let coreAction = try #require(sink[0]).owned()
            let objectAction = try #require(sink[1]).owned()
            guard case .publish(let corePublication) = coreAction,
                  case .profile(let coreFilter, let coreKind) = corePublication.target,
                  case .publish(let objectPublication) = objectAction,
                  case .profile(let objectFilter, let objectKind) = objectPublication.target else {
                Issue.record("Advertise did not emit profile publications")
                return
            }
            #expect(coreFilter == Array("CoatyObject".utf8))
            #expect(coreKind == .direct)
            #expect(objectFilter == Array("com.coaty.test.WireFixture".utf8))
            #expect(objectKind == .objectType)
            #expect(processor.state.activeObjects == 1)
        }
    }

    @Test("A short sink cannot refresh or displace a tracked peer")
    func peerTrackingRequiresActionCapacity() {
        let peer = "11111111-1111-4111-8111-111111111111"
        let payload = #"{"object":{"objectId":"\#(peer)","coreType":"Identity"}}"#
        var processor = ProtocolProcessor<1>()
        do {
            try withBorrowedFrame(topic: "coaty/3/test/ADV:Identity/\(peer)", payload: payload) { frame in
                var sink = InlineProtocolActionSink<1>()
                #expect(processor.processInbound(.profile(frame), nowMS: 1, sink: &sink) == .accepted)
                let full = processor.state
                #expect(processor.processInbound(.profile(frame), nowMS: 2, sink: &sink) == .rejected(.capacityExceeded))
                #expect(processor.state == full)
                sink.removeAll()
                let local = ProtocolLocalOperation.advertise(
                    sourceID: Self.source,
                    payload: protocolSlice(
                        #"{"object":{"objectId":"22222222-2222-4222-8222-222222222222","coreType":"Identity","objectType":"example.Device"}}"#
                    )
                )
                #expect(processor.processOutbound(local, sink: &sink) == .rejected(.capacityExceeded))
                #expect(sink.count == 0)
                #expect(processor.state == full)
                var projection = ProtocolFixedStateSnapshot<1>()
                processor.copyState(into: &projection)
                #expect(projection.activeObjectIDs[0] == UUID16(parsing: peer))
            }
            try withBorrowedFrame(
                topic: "coaty/3/test/ADV::example.Device/\(peer)", payload: #"{"object":{}}"#
            ) { frame in
                var sink = InlineProtocolActionSink<1>()
                #expect(processor.processInbound(.profile(frame), nowMS: 3, sink: &sink) == .rejected(.malformedPayload))
                #expect(sink.count == 0)
            }
        } catch {
            Issue.record(error)
        }
    }

    @Test("Update reserves both wire IDs and both publications before committing")
    func dualUpdateAdmission() {
        let payload = protocolSlice(#"{"object":{"coreType":"CoatyObject","objectType":"com.example.Thing"}}"#)
        let request = ProtocolLocalOperation.update(
            sourceID: Self.source, correlationID: .zero, payload: payload, requestTimeoutMS: 100
        )
        var processor = ProtocolProcessor<2>()
        var oneAction = InlineProtocolActionSink<1>()
        let initial = processor.state
        #expect(processor.processOutbound(request, sink: &oneAction) == .rejected(.capacityExceeded))
        #expect(oneAction.count == 0)
        #expect(processor.state == initial)

        var limited = ProtocolProcessor<2>(maximumPendingCorrelations: 1)
        var sink = InlineProtocolActionSink<2>()
        #expect(limited.processOutbound(request, sink: &sink) == .rejected(.capacityExceeded))
        #expect(limited.state == initial)
        #expect(sink.count == 0)

        #expect(processor.processOutbound(request, sink: &sink) == .accepted)
        guard case .publish(let core) = sink[0]?.owned(),
              case .publish(let alternate) = sink[1]?.owned(),
              let paired = alternate.routingKey.correlationID else {
            Issue.record("Expected two Update publications")
            return
        }
        #expect(core.target == .profile(eventTypeFilter: Array("CoatyObject".utf8), filterKind: .direct))
        #expect(alternate.target == .profile(eventTypeFilter: Array("com.example.Thing".utf8), filterKind: .objectType))
        #expect(core.routingKey.correlationID == .zero)
        #expect(paired != .zero)
        #expect(core.isApplicationDelivery && !alternate.isApplicationDelivery)
        #expect(processor.state.pendingCorrelations == 2)
        let cancelled = processor.cancel(correlationID: .zero)
        #expect(cancelled)
        #expect(processor.state.pendingCorrelations == 0)
        sink.removeAll()
        let next = ProtocolLocalOperation.update(
            sourceID: Self.source, correlationID: Self.source, payload: payload, requestTimeoutMS: 100
        )
        #expect(processor.processOutbound(next, sink: &sink) == .accepted)
        #expect(processor.state.pendingCorrelations == 2)

        var collision = ProtocolProcessor<3>()
        let query = ProtocolLocalOperation.query(
            sourceID: Self.source, correlationID: paired, payload: protocolSlice("{}"), requestTimeoutMS: 10
        )
        sink.removeAll()
        #expect(collision.processOutbound(query, sink: &sink) == .accepted)
        sink.removeAll()
        for expired in [false, true] {
            if expired { _ = collision.expire(nowMS: 10) }
            let before = collision.state
            #expect(collision.processOutbound(request, sink: &sink) == .rejected(.duplicate))
            #expect(collision.state == before)
            #expect(sink.count == 0)
        }
    }

    @Test("Canonical Update uses a single core filter and correlation")
    func canonicalUpdate() {
        let payload = protocolSlice(#"{"object":{"coreType":"CoatyObject","objectType":"coaty.CoatyObject"}}"#)
        let request = ProtocolLocalOperation.update(
            sourceID: Self.source, correlationID: .zero, payload: payload, requestTimeoutMS: 100
        )
        var processor = ProtocolProcessor<1>()
        var sink = InlineProtocolActionSink<1>()
        #expect(processor.processOutbound(request, sink: &sink) == .accepted)
        #expect(processor.state.pendingCorrelations == 1)
        guard case .publish(let core) = sink[0]?.owned() else {
            Issue.record("Missing core Update")
            return
        }
        #expect(core.target == .profile(eventTypeFilter: Array("CoatyObject".utf8), filterKind: .direct))
    }

    @Test("one source can advertise multiple object identities")
    func multipleAdvertisementsPerSource() throws {
        let source = Self.source
        let first = Array("{\"object\":{\"objectId\":\"11111111-1111-4111-8111-111111111111\",\"coreType\":\"Identity\"}}".utf8)
        let second = Array("{\"object\":{\"objectId\":\"22222222-2222-4222-8222-222222222222\",\"coreType\":\"Identity\"}}".utf8)
        var processor = ProtocolProcessor<2>()
        var sink = InlineProtocolActionSink<2>()
        for payload in [first, second] {
            let outcome = try payload.withUnsafeBufferPointer { buffer in
                let operation = try ProtocolLocalOperation(
                    capability: .advertise,
                    sourceID: source,
                    payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
                )
                return processor.processOutbound(operation, sink: &sink)
            }
            #expect(outcome == .accepted)
            sink.removeAll()
        }
        let duplicate = try first.withUnsafeBufferPointer { buffer in
            let operation = try ProtocolLocalOperation(
                capability: .advertise,
                sourceID: source,
                payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            )
            return processor.processOutbound(operation, sink: &sink)
        }
        #expect(duplicate == .rejected(.duplicate))
        #expect(processor.state.activeObjects == 2)
    }

    @Test("deadvertise removes every object named by one source atomically")
    func deadvertiseRemovesMultipleObjects() throws {
        let source = Self.source
        let first = Array("{\"object\":{\"objectId\":\"11111111-1111-4111-8111-111111111111\",\"coreType\":\"Identity\"}}".utf8)
        let second = Array("{\"object\":{\"objectId\":\"22222222-2222-4222-8222-222222222222\",\"coreType\":\"Identity\"}}".utf8)
        let removal = Array("{\"objectIds\":[\"11111111-1111-4111-8111-111111111111\",\"22222222-2222-4222-8222-222222222222\"]}".utf8)
        var processor = ProtocolProcessor<2>()
        var sink = InlineProtocolActionSink<2>()
        for payload in [first, second] {
            let outcome = try payload.withUnsafeBufferPointer { buffer in
                let operation = try ProtocolLocalOperation(
                    capability: .advertise,
                    sourceID: source,
                    payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
                )
                return processor.processOutbound(operation, sink: &sink)
            }
            #expect(outcome == .accepted)
            sink.removeAll()
        }

        let outcome = try removal.withUnsafeBufferPointer { buffer in
            let operation = try ProtocolLocalOperation(
                capability: .deadvertise,
                sourceID: source,
                payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            )
            return processor.processOutbound(operation, sink: &sink)
        }
        #expect(outcome == .accepted)
        #expect(processor.state.activeObjects == 0)
    }

    @Test("Advertise, Deadvertise, and Associate retain paired atomic transitions")
    func pairedTransitionPlanning() throws {
        let sourceText = "00000000-0000-4000-8000-000000000001"
        let source = try #require(UUID16(parsing: sourceText))
        let objectID = "11111111-1111-4111-8111-111111111111"
        var advertise = "{\"object\":{\"objectId\":\"\(objectID)\",\"coreType\":\"Identity\"}}"
        var deadvertise = "{\"objectIds\":[\"\(objectID)\"]}"
        var associate = "{\"ioSourceId\":\"\(sourceText)\",\"ioActorId\":\"00000000-0000-4000-8000-000000000002\",\"associatingRoute\":\"coaty/paired\"}"
        var inbound = ProtocolProcessor<2>()
        var outbound = ProtocolProcessor<2>()

        let inboundAdvertise = try withBorrowedFrame(
            topic: "coaty/3/test/ADV:CoatyObject/\(sourceText)", payload: advertise
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            return inbound.processInbound(.profile(frame), nowMS: 1, sink: &sink)
        }
        let outboundAdvertise = try advertise.withUTF8 { bytes in
            var sink = InlineProtocolActionSink<2>()
            let operation = try ProtocolLocalOperation(
                capability: .advertise,
                sourceID: source,
                payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)
            )
            return outbound.processOutbound(
                operation, sink: &sink
            )
        }
        #expect(inboundAdvertise == .accepted)
        #expect(outboundAdvertise == .accepted)
        #expect(inbound.state.activeObjects == outbound.state.activeObjects)

        let inboundDeadvertise = try withBorrowedFrame(
            topic: "coaty/3/test/DAD/\(sourceText)", payload: deadvertise
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            return inbound.processInbound(.profile(frame), nowMS: 2, sink: &sink)
        }
        let outboundDeadvertise = try deadvertise.withUTF8 { bytes in
            var sink = InlineProtocolActionSink<1>()
            let operation = try ProtocolLocalOperation(
                capability: .deadvertise,
                sourceID: source,
                payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)
            )
            return outbound.processOutbound(
                operation, sink: &sink
            )
        }
        #expect(inboundDeadvertise == .accepted)
        #expect(outboundDeadvertise == .accepted)
        #expect(inbound.state.activeObjects == outbound.state.activeObjects)

        advertiseLocalEndpoint(sourceText, coreType: "IoSource", into: &inbound)
        advertiseLocalEndpoint(sourceText, coreType: "IoSource", into: &outbound)
        let inboundAssociate = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(sourceText)", payload: associate
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            return inbound.processInbound(.profile(frame), nowMS: 3, sink: &sink)
        }
        let outboundAssociate = try associate.withUTF8 { bytes in
            // The publication and the association change.
            var sink = InlineProtocolActionSink<2>()
            let operation = try ProtocolLocalOperation(
                capability: .associate,
                sourceID: source,
                payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)
,
                operationName: protocolSlice("test-associate")
            )
            return outbound.processOutbound(
                operation, sink: &sink
            )
        }
        #expect(inboundAssociate == .accepted)
        #expect(outboundAssociate == .accepted)
        #expect(inbound.state.activeAssociations == 1)
        #expect(inbound.state.activeAssociations == outbound.state.activeAssociations)
    }

    private static let coatyJSCoreTypes: [String] = [
        "CoatyObject",
        "User",
        "Annotation",
        "Task",
        "IoSource",
        "IoActor",
        "IoNode",
        "IoContext",
        "Identity",
        "Log",
        "Location",
        "Snapshot"
    ]

    private static func advertiseTargets(
        coreType: String,
        objectType: String,
        profile: WireProfile = .coaty3JSON
    ) throws -> [(filter: [UInt8]?, kind: ProtocolEventTypeFilterKind, isApplicationDelivery: Bool)] {
        let payload: [UInt8]
        switch profile {
        case .coaty3JSON:
            payload = Array(
                #"{"object":{"objectId":"11111111-1111-4111-8111-111111111111","coreType":"\#(coreType)","objectType":"\#(objectType)"}}"#.utf8
            )
        case .axoloty1CBOR:
            let objectStorage = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
            defer { objectStorage.deallocate() }
            var objectWriter = WireCodec(profile: .axoloty1CBOR).writer(buffer: objectStorage, capacity: 256)
            try objectWriter.beginObject()
            try objectWriter.writeUUIDField(
                "objectId",
                try #require(UUID16(parsing: "11111111-1111-4111-8111-111111111111"))
            )
            var mutableCoreType = coreType
            try mutableCoreType.withUTF8 { bytes in
                try objectWriter.writeStringField(
                    "coreType",
                    ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)
                )
            }
            var mutableObjectType = objectType
            try mutableObjectType.withUTF8 { bytes in
                try objectWriter.writeStringField(
                    "objectType",
                    ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)
                )
            }
            try objectWriter.endObject()

            let payloadStorage = UnsafeMutablePointer<UInt8>.allocate(capacity: 320)
            defer { payloadStorage.deallocate() }
            var payloadWriter = WireCodec(profile: .axoloty1CBOR).writer(buffer: payloadStorage, capacity: 320)
            try payloadWriter.beginObject()
            try payloadWriter.writeRawField(
                "object",
                ByteSlice(bytes: UnsafePointer(objectStorage), length: objectWriter.position)
            )
            try payloadWriter.endObject()
            payload = Array(UnsafeBufferPointer(start: payloadStorage, count: payloadWriter.position))
        }
        return try payload.withUnsafeBufferPointer { buffer in
            var processor = ProtocolProcessor<2>(wireCodec: WireCodec(profile: profile))
            var sink = InlineProtocolActionSink<2>()
            let operation = try ProtocolLocalOperation(
                capability: .advertise,
                sourceID: Self.source,
                payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            )
            #expect(processor.processOutbound(operation, sink: &sink) == .accepted)
            var targets: [(filter: [UInt8]?, kind: ProtocolEventTypeFilterKind, isApplicationDelivery: Bool)] = []
            for index in 0..<sink.count {
                let action = try #require(sink[index]).owned()
                guard case .publish(let publication) = action,
                      case .profile(let filter, let kind) = publication.target else {
                    Issue.record("Advertise did not emit profile publication")
                    return []
                }
                targets.append((filter, kind, publication.isApplicationDelivery))
            }
            return targets
        }
    }

    @Test("canonical and non-canonical Advertise filters match CoatyJS per core type", arguments: coatyJSCoreTypes)
    func advertiseObjectTypeFilterPerCoreType(coreType: String) throws {
        let canonical = try Self.advertiseTargets(coreType: coreType, objectType: "coaty.\(coreType)")
        try #require(canonical.count == 1)
        #expect(canonical[0].filter == Array(coreType.utf8))
        #expect(canonical[0].kind == .direct)
        #expect(canonical[0].isApplicationDelivery)

        let customObjectType = "com.example.\(coreType)Custom"
        let nonCanonical = try Self.advertiseTargets(coreType: coreType, objectType: customObjectType)
        try #require(nonCanonical.count == 2)
        #expect(nonCanonical[0].filter == Array(coreType.utf8))
        #expect(nonCanonical[0].kind == .direct)
        #expect(nonCanonical[0].isApplicationDelivery)
        #expect(nonCanonical[1].filter == Array(customObjectType.utf8))
        #expect(nonCanonical[1].kind == .objectType)
        #expect(!nonCanonical[1].isApplicationDelivery)
    }

    @Test("unknown core type always emits ADV::objectType")
    func advertiseUnknownCoreTypeAlwaysEmitsObjectTypeFilter() throws {
        for objectType in ["com.example.Custom", "coaty.CustomCore"] {
            let targets = try Self.advertiseTargets(coreType: "CustomCore", objectType: objectType)
            try #require(targets.count == 2)
            #expect(targets[0].filter == Array("CustomCore".utf8))
            #expect(targets[0].kind == .direct)
            #expect(targets[0].isApplicationDelivery)
            #expect(targets[1].filter == Array(objectType.utf8))
            #expect(targets[1].kind == .objectType)
            #expect(!targets[1].isApplicationDelivery)
        }
    }

    @Test("JSON-escaped canonical objectType does not emit ADV::")
    func advertiseEscapedCanonicalObjectTypeEmitsOnlyCoreTypeFilter() throws {
        let targets = try Self.advertiseTargets(coreType: "IoSource", objectType: #"coaty.\u0049oSource"#)
        try #require(targets.count == 1)
        #expect(targets[0].filter == Array("IoSource".utf8))
        #expect(targets[0].kind == .direct)
        #expect(targets[0].isApplicationDelivery)
    }

    @Test("axoloty/1 CBOR matches CoatyJS canonical and non-canonical Advertise filters")
    func cborAdvertiseFiltersMatchCanonicalAndNonCanonicalCoreTypes() throws {
        let canonicalCoaty = try Self.advertiseTargets(
            coreType: "CoatyObject",
            objectType: "coaty.CoatyObject",
            profile: .axoloty1CBOR
        )
        try #require(canonicalCoaty.count == 1)
        #expect(canonicalCoaty[0].filter == Array("CoatyObject".utf8))
        #expect(canonicalCoaty[0].kind == .direct)

        let canonicalSource = try Self.advertiseTargets(
            coreType: "IoSource",
            objectType: "coaty.IoSource",
            profile: .axoloty1CBOR
        )
        try #require(canonicalSource.count == 1)
        #expect(canonicalSource[0].filter == Array("IoSource".utf8))
        #expect(canonicalSource[0].kind == .direct)

        let nonCanonicalSource = try Self.advertiseTargets(
            coreType: "IoSource",
            objectType: "com.example.Thermometer",
            profile: .axoloty1CBOR
        )
        try #require(nonCanonicalSource.count == 2)
        #expect(nonCanonicalSource[0].filter == Array("IoSource".utf8))
        #expect(nonCanonicalSource[0].kind == .direct)
        #expect(nonCanonicalSource[1].filter == Array("com.example.Thermometer".utf8))
        #expect(nonCanonicalSource[1].kind == .objectType)

        let unknownCore = try Self.advertiseTargets(
            coreType: "CustomCore",
            objectType: "coaty.CustomCore",
            profile: .axoloty1CBOR
        )
        try #require(unknownCore.count == 2)
        #expect(unknownCore[0].filter == Array("CustomCore".utf8))
        #expect(unknownCore[1].filter == Array("coaty.CustomCore".utf8))
        #expect(unknownCore[1].kind == .objectType)
    }
}
