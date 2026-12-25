// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Foundation
import Synchronization
import Testing

@testable import Axoloty
import AxolotyWire
@testable import AxolotyZenoh

/// Whole runtimes in peer mode that find each other by multicast (#1283).
extension ZenohPeerLiveIntegrationTests {
    @Test("four peers lose none of the messages that each sends once it has three links", arguments: 0..<10)
    func linkedPeersLoseNothing(round: Int) async throws {
        let namespace = uniqueNamespace()
        let telemetry = try RuntimeChannelContract(
            identifier: ThermometerSchema.telemetryChannel,
            object: ThermometerSchema.objectCodec,
            privateData: ThermometerSchema.integerCodec("preciseCounter")
        )
        var runtimes: [AxolotyRuntime] = []
        var streams: [RuntimeEventStream] = []
        for index in 0..<4 {
            var builder = try RuntimeBuilder(sourceID: hostID(index), namespace: namespace)
            streams.append(try builder.events(
                matching: .channel(identifier: ThermometerSchema.telemetryChannel), buffering: .fail(capacity: 16)
            ))
            runtimes.append(AxolotyRuntime(definition: try builder.finish(), transport: try ZenohBinding(configuration: ZenohBindingConfiguration(mode: .peer))))
        }
        // Zenoh also gives a peer its own messages.
        let everyone = Set(try (0..<4).map(hostID))
        try await withStoppedRuntimes(runtimes) {
            for runtime in runtimes { try await runtime.start() }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (index, runtime) in runtimes.enumerated() {
                    let publication = try telemetry.publication(record(index), privateData: index)
                    group.addTask {
                        for await count in await runtime.linkCounts() where count == 3 { break }
                        try await runtime.publish(publication)
                    }
                }
                try await group.waitForAll()
            }
            for (index, stream) in streams.enumerated() {
                let received = try await sources(of: stream, count: everyone.count)
                #expect(received == everyone, "round \(round): peer \(index) missed a message")
            }
        }
    }

    @Test("a peer that joins later sees all objects within two seconds of its links")
    func lateJoinerSeesObjects() async throws {
        let namespace = uniqueNamespace()
        let presence = try RuntimePresenceConfiguration()
        let owners = try (0..<3).map { index in
            AxolotyRuntime(
                definition: try RuntimeBuilder(
                    identity: try RuntimeIdentity(id: hostID(index), name: "owner-\(index)"),
                    namespace: namespace, presence: presence
                ).finish(),
                transport: try ZenohBinding(configuration: ZenohBindingConfiguration(mode: .peer))
            )
        }
        let joiner = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: hostID(3), namespace: namespace, presence: presence).finish(),
            transport: try ZenohBinding(configuration: ZenohBindingConfiguration(mode: .peer))
        )
        try await withStoppedRuntimes(owners + [joiner]) {
            for owner in owners { try await owner.start() }
            for owner in owners { try await waitForLinks(2, on: owner) }
            // The first announcements and their repetition are over.
            try await Task.sleep(for: .seconds(2))
            try await joiner.start()
            try await waitForLinks(3, on: joiner)
            try await eventually("the joiner to see three objects", within: .seconds(2)) {
                await joiner.diagnosticsSnapshot().activeObjects == 3
            }
        }
    }

    @Test("a peer that was alone receives with its new session")
    func newSessionReceives() async throws {
        let namespace = uniqueNamespace()
        let telemetry = try RuntimeChannelContract(
            identifier: ThermometerSchema.telemetryChannel,
            object: ThermometerSchema.objectCodec,
            privateData: ThermometerSchema.integerCodec("preciseCounter")
        )
        var builder = try RuntimeBuilder(sourceID: hostID(0), namespace: namespace)
        let stream = try builder.events(
            matching: .channel(identifier: ThermometerSchema.telemetryChannel), buffering: .fail(capacity: 16)
        )
        let alone = AxolotyRuntime(definition: try builder.finish(), transport: ZenohBinding(
            configuration: try ZenohBindingConfiguration(mode: .peer), session: ZenohFacadeSession(),
            aloneLimitNanoseconds: 2_000_000_000
        ))
        let later = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: hostID(1), namespace: namespace).finish(),
            transport: try ZenohBinding(configuration: ZenohBindingConfiguration(mode: .peer))
        )
        try await withStoppedRuntimes([alone, later]) {
            try await alone.start()
            try await eventually("a new session", within: .seconds(10)) {
                await alone.diagnosticsSnapshot().transportReconnects > 0
            }
            #expect(await alone.state() == .running)
            try await later.start()
            try await waitForLinks(1, on: later)
            try await later.publish(try telemetry.publication(record(1), privateData: 1))
            #expect(try await sources(of: stream, count: 1) == [try hostID(1)])
        }
    }

    @Test("an open Discover reaches a host that joins later, and each object arrives once")
    func openDiscoverReachesLateHost() async throws {
        let namespace = uniqueNamespace()
        let thermometers = try RuntimeObjectContract(
            objectType: ThermometerSchema.objectType, object: ThermometerSchema.objectCodec
        )
        let requester = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: hostID(0), namespace: namespace).finish(),
            transport: try ZenohBinding(configuration: ZenohBindingConfiguration(mode: .peer))
        )
        let providers = try (1...2).map { index in
            let object = try record(index)
            var builder = try RuntimeBuilder(sourceID: hostID(index), namespace: namespace)
            try builder.respondToDiscovery(of: thermometers) { _ in object }
            return AxolotyRuntime(definition: try builder.finish(), transport: try ZenohBinding(configuration: ZenohBindingConfiguration(mode: .peer)))
        }
        try await withStoppedRuntimes([requester] + providers) {
            try await providers[0].start()
            try await requester.start()
            try await waitForLinks(1, on: requester)
            async let replies = requester.collect(
                thermometers.discovery(), limit: 8, deadline: .now + .seconds(6)
            )
            try await Task.sleep(for: .seconds(2))
            try await providers[1].start()
            let hosts = try await replies.replies.map(\.context.sourceID)
            #expect(hosts.count == 2)
            #expect(Set(hosts) == [try hostID(1), try hostID(2)])
        }
    }

    func uniqueNamespace() -> String { "links-\(UUID().uuidString.lowercased())" }

    func hostID(_ index: Int) throws -> UUID16 {
        try #require(UUID16(parsing: "10000000-0000-4000-8000-00000000010\(index)"))
    }

    private func record(_ index: Int) throws -> ThermometerRecord {
        ThermometerRecord(
            objectID: try #require(UUID16(parsing: "20000000-0000-4000-8000-00000000010\(index)")),
            name: "peer-\(index)", calibrationOffset: index, note: nil, vendorZone: "links"
        )
    }

    func waitForLinks(_ count: Int, on runtime: AxolotyRuntime) async throws {
        try await eventually("\(count) links", within: .seconds(10)) {
            await runtime.diagnosticsSnapshot().linkCount ?? 0 >= count
        }
    }

    /// The senders of the next events, until `count` senders are known or five seconds have passed.
    private func sources(of stream: RuntimeEventStream, count: Int) async throws -> Set<UUID16> {
        let received = Mutex<Set<UUID16>>([])
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await event in stream {
                    let known = received.withLock { $0.insert(event.context.sourceID); return $0.count }
                    if known == count { return }
                }
            }
            group.addTask { try await Task.sleep(for: .seconds(5)) }
            try await group.next()
            group.cancelAll()
        }
        return received.withLock { $0 }
    }

    func eventually(
        _ description: String, within limit: Duration, _ condition: () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw ZenohLiveTestFailure.timeout(description)
    }

    func withStoppedRuntimes(
        _ runtimes: [AxolotyRuntime], operation: () async throws -> Void
    ) async throws {
        do {
            try await operation()
        } catch {
            for runtime in runtimes { await runtime.close() }
            throw error
        }
        for runtime in runtimes { await runtime.close() }
    }
}
#endif
