// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
@_spi(AxolotyExperimental) @testable import AxolotyProtocol
import AxolotyWire

@Suite("Protocol payload reader")
struct ProtocolPayloadReaderTests {
    private static let object = #"{"objectId":"0affa11f-0000-4000-8000-000000000001"}"#
    private let reader = ProtocolPayloadReader(codec: WireCodec(profile: .coaty3JSON))

    // MARK: - Presence lease

    @Test("a presence lease must stay inside its bounds", arguments: [
        (1_000, 1, true),
        (3_600_000, 2_147_483_647, true),
        (999, 1, false),
        (3_600_001, 1, false),
        (1_000, 0, false),
        (1_000, 2_147_483_648, false)
    ])
    func presenceLeaseBounds(leaseMS: Int, ownerEpoch: Int, isValid: Bool) throws {
        let json = #"{"object":\#(Self.object),"leaseMs":\#(leaseMS),"ownerEpoch":\#(ownerEpoch)}"#
        switch try #require(try withBorrowedBytes(json) { reader.advertisedObject(in: $0)?.presence }) {
        case .success(let lease):
            #expect(isValid)
            #expect(lease?.leaseMS == UInt32(leaseMS))
            #expect(lease?.ownerEpoch == UInt32(ownerEpoch))
        case .rejected(let code):
            #expect(!isValid)
            #expect(code == .malformedPayload)
        }
    }

    @Test("a presence lease needs both of its fields or neither", arguments: [
        ("", true),
        (#","leaseMs":1000"#, false),
        (#","ownerEpoch":1"#, false)
    ])
    func presenceLeaseFields(fields: String, isValid: Bool) throws {
        let json = #"{"object":\#(Self.object)\#(fields)}"#
        switch try #require(try withBorrowedBytes(json) { reader.advertisedObject(in: $0)?.presence }) {
        case .success(let lease):
            #expect(isValid)
            #expect(lease?.leaseMS == nil)
        case .rejected(let code):
            #expect(!isValid)
            #expect(code == .malformedPayload)
        }
    }

    // MARK: - Advertised object

    @Test("an Advertise needs an object with an ID and without repeated keys", arguments: [
        #"{"object":{}}"#,
        #"{"object":{"objectId":"not-a-uuid"}}"#,
        #"{"object":{"objectId":1}}"#,
        #"{"object":{"objectId":"0affa11f-0000-4000-8000-000000000001","name":"a","name":"b"}}"#,
        #"{"object":[]}"#,
        #"{"other":{"objectId":"0affa11f-0000-4000-8000-000000000001"}}"#,
        #"{"object":\#(object),"leaseMs":"1000"}"#,
        #"{"object":\#(object)"#,
    ])
    func malformedAdvertise(json: String) throws {
        let isMalformed = try withBorrowedBytes(json) { reader.advertisedObject(in: $0) == nil }
        #expect(isMalformed)
    }

    @Test("one read returns the ID, the types and the role")
    func advertisedObjectFields() throws {
        let id = "0affa11f-0000-4000-8000-000000000001"
        let json = #"{"object":{"objectType":"com.example.A","name":"a","coreType":"IoActor","objectId":"\#(id)"}}"#
        try withBorrowedBytes(json) { payload in
            let object = try #require(reader.advertisedObject(in: payload))
            #expect(object.objectID == UUID16(parsing: id))
            #expect(object.coreType?.ownedBytes() == Array("IoActor".utf8))
            #expect(object.objectType?.ownedBytes() == Array("com.example.A".utf8))
            #expect(object.role == .ioActor)
        }
    }

    // MARK: - Object types

    @Test("a core object with its own object type has one filter", arguments: [
        "CoatyObject", "User", "Annotation", "Task", "IoSource", "IoActor",
        "IoNode", "IoContext", "Identity", "Log", "Location", "Snapshot"
    ])
    func canonicalObjectType(coreType: String) throws {
        let filters = try advertiseFilters(coreType: coreType, objectType: "coaty.\(coreType)")
        #expect(filters.primary == Array(coreType.utf8))
        #expect(filters.secondary == nil)
    }

    @Test("JSON escapes do not hide a canonical object type")
    func escapedCanonicalObjectType() throws {
        let filters = try advertiseFilters(coreType: #"Io\u0053ource"#, objectType: #"coaty.\u0049oSource"#)
        #expect(filters.primary == Array(#"Io\u0053ource"#.utf8))
        #expect(filters.secondary == nil)
    }

    @Test("any other object type has its own filter", arguments: [
        ("Task", "com.example.Task"),
        ("Task", "coaty.User"),
        ("Unknown", "coaty.Unknown")
    ])
    func otherObjectType(coreType: String, objectType: String) throws {
        let filters = try advertiseFilters(coreType: coreType, objectType: objectType)
        #expect(filters.primary == Array(coreType.utf8))
        #expect(filters.secondary == Array(objectType.utf8))
    }

    // MARK: - Filter limit

    @Test("a publication filter holds at most 128 bytes")
    func publicationFilterLimit() throws {
        let atLimit = String(repeating: "a", count: 128)
        let overLimit = String(repeating: "a", count: 129)
        #expect(try filterRejection(atLimit, eventType: .advertise) == nil)
        #expect(try filterRejection(atLimit, eventType: .channel) == nil)
        #expect(try filterRejection(overLimit, eventType: .advertise) == .capacityExceeded)
        #expect(try filterRejection(overLimit, eventType: .update) == .capacityExceeded)
        #expect(try filterRejection(overLimit, eventType: .channel) == .malformedFrame)
    }

    @Test("the filter limit counts decoded JSON bytes")
    func decodedPublicationFilterLimit() throws {
        let atLimit = #"\u0061"# + String(repeating: "a", count: 127)
        let overLimit = #"\u0061"# + String(repeating: "a", count: 128)
        #expect(try filterRejection(atLimit, eventType: .advertise, decodesJSON: true) == nil)
        #expect(try filterRejection(overLimit, eventType: .advertise, decodesJSON: true) == .capacityExceeded)
        #expect(try filterRejection(atLimit, eventType: .advertise) == .capacityExceeded)
    }

    @Test("a delivery key holds at most 128 filter bytes")
    func deliveryKeyLimit() throws {
        for (length, fits) in [(128, true), (129, false)] {
            try withBorrowedBytes(String(repeating: "a", count: length)) { filter in
                let advertiseFits = ProtocolPayloadReader.deliveryKeyFits(.advertiseFilter(filter))
                let channelFits = ProtocolPayloadReader.deliveryKeyFits(.channel(filter))
                #expect(advertiseFits == fits)
                #expect(channelFits == fits)
            }
        }
    }

    // MARK: - Helpers

    private func advertiseFilters(
        coreType: String, objectType: String
    ) throws -> (primary: [UInt8]?, secondary: [UInt8]?) {
        let json = #"{"object":{"objectId":"0affa11f-0000-4000-8000-000000000001","coreType":"\#(coreType)","objectType":"\#(objectType)"}}"#
        return try withBorrowedBytes(json) { payload in
            let filters = reader.outboundEventTypeFilters(
                for: .advertise(sourceID: .zero, payload: payload),
                advertised: reader.advertisedObject(in: payload)
            )
            return (filters.primary?.value.ownedBytes(), filters.secondary?.value.ownedBytes())
        }
    }

    private func filterRejection(
        _ filter: String, eventType: WireEventType, decodesJSON: Bool = false
    ) throws -> ProtocolError.Code? {
        try withBorrowedBytes(filter) { value in
            do throws(ProtocolRouteError) {
                _ = try reader.publicationFilterLength(value, kind: .direct, eventType: eventType, decodesJSON: decodesJSON)
                return nil
            } catch {
                return error.code
            }
        }
    }
}
