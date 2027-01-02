// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyObjectModel
import AxolotyProtocol
import AxolotyStaticRuntime
import AxolotyTestSupport
import AxolotyWire
import AxolotyStackTestSupport
import Testing
@testable import Axoloty

struct RequestLedgerParityTests {
    @Test
    func querySurvivesCompleteAndExpiresOnBothRuntimes() async throws {
        let host = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: .zero, namespace: "ledger").finish(),
            transport: TestTransport()
        )
        try await host.start()
        defer { await host.stop() }
        var runtime = try StaticRuntime<4, 512>(registryID: ObjectID(uuid: .zero))
        let query = Array("{}".utf8)
        let now = UInt32.max - 10
        let timeout = UInt32(Int32.max)

        #expect(await host.request(.query(correlationID: .zero, payload: query, timeoutMS: timeout), nowMS: now) == .accepted)
        let staticSent = try query.withUnsafeBufferPointer { bytes in
            let operation = try ProtocolLocalOperation(
                capability: .query, sourceID: .zero, correlationID: .zero,
                payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count), requestTimeoutMS: timeout
            )
            return runtime.send(operation, nowMS: now)
        }
        #expect(staticSent == .accepted)
        runtime.drain { _ in }

        let peer = "00000000-0000-4000-8000-000000000001"
        let correlation = "00000000-0000-0000-0000-000000000000"
        let complete = "coaty/3/ledger/CPL/\(peer)/\(correlation)"
        let retrieve = "coaty/3/ledger/RTV/\(peer)/\(correlation)"
        let receivedAt = now &+ 1
        let completePayload = Array("{}".utf8)
        let retrievePayload = Array(#"{"objects":[]}"#.utf8)
        #expect(await host.receive(.profile(route: complete, payload: completePayload, nowMS: receivedAt))
            == .rejected(.protocol(.correlationMismatch)))
        #expect(receive(&runtime, route: complete, payload: completePayload, nowMS: receivedAt)
            == .rejected(.correlationMismatch))
        runtime.drain { _ in Issue.record("A Complete for Query emitted an action") }
        #expect(await host.receive(.profile(route: retrieve, payload: retrievePayload, nowMS: receivedAt)) == .accepted)
        #expect(receive(&runtime, route: retrieve, payload: retrievePayload, nowMS: receivedAt) == .accepted)
        runtime.drain { _ in }

        let hostBefore = await host.conformanceObservation().state
        let staticBefore = runtime.state
        #expect(hostBefore.pendingCorrelationIDs == [.zero])
        #expect(staticBefore.pendingCorrelations == 1)
        #expect(await host.expire(nowMS: now &+ timeout))
        let expired = runtime.expire(nowMS: now &+ timeout)
        #expect(expired)
        let hostAfter = await host.conformanceObservation().state
        #expect(hostAfter.pendingCorrelationIDs.isEmpty)
        #expect(runtime.state.pendingCorrelations == 0)
        #expect(hostAfter.generation == hostBefore.generation &+ 1)
        #expect(runtime.state.generation == staticBefore.generation &+ 1)
    }

    @Test(LargeStack())
    func fullLedgerFreesTheSameRequestsOnBothRuntimes() async throws {
        let transport = TestTransport()
        let host = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: .zero, namespace: "ledger").finish(), transport: transport
        )
        try await host.start()
        defer { await host.stop() }
        var runtime = try StaticRuntime<64, 512>(registryID: ObjectID(uuid: .zero))
        let peer = "00000000-0000-4000-8000-000000000001"
        let object = Array(#"{"object":{"coreType":"CoatyObject","objectType":"com.example.Thing"}}"#.utf8)
        var sent = 0

        // Two slots per Update, and every fifth request is a Query that expires unanswered.
        for number in 0..<60 {
            let nowMS = UInt32(10 + number)
            let isUpdate = !number.isMultiple(of: 5)
            let id = try #require(UUID16(parsing: "00000000-0000-4000-8000-0000000000\(10 + number)"))
            let payload = isUpdate ? object : Array("{}".utf8)
            let request: RuntimeRequest = isUpdate
                ? .update(correlationID: id, payload: payload, timeoutMS: 1_000)
                : .query(correlationID: id, payload: payload, timeoutMS: 20)
            let hostReceipt = await host.request(request, nowMS: nowMS)
            let staticOutcome = try payload.withUnsafeBufferPointer { bytes in
                runtime.send(try ProtocolLocalOperation(
                    capability: isUpdate ? .update : .query, sourceID: .zero, correlationID: id,
                    payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count),
                    requestTimeoutMS: isUpdate ? 1_000 : 20
                ), nowMS: nowMS)
            }
            try #require(hostReceipt == .accepted, "request \(number)")
            try #require(staticOutcome == .accepted, "request \(number)")
            runtime.drain { _ in }
            sent += isUpdate ? 2 : 1
            let expected = sent
            try await waitUntil("request \(number) sent") { await transport.sentCount() == expected }
            if isUpdate {
                let route = "coaty/3/ledger/CPL/\(peer)/80000000-0000-4000-8000-0000000000\(10 + number)"
                #expect(await host.receive(.profile(route: route, payload: Array("{}".utf8), nowMS: nowMS)) == .accepted)
                #expect(receive(&runtime, route: route, payload: Array("{}".utf8), nowMS: nowMS) == .accepted)
                runtime.drain { _ in }
            }
            let hostState = await host.conformanceObservation().state
            var staticState = ProtocolFixedStateSnapshot<64>()
            runtime.copyState(into: &staticState)
            #expect(hostState.pendingCorrelationIDs == (0..<staticState.pendingCorrelationCount).compactMap {
                staticState.pendingCorrelationIDs[$0]
            })
            #expect(hostState.generation == runtime.state.generation)
        }
    }

    private func receive<let slots: Int>(
        _ runtime: inout StaticRuntime<slots, 512>, route: String, payload: [UInt8], nowMS: UInt32
    ) -> ProtocolProcessOutcome {
        Array(route.utf8).withUnsafeBufferPointer { topic in
            payload.withUnsafeBufferPointer { body in
                runtime.receive(
                    topic: ByteSlice(bytes: topic.baseAddress!, length: topic.count),
                    payload: ByteSlice(bytes: body.baseAddress!, length: body.count),
                    nowMS: nowMS
                )
            }
        }
    }
}
