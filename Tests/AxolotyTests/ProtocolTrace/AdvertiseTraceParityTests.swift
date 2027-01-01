// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyObjectModel
import AxolotyProtocol
import AxolotyStaticRuntime
import AxolotyTestSupport
import AxolotyWire
import Foundation
import AxolotyStackTestSupport
import Testing
@testable import Axoloty

extension ProtocolTraceTests {
    private static let namespace = "wire-compat-v1"
    private static let local = "00000000-0000-4000-8000-000000000100"

    @Test("CoatyJS sequences 2 and 3 deliver once per pair, including a renamed repeat")
    func capturedPeerAdvertise() async {
        do {
            let records = try WireCaptureFixture.records(named: "coatyjs-2.4.0/coatyjs-advertise")
            let core = try #require(records.first { $0.sequence == 2 })
            let alternate = try #require(records.first { $0.sequence == 3 })
            let bytes = try #require(Data(base64Encoded: core.payload.bytes))
            #expect(core.payload.bytes == alternate.payload.bytes)
            let renamed = String(decoding: bytes, as: UTF8.self)
                .replacingOccurrences(of: "wire-fixture", with: "renamed")
            #expect(renamed.contains("renamed"))

            var builder = try RuntimeBuilder(sourceID: .zero, namespace: Self.namespace)
            let stream = try builder.events(
                matching: .advertise(objectType: "com.coaty.test.WireFixture"),
                buffering: .fail(capacity: 4)
            )
            let host = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())
            try await host.start()
            var runtime = try StaticRuntimeTiny(registryID: ObjectID(uuid: .zero))
            // The alternate topic cannot seed a record, even when it arrives first.
            await checkInbound(&runtime, host, alternate.mqtt.topic, Array(bytes), .ignored)
            #expect(runtime.state.activeObjects == 0)
            let payloads = [Array(bytes), Array(renamed.utf8)]
            for payload in payloads {
                await checkInbound(&runtime, host, core.mqtt.topic, payload, .accepted)
                let before = runtime.state
                await checkInbound(&runtime, host, alternate.mqtt.topic, payload, .ignored)
                #expect(runtime.state == before)
                #expect(runtime.state.activeObjects == 1)
            }
            await host.close()
            var events: [[UInt8]] = []
            for await event in stream { events.append(event.value) }
            #expect(events == payloads)
        } catch {
            Issue.record(error)
        }
    }

    @Test("Peer overflow leaves room for local ownership at every preset", LargeStack())
    func peerAdvertiseAtCapacity() async {
        do {
            var tiny = try StaticRuntimeTiny(registryID: ObjectID(uuid: .zero))
            await checkCapacity(&tiny)
            var device = try StaticRuntimeESP32C6(registryID: ObjectID(uuid: .zero))
            await checkCapacity(&device)
            var desktop = try StaticRuntimeHostTest(registryID: ObjectID(uuid: .zero))
            await checkCapacity(&desktop)
        } catch {
            Issue.record(error)
        }
    }

    private func checkCapacity<let capacity: Int>(_ runtime: inout StaticRuntime<capacity, 2048>) async {
        do {
            let source = try #require(UUID16(parsing: Self.local))
            let host = AxolotyRuntime(
                definition: try RuntimeBuilder(
                    sourceID: source, namespace: Self.namespace,
                    capacities: RuntimeCapacities(protocolMaximumObjects: capacity)
                ).finish(),
                transport: TestTransport()
            )
            try await host.start()
            defer { await host.stop() }
            let peer = "22222222-2222-4222-8222-222222222222"
            let route = "coaty/3/\(Self.namespace)/ADV:Identity/\(peer)"
            func payload(_ id: String) -> [UInt8] {
                Array(#"{"object":{"objectId":"\#(id)","coreType":"Identity","name":"peer"}}"#.utf8)
            }
            for index in 1...capacity {
                let id = String(format: "11111111-1111-4111-8111-%012d", index)
                await checkInbound(&runtime, host, route, payload(id), .accepted)
            }
            let full = await host.conformanceObservation().state
            #expect(full.activeObjectIDs.count == capacity)
            await checkInbound(&runtime, host, route, payload(peer), .accepted)
            #expect(await host.conformanceObservation().state.activeObjectIDs == full.activeObjectIDs)

            let local = payload(Self.local)
            #expect(await host.publish(.advertise(local)) == .accepted)
            let outcome = local.withUnsafeBufferPointer { buffer in
                runtime.send(.advertise(
                    sourceID: source, payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
                ), nowMS: 3)
            }
            #expect(outcome == .accepted)
            var actions: [OwnedProtocolAction] = []
            runtime.drain { actions.append($0.owned()) }
            let after = await host.conformanceObservation()
            #expect(actions == after.actions)
            #expect(after.state.activeObjectIDs == [source] + full.activeObjectIDs.dropFirst())
            let echo = "coaty/3/\(Self.namespace)/ADV:Identity/\(Self.local)"
            await checkInbound(&runtime, host, echo, local, .rejected(.duplicate))
            #expect(await host.conformanceObservation().state == after.state)
        } catch {
            Issue.record(error)
        }
    }

    private func checkInbound<let capacity: Int>(
        _ runtime: inout StaticRuntime<capacity, 2048>, _ host: AxolotyRuntime,
        _ route: String, _ payload: [UInt8], _ expected: ProtocolProcessOutcome
    ) async {
        let receipt = await host.receive(.profile(route: route, payload: payload, nowMS: 3))
        let outcome = Array(route.utf8).withUnsafeBufferPointer { topic in
            payload.withUnsafeBufferPointer { bytes in
                runtime.receive(
                    topic: ByteSlice(bytes: topic.baseAddress!, length: topic.count),
                    payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count),
                    nowMS: 3
                )
            }
        }
        #expect(outcome == expected)
        let observed = await host.conformanceObservation()
        var actions: [OwnedProtocolAction] = []
        runtime.drain { actions.append($0.owned()) }
        #expect(actions == observed.actions)
        switch expected {
        case .accepted:
            #expect(receipt == .accepted)
            #expect(actions.count == 1)
            guard case .deliver(let delivery) = actions.first else {
                Issue.record("Missing Advertise delivery")
                return
            }
            #expect(delivery.payload == payload)
        case .ignored:
            #expect(receipt == .ignored)
            #expect(actions.isEmpty)
        case .rejected(let code):
            #expect(receipt == .rejected(.protocol(code)))
            #expect(actions.isEmpty)
        }
        var state = ProtocolFixedStateSnapshot<capacity>()
        runtime.copyState(into: &state)
        let ids = (0..<state.activeObjectCount).compactMap { state.activeObjectIDs[$0] }
        #expect(observed.state.activeObjectIDs == ids)
        #expect(observed.state.generation == runtime.state.generation)
    }
}
