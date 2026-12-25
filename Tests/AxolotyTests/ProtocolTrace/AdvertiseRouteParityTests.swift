// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyObjectModel
import AxolotyProtocol
import AxolotyStaticRuntime
import AxolotyTestSupport
import AxolotyWire
import Testing
@testable import Axoloty

/// Calls of the static handler. Only the test below uses it.
nonisolated(unsafe) private var staticHandlerCalls = 0

/// Every `axoloty/1` sender, release 1.5.0 included, publishes an object with an
/// application type on `ADV:<coreType>` and then on `ADV::<objectType>`.
/// `hostAndStaticPublishIdenticalAdvertiseTopics` checks the topics.
extension PresenceTraceParityTests {
    private static let deviceType: StaticString = "com.example.Device"
    private static let deviceID = "00000000-0000-4000-8000-000000000721"

    @Test("an observer of one object type gets an axoloty/1 Advertise on both routes once")
    func objectTypeObserverGetsAdvertiseOnce() async throws {
        for hasPresence in [false, true] {
            for objectTypeFirst in [false, true] {
                for tableIsFull in [false, true] {
                    try await checkObserver(
                        hasPresence: hasPresence, objectTypeFirst: objectTypeFirst, tableIsFull: tableIsFull
                    )
                }
            }
        }
    }

    private func checkObserver(hasPresence: Bool, objectTypeFirst: Bool, tableIsFull: Bool) async throws {
        let capacities = try RuntimeCapacities(protocolMaximumObjects: 4)
        var builder = try hasPresence
            ? RuntimeBuilder(
                sourceID: .zero, namespace: "routes", capacities: capacities, presence: RuntimePresenceConfiguration()
            )
            : RuntimeBuilder(sourceID: .zero, namespace: "routes", capacities: capacities)
        let stream = try builder.events(
            matching: .advertise(objectType: "\(Self.deviceType)"), buffering: .fail(capacity: 8)
        )
        let host = AxolotyRuntime(
            definition: try builder.finish(),
            transport: TestTransport(wireProfile: .axoloty1CBOR),
            presence: RuntimePresenceEnvironment(clock: ParityClock().clock)
        )
        try await host.start()

        let definition = try StaticRuntimeDefinition<512>(
            registryID: ObjectID(uuid: .zero),
            wireCodec: WireCodec(profile: .axoloty1CBOR),
            presencePolicy: hasPresence ? .enabled : .disabled
        )
        var runtime = StaticRuntime<4, 512>(
            definition: definition, routeClassifier: ExactProtocolRouteClassifier(externalRoute: "")
        )
        staticHandlerCalls = 0
        _ = try runtime.register(
            selector: .advertise,
            key: ByteSlice(bytes: Self.deviceType.utf8Start, length: Self.deviceType.utf8CodeUnitCount),
            handler: ProtocolHandlerEntry(function: { _, _, _, _, _ in staticHandlerCalls += 1 }, context: 0)
        )

        if tableIsFull {
            for index in 0..<4 {
                let id = "00000000-0000-4000-8000-00000000073\(index)"
                let payload = try Self.leasedAdvertise(id, objectType: "coaty.CoatyObject")
                await checkReceive(&runtime, host, "ADV:CoatyObject/\(id)", payload, .accepted, actionCount: 1)
            }
        }

        let payload = try Self.leasedAdvertise(Self.deviceID, objectType: "\(Self.deviceType)")
        // Without a slot, the runtimes cannot recognise the repeat.
        let repeated: ProtocolProcessOutcome = tableIsFull || hasPresence ? .accepted : .rejected(.duplicate)
        for (core, actionCount) in [(ProtocolProcessOutcome.accepted, 1), (repeated, tableIsFull ? 1 : 0)] {
            for isObjectType in [objectTypeFirst, !objectTypeFirst] {
                if isObjectType {
                    await checkReceive(
                        &runtime, host, "ADV::\(Self.deviceType)/\(Self.deviceID)", payload, .ignored, actionCount: 0
                    )
                } else {
                    await checkReceive(
                        &runtime, host, "ADV:CoatyObject/\(Self.deviceID)", payload, core, actionCount: actionCount
                    )
                }
            }
        }

        await host.close()
        var events: [[UInt8]] = []
        for await event in stream { events.append(event.value) }
        #expect(events == Array(repeating: payload, count: tableIsFull ? 2 : 1))
        #expect(staticHandlerCalls == events.count)
    }

    /// Gives both receivers the same frame and compares outcome, actions and state.
    private func checkReceive(
        _ runtime: inout StaticRuntime<4, 512>, _ host: AxolotyRuntime,
        _ route: String, _ payload: [UInt8], _ expected: ProtocolProcessOutcome, actionCount: Int
    ) async {
        let route = "axoloty/1/routes/\(route)"
        let receipt = await host.receive(.profile(route: route, payload: payload, nowMS: 0))
        let outcome = Array(route.utf8).withUnsafeBufferPointer { topic in
            payload.withUnsafeBufferPointer { bytes in
                runtime.receive(
                    topic: ByteSlice(bytes: topic.baseAddress!, length: topic.count),
                    payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count),
                    nowMS: 0
                )
            }
        }
        #expect(outcome == expected)
        let expectedReceipt: RuntimeReceipt = switch expected {
        case .accepted: .accepted
        case .ignored: .ignored
        case .rejected(let code): .rejected(.protocol(code))
        }
        #expect(receipt == expectedReceipt)

        let observed = await host.conformanceObservation()
        var actions: [OwnedProtocolAction] = []
        runtime.drain { actions.append($0.owned()) }
        #expect(actions.count == actionCount)
        #expect(actions == observed.actions)
        var state = ProtocolFixedStateSnapshot<4>()
        runtime.copyState(into: &state)
        #expect(observed.state.activeObjectIDs == (0..<state.activeObjectCount).compactMap { state.activeObjectIDs[$0] })
        #expect(observed.state.generation == runtime.state.generation)
    }

    private static func leasedAdvertise(_ objectID: String, objectType: String) throws -> [UInt8] {
        let id = try #require(UUID16(parsing: objectID))
        let type = Array(objectType.utf8)
        var object = [UInt8](repeating: 0, count: 256)
        let length = try object.withUnsafeMutableBufferPointer { buffer throws(WireEncodeError) -> Int in
            var writer = WireCodec(profile: .axoloty1CBOR).writer(buffer: buffer.baseAddress!, capacity: buffer.count)
            try writer.beginObject()
            try writer.writeUUIDField("objectId", id)
            try writer.writeComma()
            try type.withUnsafeBufferPointer { bytes throws(WireEncodeError) in
                try writer.writeStringField("objectType", ByteSlice(bytes: bytes.baseAddress!, length: bytes.count))
            }
            try writer.writeComma()
            let coreType: StaticString = "CoatyObject"
            try writer.writeStringField(
                "coreType", ByteSlice(bytes: coreType.utf8Start, length: coreType.utf8CodeUnitCount)
            )
            try writer.endObject()
            return writer.position
        }
        return try RuntimeWirePayload.advertiseEnvelope(
            object: Array(object.prefix(length)), leaseMS: 45_000, ownerEpoch: 1, profile: .axoloty1CBOR
        )
    }
}
