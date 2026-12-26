// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Testing

@testable import Axoloty
import AxolotyProtocol
import AxolotyWire
@testable import AxolotyZenoh

/// Hosts whose session ends without a Deadvertise, in each mode (#1284).
///
/// The leases last 45 seconds, so only the liveliness token can end the presence
/// within the time that the tests allow.
extension ZenohPeerLiveIntegrationTests {
    enum LostHost: CaseIterable {
        case peer, client, entryPoint
    }

    @Test("a host that is gone loses its presence after about three seconds", arguments: LostHost.allCases)
    func lostHost(_ kind: LostHost) async throws {
        var entries: [ZenohBinding] = []
        let ownerBinding: ZenohBinding
        let observerBinding: ZenohBinding
        switch kind {
        case .peer:
            ownerBinding = try ZenohBinding(configuration: ZenohBindingConfiguration(mode: .peer))
            observerBinding = try ZenohBinding(configuration: ZenohBindingConfiguration(mode: .peer))
        case .client:
            let endpoint = try freeEndpoint()
            entries = [try entryPoint(listen: endpoint)]
            ownerBinding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint]))
            observerBinding = try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint]))
        case .entryPoint:
            let endpoint = try freeEndpoint()
            ownerBinding = try entryPoint(listen: endpoint)
            observerBinding = try ZenohBinding(configuration: ZenohBindingConfiguration(
                mode: .peer, connectEndpoints: [endpoint], multicastScoutingEnabled: false
            ))
        }
        try await withStoppedBindings(entries) {
            for entry in entries { try await entry.start { _ in } }
            let namespace = uniqueNamespace()
            let owner = try presenceRuntime(0, namespace: namespace, transport: ownerBinding)
            let observer = try presenceRuntime(1, namespace: namespace, transport: observerBinding)
            try await withStoppedRuntimes([observer, owner]) {
                try await owner.start()
                try await observer.start()
                try await eventually("the observer to see the owner", within: .seconds(10)) {
                    await observer.diagnosticsSnapshot().activeObjects == 1
                }
                var expiries = await observer.presenceExpiries().makeAsyncIterator()
                let stopped = ContinuousClock.now
                await ownerBinding.stop()
                try await eventually("the observer to miss the owner", within: .seconds(6)) {
                    await observer.diagnosticsSnapshot().activeObjects == 0
                }
                let elapsed = ContinuousClock.now - stopped
                print("lost \(kind): \(elapsed)")
                #expect(elapsed >= .milliseconds(2_400))
                let expiry = try #require(await expiries.next())
                #expect(expiry.sourceID == (try hostID(0)))
                #expect(await observer.state() == .running)
            }
        }
    }

    @Test("a client that moves to another entry point keeps its presence")
    func movingClient() async throws {
        let (first, second) = (try freeEndpoint(), try freeEndpoint())
        let firstEntry = try entryPoint(listen: first)
        let secondEntry = try entryPoint(listen: second, connect: [first])
        try await withStoppedBindings([secondEntry, firstEntry]) {
            try await firstEntry.start { _ in }
            try await secondEntry.start { _ in }
            let namespace = uniqueNamespace()
            let owner = try presenceRuntime(
                0, namespace: namespace, transport: try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [first, second]))
            )
            let observer = try presenceRuntime(1, namespace: namespace, transport: try ZenohBinding(configuration: ZenohBindingConfiguration(
                mode: .peer, connectEndpoints: [second], multicastScoutingEnabled: false
            )))
            try await withStoppedRuntimes([observer, owner]) {
                try await owner.start()
                try await observer.start()
                try await eventually("the observer to see the owner", within: .seconds(10)) {
                    await observer.diagnosticsSnapshot().activeObjects == 1
                }
                let generation = await observer.diagnosticsSnapshot().presenceGeneration
                await firstEntry.stop()
                try await Task.sleep(for: .seconds(6))
                let snapshot = await observer.diagnosticsSnapshot()
                #expect(snapshot.activeObjects == 1)
                #expect(snapshot.presenceGeneration == generation)
            }
        }
    }

    @Test("a peer without a token loses its presence when its lease ends")
    func hostWithoutToken() async throws {
        let namespace = uniqueNamespace()
        let ownerBinding = try ZenohBinding(configuration: ZenohBindingConfiguration(mode: .peer))
        let owner = try presenceRuntime(
            0, namespace: namespace, transport: TokenlessTransport(ownerBinding), leaseMS: 5_000
        )
        let observer = try presenceRuntime(1, namespace: namespace, transport: try ZenohBinding(configuration: ZenohBindingConfiguration(mode: .peer)))
        try await withStoppedRuntimes([observer, owner]) {
            try await owner.start()
            try await observer.start()
            try await eventually("the observer to see the owner", within: .seconds(10)) {
                await observer.diagnosticsSnapshot().activeObjects == 1
            }
            // Some refreshes show that the lease works while the host is alive.
            try await Task.sleep(for: .seconds(6))
            #expect(await observer.diagnosticsSnapshot().activeObjects == 1)
            let stopped = ContinuousClock.now
            await ownerBinding.stop()
            try await eventually("the lease to end", within: .seconds(7)) {
                await observer.diagnosticsSnapshot().activeObjects == 0
            }
            let elapsed = ContinuousClock.now - stopped
            print("lost without a token: \(elapsed)")
            // The host refreshes its lease each 1.1 seconds.
            #expect(elapsed >= .milliseconds(3_500))
        }
    }

    private func presenceRuntime(
        _ index: Int, namespace: String, transport: any AxolotyRuntimeTransport, leaseMS: UInt32 = 45_000
    ) throws -> AxolotyRuntime {
        let presence = try RuntimePresenceConfiguration(leaseMS: leaseMS)
        // Only the owner has an identity, so the observer tracks one object.
        let builder = index == 0
            ? try RuntimeBuilder(
                identity: try RuntimeIdentity(id: try hostID(index), name: "owner"),
                namespace: namespace, presence: presence
            )
            : try RuntimeBuilder(sourceID: try hostID(index), namespace: namespace, presence: presence)
        return AxolotyRuntime(definition: try builder.finish(), transport: transport)
    }
}

/// A Zenoh host that declares no token, like firmware or an earlier release.
private final class TokenlessTransport: AxolotyRuntimeTransport {
    private let binding: ZenohBinding

    init(_ binding: ZenohBinding) { self.binding = binding }

    var capabilities: RuntimeTransportCapabilities { binding.capabilities }
    var wireProfile: WireProfile { binding.wireProfile }
    var maximumPayloadBytes: Int { binding.maximumPayloadBytes }

    func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void, lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError) {
        try await binding.start(receive: receive, lastWill: lastWill)
    }

    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async {
        await binding.setFailureHandler(handler)
    }

    func activateProfileInterest(namespace: String) async throws(AxolotyError) {
        try await binding.activateProfileInterest(namespace: namespace)
    }

    func deactivateProfileInterest(namespace: String) async throws(AxolotyError) {
        try await binding.deactivateProfileInterest(namespace: namespace)
    }

    func classifyRoute(_ route: ByteSlice) -> ProtocolRouteClassification { binding.classifyRoute(route) }
    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) { try await binding.perform(effect) }
    func stop() async { await binding.stop() }
}
#endif
