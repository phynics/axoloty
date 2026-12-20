// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyObjectModel
import AxolotyProtocol
import AxolotyStaticRuntime
import AxolotyTestSupport
import AxolotyWire
import Testing
@testable import Axoloty

struct ProfileAdmissionParityTests {
    @Test(arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func inboundProfileAdmission(profile: WireProfile) async throws {
        let host = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: .zero, namespace: "admission").finish(),
            transport: TestTransport(wireProfile: profile)
        )
        try await host.start()
        defer { await host.stop() }
        var staticRuntime = try StaticRuntime<4, 512>(
            registryID: ObjectID(uuid: .zero), wireCodec: WireCodec(profile: profile)
        )
        let matching = profile == .coaty3JSON ? "coaty/3" : "axoloty/1"
        let foreign = profile == .coaty3JSON ? "axoloty/1" : "coaty/3"
        let source = "00000000-0000-4000-8000-000000000001"
        let sourceID = try #require(UUID16(parsing: source))
        let actor: StaticString = #"{"objectId":"00000000-0000-4000-8000-000000000002","coreType":"IoActor","objectType":"coaty.IoActor","name":"actor","valueType":"com.example.Bool"}"#
        let actorID = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000000002"))
        let object = try BoundedIoBytes<2048>(copying: ByteSlice(bytes: actor.utf8Start, length: actor.utf8CodeUnitCount))
        let advertisement = try runtimeAdvertisePayload(objectBytes: object, profile: profile)
        #expect(await host.publish(.advertise(advertisement)) == .accepted)
        let sent = advertisement.withUnsafeBufferPointer { bytes in
            staticRuntime.send(.advertise(sourceID: .zero, payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)))
        }
        #expect(sent == .accepted)
        staticRuntime.drain { _ in }
        let ioRoute = "coaty/3/admission/IOV/\(source)"
        let associate = try OwnedAssociateWireData(
            profile: profile, ioSourceId: sourceID, ioActorId: actorID,
            associatingRoute: Array(ioRoute.utf8), isExternalRoute: false, updateRate: nil
        )
        let associationRoute = "\(matching)/admission/ASC:context/\(source)"
        let association = try OwnedWireEvent.associate(associate).encodedBytes(capacity: 512)
        #expect(await host.receive(.profile(route: associationRoute, payload: association, nowMS: 1)) == .accepted)
        #expect(receive(&staticRuntime, route: associationRoute, payload: association) == .accepted)
        staticRuntime.drain { _ in }
        let hostBefore = await host.conformanceObservation().state
        let staticBefore = staticRuntime.state
        #expect(hostBefore.associationSourceIDs == [sourceID])
        #expect(staticBefore.activeAssociations == 1)

        let unmatched = "\(matching)/admission/IOV/00000000-0000-4000-8000-000000000003"
        let value: [UInt8] = profile == .coaty3JSON ? Array("true".utf8) : [0xf5]
        #expect(await host.receive(.profile(route: unmatched, payload: value, nowMS: 2)) == .ignored)
        #expect(receive(&staticRuntime, route: unmatched, payload: value) == .ignored)
        #expect(staticRuntime.state == staticBefore)
        #expect(staticRuntime.actionCount == 0)
        let ignored = await host.conformanceObservation()
        #expect(ignored.state == hostBefore)
        #expect(ignored.actions.isEmpty)

        let cases: [(route: String, payload: [UInt8], expected: ProtocolError.Code)] = [
            ("\(foreign)/admission/IOV/\(source)", [0], .malformedFrame),
            ("\(matching)/admission/IOV/\(source)", [], .malformedPayload),
            ("\(matching)/admission/DSC/\(source)/invalid", [0], .invalidCorrelation)
        ]
        for entry in cases {
            let hostResult = await host.receive(.profile(route: entry.route, payload: entry.payload, nowMS: 10))
            switch hostResult {
            case .rejected(.protocol(let code)), .rejected(.malformedFrame(let code)):
                #expect(code == entry.expected)
            case .rejected(.malformedPayload):
                #expect(entry.expected == .malformedPayload)
            default:
                Issue.record("Unexpected host admission: \(hostResult)")
            }

            let staticResult = receive(&staticRuntime, route: entry.route, payload: entry.payload)
            #expect(staticResult == .rejected(entry.expected))
            #expect(staticRuntime.state == staticBefore)
            staticRuntime.drain { _ in Issue.record("Rejected frame emitted a static action") }
            let hostAfter = await host.conformanceObservation()
            #expect(hostAfter.state == hostBefore)
            #expect(hostAfter.actions.isEmpty)
        }
    }

    private func receive(
        _ runtime: inout StaticRuntime<4, 512>, route: String, payload: [UInt8]
    ) -> ProtocolProcessOutcome {
        Array(route.utf8).withUnsafeBufferPointer { topic in
            payload.withUnsafeBufferPointer { body in
                let value = body.baseAddress.map { ByteSlice(bytes: $0, length: body.count) } ?? .empty
                return runtime.receive(
                    topic: ByteSlice(bytes: topic.baseAddress!, length: topic.count),
                    payload: value,
                    nowMS: 10
                )
            }
        }
    }
}
