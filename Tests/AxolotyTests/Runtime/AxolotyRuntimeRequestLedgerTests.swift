// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire
import Testing
@testable import Axoloty

private func correlation(_ number: Int) -> String {
    "00000000-0000-4000-8000-000000000\(100 + number)"
}

private func returnFrame(_ number: Int) -> RuntimeInboundFrame {
    .profile(
        route: "coaty/3/ledger/RTN/00000000-0000-4000-8000-00000000000a/\(correlation(number))",
        payload: Array(#"{"result":1}"#.utf8), nowMS: 2
    )
}

extension AxolotyRuntimeTests {
    @Test("More answered Calls than request slots are all admitted")
    func answeredCallsDoNotExhaustRequests() async throws {
        let (runtime, transport) = try await startedLedgerRuntime()
        for number in 0..<150 {
            try #require(await runtime.request(call(number), nowMS: 1) == .accepted, "Call \(number)")
            try #require(await runtime.receive(returnFrame(number)) == .accepted)
            try await waitUntil("Call \(number) sent") { await transport.sentCount() == number + 1 }
        }
        #expect(await runtime.receive(returnFrame(0)) == .rejected(.protocol(.correlationMismatch)))
        #expect(await runtime.receive(returnFrame(149)) == .accepted)
        let freed = try #require(UUID16(parsing: correlation(0)))
        #expect(await runtime.cancel(correlationID: freed) == false)

        await runtime.stop()
        let diagnostics = await runtime.diagnosticsSnapshot()
        #expect(diagnostics.expiredRequests == 0)
        // Only the requests that still held a slot are cancelled.
        #expect(diagnostics.cancelledRequests == 64)
    }

    @Test("Admission reports the requests whose deadline had passed as expired")
    func admissionReportsPassedDeadlines() async throws {
        let (runtime, transport) = try await startedLedgerRuntime()
        for number in 0..<64 {
            let timeoutMS: UInt32 = number < 3 ? 100 : 1_000
            try #require(await runtime.request(call(number, timeoutMS: timeoutMS), nowMS: 1) == .accepted)
            try await waitUntil("Call \(number) sent") { await transport.sentCount() == number + 1 }
        }
        #expect(await runtime.request(call(64), nowMS: 100) == .rejected(.capacityExceeded))
        #expect(await runtime.diagnosticsSnapshot().expiredRequests == 0)
        #expect(await runtime.request(call(65), nowMS: 101) == .accepted)
        let diagnostics = await runtime.diagnosticsSnapshot()
        #expect(diagnostics.expiredRequests == 3)
        #expect(diagnostics.pendingRequests == 62)
        await runtime.stop()
    }

    private func call(_ number: Int, timeoutMS: UInt32 = 60_000) -> RuntimeRequest {
        .call(
            correlationID: UUID16(parsing: correlation(number)) ?? .zero, operation: "read",
            payload: Array("{}".utf8), timeoutMS: timeoutMS
        )
    }

    private func startedLedgerRuntime() async throws -> (AxolotyRuntime, TestTransport) {
        let transport = TestTransport()
        let runtime = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: .zero, namespace: "ledger").finish(), transport: transport
        )
        try await runtime.start()
        return (runtime, transport)
    }
}
