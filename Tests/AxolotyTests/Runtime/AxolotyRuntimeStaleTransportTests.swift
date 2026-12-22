// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
@testable import Axoloty
import AxolotyObjectModel
import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire

extension AxolotyRuntimeTests {
    @Test("a stale transport frame reports its own diagnostic and does not touch the capacity signal")
    func staleTransportFrameReportsAccurateDiagnostic() async throws {
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: try RuntimeCapacities())
        let advertisements = try builder.events(matching: .family(.advertise))
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())
        defer { await runtime.stop() }
        try await runtime.start()
        var diagnostics = (await runtime.diagnostics()).makeAsyncIterator()

        let staleEpoch = await runtime.executor.transportEpoch
        await runtime.reconnect()
        try await waitUntil("runtime to finish reconnecting") {
            await runtime.state() == .running
        }
        let currentEpoch = await runtime.executor.transportEpoch
        #expect(currentEpoch != staleEpoch)

        // Which epoch's pump dequeues a frame during a reconnect is a race, so
        // hand each frame to the executor the way its pump would.
        await runtime.executor.receiveTransport(try Self.advertisement(nowMS: 1), epoch: staleEpoch)
        await runtime.executor.receiveTransport(try Self.advertisement(nowMS: 2), epoch: currentEpoch)

        var diagnostic = try await nextValue(&diagnostics, timeout: .seconds(5))
        while diagnostic.kind != .staleTransportFrame {
            diagnostic = try await nextValue(&diagnostics, timeout: .seconds(5))
        }
        // Only the frame of the current epoch reaches the application.
        var events = advertisements.makeAsyncIterator()
        #expect(try await nextValue(&events, timeout: .seconds(5)).context.receiptTimeMS == 2)
        let snapshot = await runtime.diagnosticsSnapshot()
        #expect(snapshot.ingressSaturation == 0)
        #expect(snapshot.dispatchSaturation == 0)
    }

    private static func advertisement(nowMS: UInt32) throws -> RuntimeIngress {
        let payload = #"{"object":{"objectId":"11111111-1111-4111-8111-111111111111","coreType":"CoatyObject","objectType":"com.coaty.test.StaleFixture","name":"stale-fixture"}}"#
        return try RuntimeIngress(
            .profile(
                route: "coaty/3/test/ADV:CoatyObject/33333333-3333-4333-8333-333333333333",
                payload: Array(payload.utf8),
                nowMS: nowMS
            ),
            budget: nil,
            maximumRouteBytes: 256
        )
    }
}
