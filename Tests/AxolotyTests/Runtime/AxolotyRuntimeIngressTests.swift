// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
@testable import Axoloty
import AxolotyObjectModel
import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire

private func peerChannel(nowMS: UInt32) -> RuntimeInboundFrame {
    .profile(
        route: "coaty/3/test/CHN:probe/00000000-0000-4000-8000-000000000901",
        payload: Array(#"{"privateData":{}}"#.utf8),
        nowMS: nowMS
    )
}

extension AxolotyRuntimeTests {
    @Test("a full outbound queue does not refuse inbound deliveries")
    func inboundDeliverySurvivesFullOutboundQueue() async throws {
        let builder = try RuntimeBuilder(
            sourceID: .zero, namespace: "test", capacities: try RuntimeCapacities(dispatch: 1)
        )
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        await transport.blockNextPublication()
        #expect(await runtime.publish(.channel(
            identifier: "blocked", payload: Array(#"{"privateData":{}}"#.utf8)
        )) == .accepted)
        try await waitUntil("blocked publication") { await transport.waitingForPublication() }

        #expect(await runtime.receive(peerChannel(nowMS: 1)) == .accepted)

        await transport.releasePublication()
        await runtime.stop()
    }

    @Test("an inbound Associate refused by the full outbound queue reports an admission diagnostic")
    func refusedInboundAssociateReportsAdmission() async throws {
        var builder = try RuntimeBuilder(
            sourceID: .zero, namespace: "test", capacities: try RuntimeCapacities(dispatch: 1)
        )
        let metadata: StaticString = """
        {"objectId":"00000000-0000-4000-8000-000000000812","objectType":"coaty.IoActor","name":"actor","coreType":"IoActor","valueType":"com.example.Bool"}
        """
        let actor = try builder.ioActor(metadata: Object<IoActorMetadata>(decoding: ByteSlice(
            bytes: metadata.utf8Start, length: metadata.utf8CodeUnitCount
        )), as: Bool.self) { _, _ in }
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        var diagnostics = await runtime.diagnostics().makeAsyncIterator()
        await transport.blockNextPublication()
        #expect(await runtime.publish(.channel(
            identifier: "blocked", payload: Array(#"{"privateData":{}}"#.utf8)
        )) == .accepted)
        try await waitUntil("blocked publication") { await transport.waitingForPublication() }

        let source = "00000000-0000-4000-8000-000000000811"
        await transport.deliver(.profile(
            route: "coaty/3/test/ASC:context/\(source)",
            payload: Array(#"{"ioSourceId":"\#(source)","ioActorId":"00000000-0000-4000-8000-000000000812","associatingRoute":"external/route"}"#.utf8),
            nowMS: 1
        ))

        var diagnostic = try await nextValue(&diagnostics)
        while diagnostic.kind != .capacityExceeded { diagnostic = try await nextValue(&diagnostics) }
        #expect(diagnostic.observation == .admission(RuntimeAdmissionObservation(
            resource: .dispatch, outcome: .rejected, capacity: 1
        )))
        #expect(await runtime.diagnosticsSnapshot().dispatchSaturation == 1)
        #expect(try await runtime.io.state(of: actor).associationCount == 0)

        await transport.releasePublication()
        await runtime.stop()
    }
}
