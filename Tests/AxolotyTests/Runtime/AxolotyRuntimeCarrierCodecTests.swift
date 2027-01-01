// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyTestSupport
@_spi(AxolotyRuntimeAdapter) import AxolotyWire
import Foundation
import Testing

extension AxolotyRuntimeTests {
    @Test("shared WireCodec workflow switches between coaty/3 JSON and axoloty/1 CBOR without envelope conversion", arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func sharedCodecCarrierProfileSwitch(profile: WireProfile) async throws {
        let bus = ProfiledRuntimeBus(profile: profile)
        let namespace = "profile-switch"
        let callerID = try #require(UUID16(parsing: "40000000-0000-4000-8000-000000000001"))
        let providerID = try #require(UUID16(parsing: "40000000-0000-4000-8000-000000000002"))
        let sensorID = try #require(UUID16(parsing: "40000000-0000-4000-8000-000000000010"))
        let correlationID = try #require(UUID16(parsing: "40000000-0000-4000-8000-000000000020"))
        let codec = WireCodec(profile: profile)

        var callerBuilder = try RuntimeBuilder(sourceID: callerID, namespace: namespace)
        let resolves = try callerBuilder.events(
            matching: .correlatedResponse(capability: .resolve, correlationID: correlationID),
            buffering: .fail(capacity: 2)
        )
        let caller = AxolotyRuntime(
            definition: try callerBuilder.finish(),
            transport: await bus.makeEndpoint(id: callerID)
        )

        var providerBuilder = try RuntimeBuilder(sourceID: providerID, namespace: namespace)
        _ = try providerBuilder.respond(to: .discover) { invocation in
            guard case let .deliver(delivery) = invocation.action else { return .noResponse }
            let wantsSensor = try delivery.payload.withUnsafeBufferPointer { buffer -> Bool in
                guard let base = buffer.baseAddress else { return false }
                let reader = codec.reader(bytes: base, length: buffer.count)
                let discover = try DiscoverWireData(from: reader)
                return discover.objectId?.asString() == "40000000-0000-4000-8000-000000000010"
            }
            guard wantsSensor else { return .noResponse }
            let object = try encodeObject(codec: codec, id: sensorID, count: Int((Int64(1) << 60) + 1))
            let resolve = try OwnedResolveWireData(codec: codec, object: object, relatedObjects: nil, privateData: nil)
            return .response(try encodeEvent(.resolve(resolve), codec: codec))
        }
        let provider = AxolotyRuntime(
            definition: try providerBuilder.finish(),
            transport: await bus.makeEndpoint(id: providerID)
        )

        try await caller.start()
        try await provider.start()
        defer {
            Task {
                await caller.close()
                await provider.close()
            }
        }

        let discover = try OwnedDiscoverWireData(
            codec: codec,
            externalId: nil,
            objectId: Array("40000000-0000-4000-8000-000000000010".utf8),
            objectTypes: nil,
            coreTypes: nil
        )
        let discoverPayload = try encodeEvent(.discover(discover), codec: codec)
        #expect(await caller.request(.discover(
            correlationID: correlationID,
            payload: discoverPayload,
            timeoutMS: 5_000
        )) == .accepted)

        var iterator = resolves.makeAsyncIterator()
        let event = try await nextValue(&iterator)
        #expect(event.context.sourceID == providerID)
        #expect(event.context.correlationID == correlationID)
        #expect(event.context.provenance == .transport)

        let objectBytes = try event.value.withUnsafeBufferPointer { buffer -> [UInt8] in
            let reader = codec.reader(bytes: buffer.baseAddress!, length: buffer.count)
            return try ResolveWireData(from: reader).object.ownedBytes()
        }
        let decoded = try objectBytes.withUnsafeBufferPointer { buffer -> (UUID16, Int, Bool) in
            let objReader = codec.reader(bytes: buffer.baseAddress!, length: buffer.count)
            try objReader.validate()
            let id = objReader.readUUID("objectId")!
            let count = objReader.readInt("count")!
            var sawNull = false
            try objReader.withObjectFields { field in
                if field.keyEquals("note"), field.kind == .null { sawNull = true }
            }
            return (id, count, sawNull)
        }
        #expect(decoded.0 == sensorID)
        #expect(decoded.1 == Int((Int64(1) << 60) + 1))
        #expect(decoded.2)
        #expect(await caller.cancel(correlationID: correlationID))
        await caller.close()
        await provider.close()
    }
}

