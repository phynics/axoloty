// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire

/// Soft-state presence is an `axoloty/1` processor policy. These tests pin the
/// opt-in boundary, renew/re-announce, expiry, and suspend/resume behavior.
extension ProtocolProcessorTests {
    private static let peer = "00000000-0000-4000-8000-000000000201"
    private static let actor = "00000000-0000-4000-8000-000000000202"
    private static let other = "00000000-0000-4000-8000-000000000203"

    private static func makePresenceProcessor() throws -> ProtocolProcessor<4> {
        try ProtocolProcessor<4>(
            wireCodec: WireCodec(profile: .axoloty1CBOR),
            presencePolicy: .enabled
        )
    }

    private static func encodeCBOR(
        _ body: (inout WireWriter) throws -> Void
    ) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 1_024)
        let length = try output.withUnsafeMutableBufferPointer { buffer throws -> Int in
            var writer = WireCodec(profile: .axoloty1CBOR).writer(
                buffer: buffer.baseAddress!,
                capacity: buffer.count
            )
            try body(&writer)
            return writer.position
        }
        output.removeSubrange(length..<output.count)
        return output
    }

    private static func writeText(
        _ writer: inout WireWriter,
        _ key: StaticString,
        _ value: String
    ) throws {
        let bytes = Array(value.utf8)
        try bytes.withUnsafeBufferPointer { buffer throws in
            try writer.writeStringField(key, ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
        }
    }

    private static func objectPayload(
        objectID: String,
        coreType: String = "IoSource",
        objectType: String? = nil
    ) throws -> [UInt8] {
        try encodeCBOR { writer in
            try writer.beginObject()
            try writer.writeUUIDField("objectId", UUID16(parsing: objectID)!)
            try writer.writeComma()
            try writeText(&writer, "coreType", coreType)
            try writer.writeComma()
            try writeText(&writer, "objectType", objectType ?? "coaty.\(coreType)")
            try writer.writeComma()
            try writeText(&writer, "name", "presence-object")
            try writer.endObject()
        }
    }

    private static func advertisePayload(
        objectID: String,
        leaseMS: Int?,
        ownerEpoch: Int?,
        coreType: String = "IoSource",
        objectType: String? = nil
    ) throws -> [UInt8] {
        let object = try objectPayload(objectID: objectID, coreType: coreType, objectType: objectType)
        return try encodeCBOR { writer in
            try writer.beginObject()
            try object.withUnsafeBufferPointer { buffer throws in
                try writer.writeRawField("object", ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
            }
            if let leaseMS {
                try writer.writeComma()
                try writer.writeIntField("leaseMs", leaseMS)
            }
            if let ownerEpoch {
                try writer.writeComma()
                try writer.writeIntField("ownerEpoch", ownerEpoch)
            }
            try writer.endObject()
        }
    }

    private static func associatePayload(
        sourceID: String,
        actorID: String,
        route: String = "coaty/io/presence",
        external: Bool = false
    ) throws -> [UInt8] {
        try encodeCBOR { writer in
            try writer.beginObject()
            try writer.writeUUIDField("ioActorId", UUID16(parsing: actorID)!)
            try writer.writeComma()
            try writer.writeUUIDField("ioSourceId", UUID16(parsing: sourceID)!)
            if external {
                try writer.writeComma()
                try writer.writeBoolField("isExternalRoute", true)
            }
            try writer.writeComma()
            try writeText(&writer, "associatingRoute", route)
            try writer.endObject()
        }
    }

    private static func withCBORFrame<R>(
        topic: String,
        payload: [UInt8],
        _ body: (BorrowedProtocolFrame) throws -> R
    ) throws -> R {
        let topicBytes = Array(topic.utf8)
        return try topicBytes.withUnsafeBufferPointer { topicBuffer in
            try payload.withUnsafeBufferPointer { payloadBuffer in
                let view = TopicView(topicBytes: topicBuffer.baseAddress!, length: topicBuffer.count)
                let bytes = ByteSlice(bytes: payloadBuffer.baseAddress!, length: payloadBuffer.count)
                return try body(try BorrowedProtocolFrame(topic: view, payload: bytes))
            }
        }
    }

    private static func advertise(
        _ payload: [UInt8],
        from source: String,
        into processor: inout ProtocolProcessor<4>,
        nowMS: UInt32
    ) throws -> (ProtocolProcessOutcome, Int) {
        try withCBORFrame(topic: "axoloty/1/presence/ADV:CoatyObject/\(source)", payload: payload) { frame in
            var sink = InlineProtocolActionSink<8>()
            let outcome = processor.processInbound(.profile(frame), nowMS: nowMS, sink: &sink)
            return (outcome, sink.count)
        }
    }

    private static func advertiseLocalActor(into processor: inout ProtocolProcessor<4>) {
        do {
            let payload = try advertisePayload(objectID: actor, leaseMS: nil, ownerEpoch: nil, coreType: "IoActor")
            #expect(sendAdvertise(payload, from: other, into: &processor, nowMS: 0).0 == .accepted)
        } catch {
            Issue.record(error)
        }
    }

    private static func associate(
        _ payload: [UInt8],
        from source: String,
        into processor: inout ProtocolProcessor<4>,
        nowMS: UInt32
    ) throws -> ProtocolProcessOutcome {
        try withCBORFrame(topic: "axoloty/1/presence/ASC:test-context/\(source)", payload: payload) { frame in
            var sink = InlineProtocolActionSink<8>()
            return processor.processInbound(.profile(frame), nowMS: nowMS, sink: &sink)
        }
    }

    private static func associateExternal(
        _ payload: [UInt8],
        from source: String,
        into processor: inout ProtocolProcessor<4>,
        nowMS: UInt32
    ) throws -> ProtocolProcessOutcome {
        try withCBORFrame(topic: "axoloty/1/presence/ASC:test-context/\(source)", payload: payload) { frame in
            var sink = InlineProtocolActionSink<8>()
            return processor.processInbound(
                .profile(frame),
                nowMS: nowMS,
                classifier: MultiExternalRouteClassifier(),
                sink: &sink
            )
        }
    }

    @Test("presence requires an axoloty/1 codec")
    func presenceRejectsCoatyCodec() {
        #expect(throws: ProtocolPresenceConfigurationError.unsupportedWireProfile) {
            _ = try ProtocolProcessor<4>(
                wireCodec: WireCodec(profile: .coaty3JSON),
                presencePolicy: .enabled
            )
        }
    }

    @Test("presence validates the pair and bounds before mutation")
    func presenceValidatesPairAndBounds() throws {
        var processor = try Self.makePresenceProcessor()
        let partial = try Self.advertisePayload(objectID: Self.peer, leaseMS: 10_000, ownerEpoch: nil)
        #expect(try Self.advertise(partial, from: Self.peer, into: &processor, nowMS: 1).0
            == .rejected(.malformedPayload))
        let zeroLease = try Self.advertisePayload(objectID: Self.peer, leaseMS: 0, ownerEpoch: 1)
        #expect(try Self.advertise(zeroLease, from: Self.peer, into: &processor, nowMS: 1).0
            == .rejected(.malformedPayload))
        let largeLease = try Self.advertisePayload(objectID: Self.peer, leaseMS: 3_600_001, ownerEpoch: 1)
        #expect(try Self.advertise(largeLease, from: Self.peer, into: &processor, nowMS: 1).0
            == .rejected(.malformedPayload))
        #expect(processor.state.activeObjects == 0)
    }

    @Test("a same-epoch refresh renews without an action or generation change")
    func presenceRenewKeepsStateAndRows() throws {
        var processor = try Self.makePresenceProcessor()
        Self.advertiseLocalActor(into: &processor)
        let announce = try Self.advertisePayload(objectID: Self.peer, leaseMS: 10_000, ownerEpoch: 7)
        let first = try Self.advertise(announce, from: Self.peer, into: &processor, nowMS: 100)
        #expect(first.0 == .accepted && first.1 == 1)
        let association = try Self.associatePayload(sourceID: Self.peer, actorID: Self.actor)
        #expect(try Self.associate(association, from: Self.peer, into: &processor, nowMS: 101) == .accepted)
        let generation = processor.state.generation

        let renew = try Self.advertise(announce, from: Self.peer, into: &processor, nowMS: 5_000)
        #expect(renew.0 == .accepted && renew.1 == 0)
        #expect(processor.state.generation == generation)
        #expect(processor.state.activeAssociations == 1)
    }

    @Test("a changed epoch re-announces, delivers, and releases rows")
    func presenceReannounceReleasesRows() throws {
        var processor = try Self.makePresenceProcessor()
        Self.advertiseLocalActor(into: &processor)
        let first = try Self.advertisePayload(objectID: Self.peer, leaseMS: 10_000, ownerEpoch: 1)
        #expect(try Self.advertise(first, from: Self.peer, into: &processor, nowMS: 100).0 == .accepted)
        let association = try Self.associatePayload(sourceID: Self.peer, actorID: Self.actor)
        #expect(try Self.associate(association, from: Self.peer, into: &processor, nowMS: 101) == .accepted)

        let second = try Self.advertisePayload(objectID: Self.peer, leaseMS: 10_000, ownerEpoch: 2)
        let reannounce = try Self.advertise(second, from: Self.peer, into: &processor, nowMS: 200)
        #expect(reannounce.0 == .accepted)
        #expect(reannounce.1 == 2)
        #expect(processor.state.activeAssociations == 0)
        #expect(processor.state.activeObjects == 2)
    }

    @Test("a short sink rejects a re-announce without mutation")
    func presenceReannounceRejectsWithShortSink() throws {
        var processor = try Self.makePresenceProcessor()
        Self.advertiseLocalActor(into: &processor)
        let first = try Self.advertisePayload(objectID: Self.peer, leaseMS: 10_000, ownerEpoch: 1)
        #expect(try Self.advertise(first, from: Self.peer, into: &processor, nowMS: 100).0 == .accepted)
        let association = try Self.associatePayload(sourceID: Self.peer, actorID: Self.actor)
        #expect(try Self.associate(association, from: Self.peer, into: &processor, nowMS: 101) == .accepted)
        let generation = processor.state.generation

        let second = try Self.advertisePayload(objectID: Self.peer, leaseMS: 10_000, ownerEpoch: 2)
        try Self.withCBORFrame(topic: "axoloty/1/presence/ADV:CoatyObject/\(Self.peer)", payload: second) { frame in
            var sink = InlineProtocolActionSink<1>()
            let outcome = processor.processInbound(.profile(frame), nowMS: 200, sink: &sink)
            #expect(outcome == .rejected(.capacityExceeded))
            #expect(sink.count == 0)
        }
        #expect(processor.state.activeAssociations == 1)
        #expect(processor.state.generation == generation)
    }

    @Test("expiry removes one peer object and leaves rows")
    func presenceExpiryRemovesOneObject() throws {
        var processor = try Self.makePresenceProcessor()
        Self.advertiseLocalActor(into: &processor)
        let announce = try Self.advertisePayload(objectID: Self.peer, leaseMS: 1_000, ownerEpoch: 1)
        #expect(try Self.advertise(announce, from: Self.peer, into: &processor, nowMS: 100).0 == .accepted)
        let association = try Self.associatePayload(sourceID: Self.peer, actorID: Self.actor)
        #expect(try Self.associate(association, from: Self.peer, into: &processor, nowMS: 101) == .accepted)

        #expect(processor.expirePresence(nowMS: 1_099) == nil)
        let expiredValue = processor.expirePresence(nowMS: 1_100)
        let expired = try #require(expiredValue)
        #expect(expired.sourceID == UUID16(parsing: Self.peer))
        #expect(expired.objectID == UUID16(parsing: Self.peer))
        #expect(processor.state.activeObjects == 1)
        #expect(processor.state.activeAssociations == 1)
        #expect(processor.expirePresence(nowMS: 1_100) == nil)
    }

    @Test("a host that is gone loses the leased objects of that start only")
    func presenceEndsForOneStart() throws {
        var processor = try Self.makePresenceProcessor()
        let source = try #require(UUID16(parsing: Self.peer))
        let object = "00000000-0000-4000-8000-000000000261"
        for id in [Self.peer, object] {
            let leased = try Self.advertisePayload(objectID: id, leaseMS: 1_000, ownerEpoch: 2)
            #expect(try Self.advertise(leased, from: Self.peer, into: &processor, nowMS: 100).0 == .accepted)
        }
        let foreign = try Self.advertisePayload(objectID: Self.other, leaseMS: 1_000, ownerEpoch: 2)
        #expect(try Self.advertise(foreign, from: Self.other, into: &processor, nowMS: 100).0 == .accepted)

        // An earlier start of the same host.
        #expect(processor.endPresence(sourceID: source, ownerEpoch: 1) == nil)
        processor.suspendPresence()
        #expect(processor.endPresence(sourceID: source, ownerEpoch: 2) == nil)
        processor.resumePresence(nowMS: 200)
        #expect(processor.state.activeObjects == 3)

        let generation = processor.state.generation
        #expect(processor.endPresence(sourceID: source, ownerEpoch: 2) == source)
        #expect(processor.endPresence(sourceID: source, ownerEpoch: 2) == UUID16(parsing: object))
        #expect(processor.endPresence(sourceID: source, ownerEpoch: 2) == nil)
        #expect(processor.state.generation == generation + 2)
        #expect(processor.state.activeObjects == 1)
    }

    @Test("suspend keeps leased peers, drops unleased peers, and resume re-bases")
    func presenceSuspendAndResume() throws {
        var processor = try Self.makePresenceProcessor()
        let leased = try Self.advertisePayload(objectID: Self.peer, leaseMS: 1_000, ownerEpoch: 1)
        let unleased = try Self.advertisePayload(objectID: Self.other, leaseMS: nil, ownerEpoch: nil)
        #expect(try Self.advertise(leased, from: Self.peer, into: &processor, nowMS: 100).0 == .accepted)
        #expect(try Self.advertise(unleased, from: Self.other, into: &processor, nowMS: 101).0 == .accepted)

        processor.suspendPresence()
        #expect(processor.state.activeObjects == 1)
        #expect(processor.expirePresence(nowMS: 100_000) == nil)

        processor.resumePresence(nowMS: 100_000)
        #expect(processor.expirePresence(nowMS: 100_999) == nil)
        #expect(processor.expirePresence(nowMS: 101_000) != nil)
        #expect(processor.state.activeObjects == 0)
        processor.suspendPresence()
        #expect(processor.state.activeObjects == 0)
        processor.resumePresence(nowMS: 200_000)
        processor.resumePresence(nowMS: 200_001)
    }

    @Test("axoloty/1 presence off rejects repeat Advertise and never expires")
    func presenceOffKeepsLegacyBehavior() throws {
        var processor = ProtocolProcessor<4>(wireCodec: WireCodec(profile: .axoloty1CBOR))
        let announce = try Self.advertisePayload(objectID: Self.peer, leaseMS: 1_000, ownerEpoch: 1)
        #expect(try Self.advertise(announce, from: Self.peer, into: &processor, nowMS: 100).0 == .accepted)
        let repeatResult = try Self.advertise(announce, from: Self.peer, into: &processor, nowMS: 200)
        #expect(repeatResult.0 == .rejected(.duplicate))
        #expect(repeatResult.1 == 0)
        #expect(processor.expirePresence(nowMS: 1_000_000) == nil)
        #expect(processor.state.activeObjects == 1)
    }

    private static func sendAdvertise(
        _ payload: [UInt8],
        from source: String,
        into processor: inout ProtocolProcessor<4>,
        nowMS: UInt32
    ) -> (ProtocolProcessOutcome, Int) {
        payload.withUnsafeBufferPointer { buffer in
            var sink = InlineProtocolActionSink<8>()
            let operation = ProtocolLocalOperation.advertise(
                sourceID: UUID16(parsing: source)!,
                payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            )
            let outcome = processor.processOutbound(operation, nowMS: nowMS, sink: &sink)
            return (outcome, sink.count)
        }
    }

    @Test("a local leased Advertise stores presence and refreshes")
    func presenceLocalRefresh() throws {
        var processor = try Self.makePresenceProcessor()
        let payload = try Self.advertisePayload(objectID: Self.peer, leaseMS: 1_000, ownerEpoch: 1)
        #expect(Self.sendAdvertise(payload, from: Self.peer, into: &processor, nowMS: 100).0 == .accepted)
        #expect(processor.state.activeObjects == 1)
        let generation = processor.state.generation
        #expect(processor.expirePresence(nowMS: 1_000_000) == nil)

        #expect(Self.sendAdvertise(payload, from: Self.peer, into: &processor, nowMS: 500).0 == .accepted)
        #expect(processor.state.generation == generation)

        let reannounce = try Self.advertisePayload(objectID: Self.peer, leaseMS: 1_000, ownerEpoch: 2)
        #expect(Self.sendAdvertise(reannounce, from: Self.peer, into: &processor, nowMS: 600).0 == .accepted)
        #expect(processor.state.generation == generation &+ 1)
    }

    @Test("a suspended full table evicts the oldest leased peer for a local advertise")
    func presenceSuspendedEviction() throws {
        var processor = try Self.makePresenceProcessor()
        let peer = try Self.advertisePayload(objectID: Self.other, leaseMS: 1_000, ownerEpoch: 1)
        #expect(try Self.advertise(peer, from: Self.other, into: &processor, nowMS: 100).0 == .accepted)
        processor.suspendPresence()
        #expect(processor.state.activeObjects == 1)

        for index in 0..<4 {
            let object = "00000000-0000-4000-8000-00000000021\(index)"
            let payload = try Self.advertisePayload(objectID: object, leaseMS: 1_000, ownerEpoch: 1)
            let result = Self.sendAdvertise(payload, from: object, into: &processor, nowMS: 200 + UInt32(index))
            #expect(result.0 == .accepted)
        }
        #expect(processor.state.activeObjects == 4)
    }

    /// The table has four slots.
    @Test("a peer without a slot is delivered with each refresh, and tracked when a slot is free")
    func presenceUntrackedPeer() throws {
        var processor = try Self.makePresenceProcessor()
        func object(_ index: Int) -> String { "00000000-0000-4000-8000-00000000024\(index)" }
        func announce(_ index: Int, at nowMS: UInt32) throws -> Int {
            let payload = try Self.advertisePayload(objectID: object(index), leaseMS: 10_000, ownerEpoch: 1)
            let result = try Self.advertise(payload, from: object(index), into: &processor, nowMS: nowMS)
            #expect(result.0 == .accepted)
            return result.1
        }
        for index in 0..<4 { #expect(try announce(index, at: 100) == 1) }
        #expect(try announce(4, at: 200) == 1)
        #expect(try announce(4, at: 300) == 1)
        #expect(processor.state.activeObjects == 4)
        // The tracked ones renew silently and expire. The other one does not.
        for index in 1..<4 { #expect(try announce(index, at: 5_000) == 0) }
        #expect(processor.expirePresence(nowMS: 10_100)?.objectID == UUID16(parsing: object(0)))
        #expect(processor.expirePresence(nowMS: 10_100) == nil)

        #expect(try announce(4, at: 10_200) == 1)
        #expect(processor.state.activeObjects == 4)
        #expect(try announce(4, at: 10_300) == 0)
    }

    @Test("a local object replaces a peer without a lease, then the one heard least recently")
    func presenceReplacementOrder() throws {
        var processor = try Self.makePresenceProcessor()
        func object(_ index: Int) -> String { "00000000-0000-4000-8000-00000000025\(index)" }
        func announce(_ index: Int, lease: Int?, at nowMS: UInt32) throws -> Int {
            let payload = try Self.advertisePayload(
                objectID: object(index), leaseMS: lease, ownerEpoch: lease == nil ? nil : 1
            )
            let result = try Self.advertise(payload, from: object(index), into: &processor, nowMS: nowMS)
            #expect(result.0 == .accepted)
            return result.1
        }
        for (index, nowMS) in [(0, 300), (1, 100), (2, 200)] as [(Int, UInt32)] {
            #expect(try announce(index, lease: 60_000, at: nowMS) == 1)
        }
        #expect(try announce(3, lease: nil, at: 50) == 1)

        for index in 5...8 {
            let payload = try Self.advertisePayload(objectID: object(index), leaseMS: 60_000, ownerEpoch: 1)
            #expect(Self.sendAdvertise(payload, from: object(index), into: &processor, nowMS: 400).0 == .accepted)
            var state = ProtocolFixedStateSnapshot<4>()
            processor.copyState(into: &state)
            let peers = (0..<4).compactMap { state.activeObjectIDs[$0] }.filter { id in
                (0...3).contains { UUID16(parsing: object($0)) == id }
            }
            // Object 3 goes first, then 1, 2 and 0.
            let left = [5: [0, 1, 2], 6: [0, 2], 7: [0], 8: []][index] ?? []
            #expect(peers == left.compactMap { UUID16(parsing: object($0)) })
        }
        let payload = try Self.advertisePayload(objectID: object(9), leaseMS: 60_000, ownerEpoch: 1)
        #expect(Self.sendAdvertise(payload, from: object(9), into: &processor, nowMS: 400).0
            == .rejected(.capacityExceeded))
        // The replaced peers return with their next refresh, but without a slot.
        #expect(try announce(1, lease: 60_000, at: 500) == 1)
        #expect(processor.state.activeObjects == 4)
    }

    @Test("a rejected suspended eviction keeps the victim")
    func presenceSuspendedEvictionRejectsWithFullSink() throws {
        var processor = try Self.makePresenceProcessor()
        let peer = try Self.advertisePayload(objectID: Self.other, leaseMS: 1_000, ownerEpoch: 1)
        #expect(try Self.advertise(peer, from: Self.other, into: &processor, nowMS: 100).0 == .accepted)
        processor.suspendPresence()
        for index in 0..<3 {
            let object = "00000000-0000-4000-8000-00000000022\(index)"
            let payload = try Self.advertisePayload(objectID: object, leaseMS: 1_000, ownerEpoch: 1)
            #expect(Self.sendAdvertise(payload, from: object, into: &processor, nowMS: 200 + UInt32(index)).0 == .accepted)
        }
        let generation = processor.state.generation
        let candidate = try Self.advertisePayload(
            objectID: "00000000-0000-4000-8000-000000000229",
            leaseMS: 1_000,
            ownerEpoch: 1,
            coreType: "CoatyObject",
            objectType: "com.example.Candidate"
        )
        try Self.withCBORFrame(topic: "axoloty/1/presence/ADV:CoatyObject/00000000-0000-4000-8000-000000000229", payload: candidate) { frame in
            var sink = InlineProtocolActionSink<1>()
            let operation = ProtocolLocalOperation.advertise(
                sourceID: UUID16(parsing: "00000000-0000-4000-8000-000000000229")!,
                payload: frame.payload
            )
            #expect(processor.processOutbound(operation, nowMS: 300, sink: &sink) == .rejected(.capacityExceeded))
            #expect(sink.count == 0)
        }
        #expect(processor.state.activeObjects == 4)
        #expect(processor.state.generation == generation)
        processor.resumePresence(nowMS: 1_000)
        #expect(processor.expirePresence(nowMS: 2_000) != nil)
    }

    @Test("an inbound leased Advertise during suspension keeps its lease")
    func presenceSuspendedInboundKeepsLease() throws {
        var processor = try Self.makePresenceProcessor()
        let generation = processor.state.generation
        processor.suspendPresence()
        #expect(processor.state.generation == generation &+ 1)
        let announce = try Self.advertisePayload(objectID: Self.peer, leaseMS: 1_000, ownerEpoch: 1)
        #expect(try Self.advertise(announce, from: Self.peer, into: &processor, nowMS: 100).0 == .accepted)
        #expect(processor.state.activeObjects == 1)
        processor.resumePresence(nowMS: 1_000)
        #expect(processor.expirePresence(nowMS: 2_000) != nil)
    }

    @Test("coaty/3 delivers repeats despite presence fields and never expires")
    func presenceFieldsOnCoatyCoreAreIgnored() throws {
        var processor = ProtocolProcessor<4>()
        let payload = """
        {"object":{"objectId":"\(Self.peer)","coreType":"IoSource","objectType":"coaty.IoSource","name":"json"},"leaseMs":1000,"ownerEpoch":1}
        """
        try withBorrowedFrame(topic: "coaty/3/test/ADV:CoatyObject/\(Self.peer)", payload: payload) { frame in
            var sink = InlineProtocolActionSink<4>()
            #expect(processor.processInbound(.profile(frame), nowMS: 100, sink: &sink) == .accepted)
            #expect(sink.count == 1)
        }
        try withBorrowedFrame(topic: "coaty/3/test/ADV:CoatyObject/\(Self.peer)", payload: payload) { frame in
            var sink = InlineProtocolActionSink<4>()
            #expect(processor.processInbound(.profile(frame), nowMS: 200, sink: &sink) == .accepted)
            #expect(sink.count == 1)
        }
        #expect(processor.expirePresence(nowMS: 1_000_000) == nil)
        #expect(processor.state.activeObjects == 1)
    }

    @Test("presence expiry crosses the wrapping clock boundary")
    func presenceExpiryAcrossWrap() throws {
        var processor = try Self.makePresenceProcessor()
        let start = UInt32.max - 500
        let announce = try Self.advertisePayload(objectID: Self.peer, leaseMS: 1_000, ownerEpoch: 1)
        #expect(try Self.advertise(announce, from: Self.peer, into: &processor, nowMS: start).0 == .accepted)
        #expect(processor.expirePresence(nowMS: 498) == nil)
        #expect(processor.expirePresence(nowMS: 499) != nil)
    }

    @Test("an external row makes a re-announce release three actions")
    func presenceReannounceExternalRow() throws {
        var processor = try Self.makePresenceProcessor()
        Self.advertiseLocalActor(into: &processor)
        let announce = try Self.advertisePayload(objectID: Self.peer, leaseMS: 1_000, ownerEpoch: 1)
        #expect(try Self.advertise(announce, from: Self.peer, into: &processor, nowMS: 100).0 == .accepted)
        let association = try Self.associatePayload(
            sourceID: Self.peer,
            actorID: Self.actor,
            route: "external/io-a",
            external: true
        )
        #expect(try Self.associateExternal(association, from: Self.peer, into: &processor, nowMS: 101) == .accepted)
        let reannounce = try Self.advertisePayload(objectID: Self.peer, leaseMS: 1_000, ownerEpoch: 2)
        let generation = processor.state.generation

        try Self.withCBORFrame(topic: "axoloty/1/presence/ADV:CoatyObject/\(Self.peer)", payload: reannounce) { frame in
            var sink = InlineProtocolActionSink<2>()
            let outcome = processor.processInbound(.profile(frame), nowMS: 200, sink: &sink)
            #expect(outcome == .rejected(.capacityExceeded))
            #expect(sink.count == 0)
        }
        #expect(processor.state.activeAssociations == 1)
        #expect(processor.state.generation == generation)

        try Self.withCBORFrame(topic: "axoloty/1/presence/ADV:CoatyObject/\(Self.peer)", payload: reannounce) { frame in
            var sink = InlineProtocolActionSink<3>()
            let outcome = processor.processInbound(.profile(frame), nowMS: 200, sink: &sink)
            #expect(outcome == .accepted)
            #expect(sink.count == 3)
            guard case .deliver(_) = sink[0] else { Issue.record("expected delivery first"); return }
            guard case .externalRouteDeactivated(_) = sink[1] else { Issue.record("expected deactivation second"); return }
            guard case .associationChanged(_) = sink[2] else { Issue.record("expected release third"); return }
        }
        #expect(processor.state.activeAssociations == 0)
    }

    @Test("a peer actor re-announce releases only its row on a shared external route")
    func peerActorReannounceKeepsLocalSubscription() throws {
        var processor = try Self.makePresenceProcessor()
        for (id, role) in [(Self.other, "IoSource"), (Self.actor, "IoActor")] {
            let local = try Self.advertisePayload(objectID: id, leaseMS: 1_000, ownerEpoch: 1, coreType: role)
            #expect(Self.sendAdvertise(local, from: id, into: &processor, nowMS: 99).0 == .accepted)
        }
        let announce = try Self.advertisePayload(objectID: Self.peer, leaseMS: 1_000, ownerEpoch: 1, coreType: "IoActor")
        #expect(try Self.advertise(announce, from: Self.peer, into: &processor, nowMS: 100).0 == .accepted)
        for actor in [Self.actor, Self.peer] {
            let association = try Self.associatePayload(
                sourceID: Self.other, actorID: actor, route: "external/io-a", external: true
            )
            #expect(try Self.associateExternal(association, from: Self.peer, into: &processor, nowMS: 101) == .accepted)
        }
        let reannounce = try Self.advertisePayload(objectID: Self.peer, leaseMS: 1_000, ownerEpoch: 2, coreType: "IoActor")
        let before = processor.state
        try Self.withCBORFrame(topic: "axoloty/1/presence/ADV:CoatyObject/\(Self.peer)", payload: reannounce) { frame in
            var small = InlineProtocolActionSink<1>()
            #expect(processor.processInbound(.profile(frame), nowMS: 200, sink: &small) == .rejected(.capacityExceeded))
            #expect(small.count == 0)
            #expect(processor.state == before)

            var sink = InlineProtocolActionSink<2>()
            #expect(processor.processInbound(.profile(frame), nowMS: 200, sink: &sink) == .accepted)
            #expect(sink.count == 2)
            guard case .deliver = sink[0], case .associationChanged(let release) = sink[1] else {
                Issue.record("expected delivery and peer release only")
                return
            }
            #expect(release.actorID == UUID16(parsing: Self.peer))
            #expect(release.change == .removed)
        }
        #expect(processor.state.activeAssociations == 1)
        #expect(processor.ioAssociationState(forActor: UUID16(parsing: Self.actor)!).hasAssociations)
    }

    @Test("a peer epoch change cannot release a different owner's same-ID association")
    func presenceReannounceWithSurvivingOwner() {
        var processor = try! Self.makePresenceProcessor()
        let announce = try! Self.advertisePayload(objectID: Self.other, leaseMS: 1_000, ownerEpoch: 1)
        #expect(Self.sendAdvertise(announce, from: Self.other, into: &processor, nowMS: 99).0 == .accepted)
        #expect(try! Self.advertise(announce, from: Self.peer, into: &processor, nowMS: 100).0 == .accepted)
        let association = try! Self.associatePayload(sourceID: Self.other, actorID: Self.actor)
        #expect(try! Self.associate(association, from: Self.peer, into: &processor, nowMS: 101) == .accepted)
        let changed = try! Self.advertisePayload(objectID: Self.other, leaseMS: 1_000, ownerEpoch: 2)
        let result = try! Self.advertise(changed, from: Self.peer, into: &processor, nowMS: 200)
        #expect(result.0 == .accepted)
        #expect(result.1 == 1)
        #expect(processor.state.activeObjects == 2)
        #expect(processor.state.activeAssociations == 1)
    }

    @Test("a local Advertise into a full suspended all-local table is rejected")
    func presenceSuspendedNoVictim() throws {
        var processor = try Self.makePresenceProcessor()
        for index in 0..<4 {
            let object = "00000000-0000-4000-8000-00000000023\(index)"
            let payload = try Self.advertisePayload(objectID: object, leaseMS: 1_000, ownerEpoch: 1)
            #expect(Self.sendAdvertise(payload, from: object, into: &processor, nowMS: 100 + UInt32(index)).0 == .accepted)
        }
        processor.suspendPresence()
        let generation = processor.state.generation
        let extra = try Self.advertisePayload(
            objectID: "00000000-0000-4000-8000-000000000239",
            leaseMS: 1_000,
            ownerEpoch: 1
        )
        #expect(Self.sendAdvertise(extra, from: "00000000-0000-4000-8000-000000000239", into: &processor, nowMS: 200).0
            == .rejected(.capacityExceeded))
        #expect(processor.state.activeObjects == 4)
        #expect(processor.state.generation == generation)
    }

    @Test("an unleased rollback clears the lease and releases rows")
    func presenceUnleasedRollback() throws {
        var processor = try Self.makePresenceProcessor()
        Self.advertiseLocalActor(into: &processor)
        let leased = try Self.advertisePayload(objectID: Self.peer, leaseMS: 1_000, ownerEpoch: 1)
        #expect(try Self.advertise(leased, from: Self.peer, into: &processor, nowMS: 100).0 == .accepted)
        let association = try Self.associatePayload(sourceID: Self.peer, actorID: Self.actor)
        #expect(try Self.associate(association, from: Self.peer, into: &processor, nowMS: 101) == .accepted)
        let bare = try Self.advertisePayload(objectID: Self.peer, leaseMS: nil, ownerEpoch: nil)
        let rollback = try Self.advertise(bare, from: Self.peer, into: &processor, nowMS: 200)
        #expect(rollback.0 == .accepted && rollback.1 == 2)
        #expect(processor.state.activeAssociations == 0)
        #expect(processor.state.activeObjects == 2)
        #expect(processor.expirePresence(nowMS: 1_000_000) == nil)
    }

    @Test("a hard transport reset discards leased peers with presence on")
    func presenceHardResetDiscardsLeasedPeers() throws {
        var processor = try Self.makePresenceProcessor()
        let announce = try Self.advertisePayload(objectID: Self.peer, leaseMS: 1_000, ownerEpoch: 1)
        #expect(try Self.advertise(announce, from: Self.peer, into: &processor, nowMS: 100).0 == .accepted)
        processor.resetTransport()
        #expect(processor.state.activeObjects == 0)
        #expect(processor.expirePresence(nowMS: 1_000_000) == nil)
        #expect(try Self.advertise(announce, from: Self.peer, into: &processor, nowMS: 200).0 == .accepted)
        #expect(processor.state.activeObjects == 1)
    }

    // MARK: - The two routes of an application type

    private static func receive(
        _ payload: [UInt8],
        filter: String,
        into processor: inout ProtocolProcessor<4>,
        nowMS: UInt32
    ) throws -> (ProtocolProcessOutcome, Int) {
        try withCBORFrame(topic: "axoloty/1/presence/ADV:\(filter)/\(peer)", payload: payload) { frame in
            var sink = InlineProtocolActionSink<8>()
            let outcome = processor.processInbound(.profile(frame), nowMS: nowMS, sink: &sink)
            return (outcome, sink.count)
        }
    }

    /// Receives one Advertise on the core route and on the object-type route.
    /// The second one must change nothing.
    ///
    /// - Returns: The outcome and the number of actions of the core route.
    private static func receiveOnBothRoutes(
        _ payload: [UInt8],
        objectTypeFirst: Bool,
        into processor: inout ProtocolProcessor<4>,
        nowMS: UInt32
    ) throws -> (ProtocolProcessOutcome, Int) {
        var core: (ProtocolProcessOutcome, Int) = (.ignored, 0)
        for isObjectType in [objectTypeFirst, !objectTypeFirst] {
            guard isObjectType else {
                core = try receive(payload, filter: "CoatyObject", into: &processor, nowMS: nowMS)
                continue
            }
            let before = processor.state
            let alternate = try receive(payload, filter: ":com.example.Device", into: &processor, nowMS: nowMS)
            #expect(alternate.0 == .ignored)
            #expect(alternate.1 == 0)
            #expect(processor.state == before)
        }
        return core
    }

    private static func devicePayload(leaseMS: Int? = 1_000, ownerEpoch: Int? = 1) throws -> [UInt8] {
        try advertisePayload(
            objectID: peer, leaseMS: leaseMS, ownerEpoch: ownerEpoch,
            coreType: "CoatyObject", objectType: "com.example.Device"
        )
    }

    private static func makeProcessor(hasPresence: Bool) throws -> ProtocolProcessor<4> {
        try ProtocolProcessor<4>(
            wireCodec: WireCodec(profile: .axoloty1CBOR),
            presencePolicy: hasPresence ? .enabled : .disabled
        )
    }

    @Test("an axoloty/1 Advertise on both routes is delivered once", arguments: [false, true], [false, true])
    func bothAdvertiseRoutes(hasPresence: Bool, objectTypeFirst: Bool) throws {
        for leaseMS in [nil, 1_000] as [Int?] {
            var processor = try Self.makeProcessor(hasPresence: hasPresence)
            let payload = try Self.devicePayload(leaseMS: leaseMS, ownerEpoch: leaseMS == nil ? nil : 1)
            let first = try Self.receiveOnBothRoutes(
                payload, objectTypeFirst: objectTypeFirst, into: &processor, nowMS: 100
            )
            #expect(first.0 == .accepted)
            #expect(first.1 == 1)
            #expect(processor.state.activeObjects == 1)

            let again = try Self.receiveOnBothRoutes(
                payload, objectTypeFirst: objectTypeFirst, into: &processor, nowMS: 200
            )
            #expect(again.0 == (hasPresence && leaseMS != nil ? .accepted : .rejected(.duplicate)))
            #expect(again.1 == 0)
            #expect(processor.state.activeObjects == 1)
        }
    }

    /// The runtime cannot recognise a repeat of an object without a slot, so it
    /// delivers each one. The second route must not add another delivery.
    @Test("a full table delivers an axoloty/1 Advertise on both routes once", arguments: [false, true], [false, true])
    func bothAdvertiseRoutesWithFullTable(hasPresence: Bool, objectTypeFirst: Bool) throws {
        var processor = try Self.makeProcessor(hasPresence: hasPresence)
        for index in 0..<4 {
            let object = "00000000-0000-4000-8000-00000000026\(index)"
            let payload = try Self.advertisePayload(objectID: object, leaseMS: 60_000, ownerEpoch: 1)
            #expect(try Self.advertise(payload, from: object, into: &processor, nowMS: 1).0 == .accepted)
        }
        let payload = try Self.devicePayload()
        for nowMS in [100, 200] as [UInt32] {
            let result = try Self.receiveOnBothRoutes(
                payload, objectTypeFirst: objectTypeFirst, into: &processor, nowMS: nowMS
            )
            #expect(result.0 == .accepted)
            #expect(result.1 == 1)
            #expect(processor.state.activeObjects == 4)
        }
    }

    @Test("a lease on both routes is renewed and announced again once", arguments: [false, true])
    func bothAdvertiseRoutesRenewLease(objectTypeFirst: Bool) throws {
        var processor = try Self.makePresenceProcessor()
        let payload = try Self.devicePayload()
        #expect(try Self.receiveOnBothRoutes(
            payload, objectTypeFirst: objectTypeFirst, into: &processor, nowMS: 100
        ).1 == 1)
        let generation = processor.state.generation
        #expect(try Self.receiveOnBothRoutes(
            payload, objectTypeFirst: objectTypeFirst, into: &processor, nowMS: 600
        ).0 == .accepted)
        #expect(processor.state.generation == generation)

        let restarted = try Self.receiveOnBothRoutes(
            Self.devicePayload(ownerEpoch: 2), objectTypeFirst: objectTypeFirst, into: &processor, nowMS: 1_200
        )
        #expect(restarted.0 == .accepted)
        #expect(restarted.1 == 1)
        #expect(processor.state.generation == generation &+ 1)

        // The core route alone keeps the lease.
        let alone = try Self.receive(
            Self.devicePayload(ownerEpoch: 2), filter: ":com.example.Device", into: &processor, nowMS: 2_000
        )
        #expect(alone.0 == .ignored)
        #expect(processor.expirePresence(nowMS: 2_199) == nil)
        #expect(processor.expirePresence(nowMS: 2_200) != nil)
    }

    @Test("a malformed object on the axoloty/1 object-type route is rejected", arguments: [false, true])
    func malformedObjectTypeRoute(hasPresence: Bool) throws {
        var processor = try Self.makeProcessor(hasPresence: hasPresence)
        let before = processor.state
        let payload = try Self.encodeCBOR { writer in
            let emptyMap: [UInt8] = [0xA0]
            try writer.beginObject()
            try emptyMap.withUnsafeBufferPointer { buffer throws in
                try writer.writeRawField("object", ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
            }
            try writer.endObject()
        }
        let result = try Self.receive(payload, filter: ":com.example.Device", into: &processor, nowMS: 1)
        #expect(result.0 == .rejected(.malformedPayload))
        #expect(result.1 == 0)
        #expect(processor.state == before)
    }

    /// The device smoke agent of `phynics/axoloty-embedded` sends only this route.
    @Test("a single colon is a core route, also with an object type", arguments: [false, true])
    func singleColonObjectType(hasPresence: Bool) throws {
        var processor = try Self.makeProcessor(hasPresence: hasPresence)
        let payload = try Self.devicePayload(leaseMS: nil, ownerEpoch: nil)
        let result = try Self.receive(payload, filter: "com.example.Device", into: &processor, nowMS: 1)
        #expect(result.0 == .accepted)
        #expect(result.1 == 1)
        #expect(processor.state.activeObjects == 1)
    }
}
