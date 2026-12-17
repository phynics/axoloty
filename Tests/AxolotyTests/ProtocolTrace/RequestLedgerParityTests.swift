// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyObjectModel
import AxolotyProtocol
import AxolotyStaticRuntime
import AxolotyTestSupport
import AxolotyWire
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

    private func receive(
        _ runtime: inout StaticRuntime<4, 512>, route: String, payload: [UInt8], nowMS: UInt32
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