private func encodeObject(codec: WireCodec, id: UUID16, count: Int) throws -> [UInt8] {
    var buffer = [UInt8](repeating: 0, count: WireBufferConfig.maxPayloadSize)
    let length = try buffer.withUnsafeMutableBufferPointer { ptr throws(WireEncodeError) -> Int in
        var writer = codec.writer(buffer: ptr.baseAddress!, capacity: ptr.count)
        try writer.beginObject()
        try writer.writeUUIDField("objectId", id)
        try writer.writeComma()
        try writer.writeIntField("count", count)
        try writer.writeComma()
        try writer.writeNullField("note")
        try writer.endObject()
        return writer.position
    }
    return Array(buffer.prefix(length))
}

private func encodeEvent(_ event: OwnedWireEvent, codec: WireCodec) throws -> [UInt8] {
    var buffer = [UInt8](repeating: 0, count: codec.maximumPayloadBytes)
    let length = try buffer.withUnsafeMutableBufferPointer { ptr throws(WireEncodeError) -> Int in
        var writer = codec.writer(buffer: ptr.baseAddress!, capacity: ptr.count)
        try event.encode(to: &writer)
        return writer.position
    }
    return Array(buffer.prefix(length))
}

private actor ProfiledRuntimeBus {
    private let profile: WireProfile
    private var endpoints: [UUID16: ProfiledBusEndpoint] = [:]

    init(profile: WireProfile) {
        self.profile = profile
    }

    func makeEndpoint(id: UUID16) -> ProfiledBusEndpoint {
        let endpoint = ProfiledBusEndpoint(id: id, wireProfile: profile, bus: self)
        endpoints[id] = endpoint
        return endpoint
    }

    func publish(_ message: RuntimeOutboundMessage, from sender: UUID16) async {
        for (id, endpoint) in endpoints where id != sender {
            await endpoint.deliver(route: message.route, payload: message.payload)
        }
    }
}

private actor ProfiledBusEndpoint: AxolotyRuntimeTransport {
    nonisolated let capabilities: RuntimeTransportCapabilities = [.profileInterest]
    nonisolated let wireProfile: WireProfile
    private let id: UUID16
    private let bus: ProfiledRuntimeBus
    private var receive: (@Sendable (RuntimeInboundFrame) -> Void)?
    private var activeNamespace: String?

    init(id: UUID16, wireProfile: WireProfile, bus: ProfiledRuntimeBus) {
        self.id = id
        self.wireProfile = wireProfile
        self.bus = bus
    }

    func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
        lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError) {
        _ = lastWill
        self.receive = receive
    }

    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async { _ = handler }

    func activateProfileInterest(namespace: String) async throws(AxolotyError) {
        activeNamespace = namespace
    }

    func deactivateProfileInterest(namespace: String) async throws(AxolotyError) {
        if activeNamespace == namespace { activeNamespace = nil }
    }

    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        if case let .publish(message) = effect {
            await bus.publish(message, from: id)
        }
    }

    func stop() async {
        receive = nil
        activeNamespace = nil
    }

    func deliver(route: String, payload: [UInt8]) {
        let prefix = wireProfile == .axoloty1CBOR ? "axoloty/1/" : "coaty/3/"
        guard let activeNamespace, route.hasPrefix("\(prefix)\(activeNamespace)/") else { return }
        receive?(.profile(route: route, payload: payload, nowMS: monotonicNowMS()))
    }
}
