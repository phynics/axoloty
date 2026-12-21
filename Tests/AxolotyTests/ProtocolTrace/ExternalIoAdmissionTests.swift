// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyObjectModel
import AxolotyProtocol
import AxolotyStaticRuntime
import AxolotyWire
import Testing
@testable import Axoloty

@StaticIoActor(Bool.self)
private enum AdmissionActor {
    static func receive(context: UInt32, value: borrowing Bool, delivery: borrowing IoDeliveryContext) {}
}

extension ProtocolTraceTests {
    @Test("Host and static external IO enforce the topic budget and IoValue capability",
          arguments: [(0, true), (1, true), (0, false)])
    func externalIoTopicBudget(bytesOverBudget: Int, ioValueEnabled: Bool) async {
        do {
            let literal: StaticString = "external/00000000-0000-4000-8000-000000000001/00000000-0000-4000-8000-000000000002/café"
            let route = String(describing: literal)
            let budget = route.utf8.count - bytesOverBudget
            let actor: StaticString = #"{"objectId":"00000000-0000-4000-8000-000000000002","objectType":"coaty.IoActor","name":"actor","coreType":"IoActor","valueType":"com.example.Bool"}"#
            let metadata = ByteSlice(bytes: actor.utf8Start, length: actor.utf8CodeUnitCount)
            let capabilities: ProtocolCapabilities = ioValueEnabled
                ? .coatyCore3
                : ProtocolCapabilities(.advertise, .associate, .deadvertise)
            var builder = try RuntimeBuilder(
                sourceID: .zero, namespace: "admission",
                capacities: RuntimeCapacities(protocolMaximumTopicBytes: budget, protocolCapabilities: capabilities)
            )
            let handle = try builder.ioActor(metadata: Object(decoding: metadata), as: Bool.self) { _, _ in }
            let host = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())
            var runtime = StaticRuntime<4, 512>(
                definition: try StaticRuntimeDefinition(registryID: ObjectID(uuid: .zero), capabilities: capabilities),
                routeClassifier: ExactProtocolRouteClassifier(externalRoute: literal)
            )
            _ = try runtime.registerIoActor(
                metadata: Object(decoding: metadata), handler: StaticIoHandler(AdmissionActor.self, context: 1)
            )
            runtime.drain { _ in }
            let source = "00000000-0000-4000-8000-000000000001"
            let associationRoute: StaticString = "coaty/3/admission/ASC:context/00000000-0000-4000-8000-000000000001"
            let association = try OwnedAssociateWireData(
                profile: .coaty3JSON, ioSourceId: #require(UUID16(parsing: source)), ioActorId: handle.id.uuid,
                associatingRoute: Array(route.utf8), isExternalRoute: true, updateRate: nil
            )
            let payload = try OwnedWireEvent.associate(association).encodedBytes(capacity: 512)
            try await host.start()
            let profile = RuntimeInboundFrame.profile(route: String(describing: associationRoute), payload: payload, nowMS: 1)
            #expect(await host.receive(profile) == .accepted)
            let established = payload.withUnsafeBufferPointer { bytes in
                runtime.receive(
                    topic: ByteSlice(bytes: associationRoute.utf8Start, length: associationRoute.utf8CodeUnitCount),
                    payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count),
                    nowMS: 1
                )
            }
            #expect(established == .accepted)
            runtime.drain { _ in }
            let hostBefore = await host.conformanceObservation().state
            let staticBefore = runtime.state

            let receipt = await host.receive(.externalIo(route: route, payload: Array("true".utf8), nowMS: 2))
            let outcome = runtime.receive(
                externalRoute: ByteSlice(bytes: literal.utf8Start, length: literal.utf8CodeUnitCount),
                payload: ByteSlice(bytes: "true", length: 4),
                nowMS: 2, maximumTopicLength: budget
            )
            let hostAfter = await host.conformanceObservation()
            await host.close()
            var rejections: [RuntimeRejection] = []
            for await case .transition(.rejected(let reason)) in await host.events() {
                rejections.append(reason)
            }
            var capacityDiagnostics = 0
            for await diagnostic in await host.diagnostics() where diagnostic.kind == .capacityExceeded {
                capacityDiagnostics += 1
            }
            if ioValueEnabled && bytesOverBudget == 0 {
                #expect(receipt == .accepted)
                #expect(outcome == .accepted)
                #expect(hostAfter.actions.count == 1)
                #expect(runtime.actionCount == 1)
                #expect(rejections.isEmpty)
                #expect(capacityDiagnostics == 0)
            } else {
                let code: ProtocolError.Code = ioValueEnabled ? .capacityExceeded : .unsupportedCapability
                let rejection: RuntimeRejection = ioValueEnabled ? .capacityExceeded : .protocol(code)
                #expect(receipt == .rejected(rejection))
                #expect(outcome == .rejected(code))
                #expect(hostAfter.state == hostBefore)
                #expect(runtime.state == staticBefore)
                #expect(hostAfter.actions.isEmpty)
                #expect(runtime.actionCount == 0)
                #expect(rejections == [rejection])
                #expect(capacityDiagnostics == (ioValueEnabled ? 1 : 0))
            }
        } catch {
            Issue.record(error)
        }
    }
}
