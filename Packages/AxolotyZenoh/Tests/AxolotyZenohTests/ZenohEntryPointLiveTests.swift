// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Foundation
import Testing

@testable import Axoloty
import AxolotyProtocol
@testable import AxolotyZenoh

/// Entry points in router mode, without a `zenohd` (#1282).
///
/// Multicast is off, so that hosts have only the links that the test gives them.
/// The façade holds four sessions, and each test uses at most that many.
extension ZenohPeerLiveIntegrationTests {
    @Test("clients with two entry points continue after the first one is lost")
    func clientsMoveToSecondEntryPoint() async throws {
        let (first, second) = (try freeEndpoint(), try freeEndpoint())
        let firstEntry = try entryPoint(listen: first)
        let secondEntry = try entryPoint(listen: second, connect: [first])
        let clients = try (0..<2).map { _ in try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [first, second])) }
        try await withStoppedBindings(clients + [secondEntry, firstEntry]) {
            try await firstEntry.start { _ in }
            try await secondEntry.start { _ in }
            let hosts = try await startHosts(clients)
            try await exchange(hosts, marker: 1)
            await firstEntry.stop()
            try await exchange(hosts, marker: 2)
        }
    }

    @Test("two clients that cannot reach each other exchange messages through an entry point")
    func entryPointForwardsBetweenClients() async throws {
        let endpoint = try freeEndpoint()
        let entry = try entryPoint(listen: endpoint)
        let clients = [
            try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint])),
            // Nothing listens on the first address of this client.
            try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [try freeEndpoint(), endpoint])),
        ]
        try await withStoppedBindings(clients + [entry]) {
            try await entry.start { _ in }
            try await exchange(try await startHosts(clients), marker: 1)
        }
    }

    @Test("two entry points join two groups of peers")
    func entryPointsJoinGroups() async throws {
        let (first, second) = (try freeEndpoint(), try freeEndpoint())
        let firstEntry = try entryPoint(listen: first)
        let secondEntry = try entryPoint(listen: second, connect: [first])
        let peers = try [first, second].map {
            try ZenohBinding(configuration: ZenohBindingConfiguration(mode: .peer, connectEndpoints: [$0], multicastScoutingEnabled: false))
        }
        try await withStoppedBindings(peers + [secondEntry, firstEntry]) {
            try await firstEntry.start { _ in }
            try await secondEntry.start { _ in }
            try await exchange(try await startHosts(peers), marker: 1)
        }
    }

    /// The runtime does not declare subscriptions again after a reconnect, so
    /// Zenoh must restore them each time (ADR 0022).
    @Test("subscriptions work after each of five entry point restarts")
    func subscriptionsSurviveRestarts() async throws {
        let endpoint = try freeEndpoint()
        let clients = try (0..<2).map { _ in try ZenohBinding(configuration: ZenohBindingConfiguration(connectEndpoints: [endpoint])) }
        var entry = try entryPoint(listen: endpoint)
        do {
            try await entry.start { _ in }
            let hosts = try await startHosts(clients)
            for marker in UInt8(1)...5 {
                await entry.stop()
                entry = try entryPoint(listen: endpoint)
                try await entry.start { _ in }
                try await exchange(hosts, marker: marker)
            }
        } catch {
            for binding in clients + [entry] { await binding.stop() }
            throw error
        }
        for binding in clients + [entry] { await binding.stop() }
    }

    private struct Host {
        let binding: ZenohBinding
        let route: String
        let recorder: LiveFrameRecorder
    }

    func freeEndpoint() throws -> String {
        "tcp/127.0.0.1:\(try ZenohLiveIntegrationTests().findUnusedLoopbackPort())"
    }

    func entryPoint(listen: String, connect: [String] = []) throws -> ZenohBinding {
        try ZenohBinding(configuration: ZenohBindingConfiguration(
            mode: .router, connectEndpoints: connect, listenEndpoints: [listen], multicastScoutingEnabled: false
        ))
    }

    /// Starts each binding with a subscription to a route of its own.
    private func startHosts(_ bindings: [ZenohBinding]) async throws -> [Host] {
        var hosts: [Host] = []
        for binding in bindings {
            let host = Host(
                binding: binding,
                route: "external/entry/\(UUID().uuidString.lowercased())",
                recorder: LiveFrameRecorder()
            )
            try await binding.start { frame in host.recorder.append(frame) }
            try await binding.perform(.externalRouteActivated(transition(host.route)))
            hosts.append(host)
        }
        return hosts
    }

    /// Requires that a new message goes from each of the two hosts to the other.
    private func exchange(_ hosts: [Host], marker: UInt8) async throws {
        for (sender, receiver) in [(hosts[0], hosts[1]), (hosts[1], hosts[0])] {
            try await publishUntil("message \(marker) to \(receiver.route)", receive: {
                receiver.recorder.contains(route: receiver.route, payload: [marker])
            }) {
                try await sender.binding.perform(
                    .publish(RuntimeOutboundMessage(route: receiver.route, payload: [marker]))
                )
            }
        }
    }
}
#endif
