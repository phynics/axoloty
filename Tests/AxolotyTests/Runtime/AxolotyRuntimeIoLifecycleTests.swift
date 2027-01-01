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

struct IoLifecycleReplay: Decodable {
    struct Frame: Decodable {
        let topic: String
        let payload: String
    }
    let advertisements: [Frame]
    let will: Frame
}

extension AxolotyRuntimeIoTests {
    @Test("a broker will releases source and actor associations before restart on host and static peers", LargeStack())
    func endpointWillReplay() async {
        do {
            let url = try #require(Bundle.module.url(forResource: "axoloty-io-lifecycle", withExtension: "json"))
            let replay = try JSONDecoder().decode(IoLifecycleReplay.self, from: Data(contentsOf: url))
            let host = AxolotyRuntime(
                definition: try RuntimeBuilder(sourceID: .zero, namespace: "host-io-wire").finish(),
                transport: TestTransport()
            )
            try await host.start()
            defer { await host.stop() }
            var peer = try StaticRuntimeESP32C6(registryID: ObjectID(uuid: .zero))
            let sourceID = "00000000-0000-4000-8000-0000000000b2"
            let actorID = "00000000-0000-4000-8000-0000000000b3"
            let localActor = "00000000-0000-4000-8000-0000000000b4"
            let localSource = "00000000-0000-4000-8000-0000000000b5"
            for (id, type) in [(localActor, "IoActor"), (localSource, "IoSource")] {
                let payload = Array(#"{"object":{"objectId":"\#(id)","coreType":"\#(type)","objectType":"coaty.\#(type)","name":"local"}}"#.utf8)
                #expect(await host.publish(.advertise(payload)) == .accepted)
                let sent = payload.withUnsafeBufferPointer { bytes in
                    peer.send(.advertise(sourceID: .zero, payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)))
                }
                #expect(sent == .accepted)
                peer.drain { _ in }
            }
            _ = await host.conformanceObservation()
            for frame in replay.advertisements {
                await deliver(frame, to: host, and: &peer)
            }
            #expect(peer.state.activeObjects == 5)
            for (source, actor) in [(sourceID, localActor), (localSource, actorID)] {
                await deliver(.init(
                    topic: "coaty/3/host-io-wire/ASC:test-context/\(localActor)",
                    payload: #"{"ioSourceId":"\#(source)","ioActorId":"\#(actor)","associatingRoute":"coaty/io-replay"}"#
                ), to: host, and: &peer)
            }
            #expect(peer.state.activeAssociations == 2)
            await deliver(replay.will, to: host, and: &peer)
            #expect(peer.state.activeObjects == 2)
            #expect(peer.state.activeAssociations == 0)
            for frame in replay.advertisements {
                await deliver(frame, to: host, and: &peer)
            }
            #expect(peer.state.activeObjects == 5)
            #expect(peer.state.activeAssociations == 0)
        } catch {
            Issue.record(error)
        }
    }

    private func deliver(
        _ frame: IoLifecycleReplay.Frame, to host: AxolotyRuntime, and peer: inout StaticRuntimeESP32C6
    ) async {
        let payload = Array(frame.payload.utf8)
        #expect(await host.receive(.profile(route: frame.topic, payload: payload, nowMS: 1)) == .accepted)
        let outcome = Array(frame.topic.utf8).withUnsafeBufferPointer { topic in
            payload.withUnsafeBufferPointer { bytes in
                peer.receive(
                    topic: ByteSlice(bytes: topic.baseAddress!, length: topic.count),
                    payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count),
                    nowMS: 1
                )
            }
        }
        #expect(outcome == .accepted)
        var actions: [OwnedProtocolAction] = []
        peer.drain { actions.append($0.owned()) }
        let observed = await host.conformanceObservation()
        #expect(observed.actions == actions)
        #expect(observed.state.activeObjectIDs.count == peer.state.activeObjects)
        #expect(observed.state.associationSourceIDs.count == peer.state.activeAssociations)
    }

    @Test("the source-only builder owns IO announcements but installs no will")
    func endpointWithoutIdentity() async {
        do {
            var builder = try RuntimeBuilder(sourceID: .zero, namespace: "io")
            let source = try builder.ioSource(metadata: runtimeIoSourceMetadata("00000000-0000-4000-8000-000000000001"), as: Bool.self)
            let transport = TestTransport()
            let host = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await host.start()
            let owner = CoatyRoute.uuidString(.zero)
            #expect(await transport.lastWills == [nil])
            #expect(await transport.firstSent()?.route == "coaty/3/io/ADV:IoSource/\(owner)")
            let id = CoatyRoute.uuidString(source.id.uuid)
            let route = "coaty/3/io/IOV/\(id)"
            let associate = #"{"ioSourceId":"\#(id)","ioActorId":"00000000-0000-4000-8000-000000000002","associatingRoute":"\#(route)"}"#
            #expect(await host.receive(.profile(
                route: "coaty/3/io/ASC:context/\(id)", payload: Array(associate.utf8), nowMS: 1
            )) == .accepted)
            #expect(try await host.io.publish(true, from: source) == .published)
            await host.stop()
            #expect(await transport.publications().map(\.route) == [
                "coaty/3/io/ADV:IoSource/\(owner)", route, "coaty/3/io/DAD/\(owner)"
            ])
        } catch {
            Issue.record(error)
        }
    }

    @Test("explicit IO withdrawal leaves the remaining endpoint and identity for graceful stop")
    func stopAfterEndpointWithdrawal() async {
        do {
            let identity = try RuntimeIdentity(id: .zero, name: "owner")
            var builder = try RuntimeBuilder(identity: identity, namespace: "io")
            let first = try builder.ioSource(
                metadata: runtimeIoSourceMetadata("00000000-0000-4000-8000-000000000001"), as: Bool.self
            )
            let second = try builder.ioSource(
                metadata: runtimeIoSourceMetadata("00000000-0000-4000-8000-000000000002"), as: Bool.self
            )
            let transport = TestTransport()
            let host = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await host.start()
            let withdrawal = try RuntimeLifecyclePayload.deadvertise(objectID: first.id)
            #expect(await host.publish(.deadvertise(withdrawal)) == .accepted)
            await host.stop()
            let sent = await transport.publications().filter { $0.route.contains("/DAD/") }
            let expected = try [
                withdrawal,
                RuntimeLifecyclePayload.deadvertise(objectID: second.id),
                RuntimeLifecyclePayload.deadvertise(identity)
            ]
            #expect(sent.map(\.payload) == expected)
        } catch {
            Issue.record(error)
        }
    }

    @Test("external association batches drain before the remaining shutdown withdrawals",
          arguments: [32, 64], [true, false])
    func fullActorWithdrawal(rows: Int, explicit: Bool) async {
        do {
            let identity = try RuntimeIdentity(id: .zero, name: "owner")
            var builder = try RuntimeBuilder(identity: identity, namespace: "io")
            let actorID = "00000000-0000-4000-8000-0000000000a1"
            let nextID = "00000000-0000-4000-8000-0000000000a2"
            let first = try builder.ioActor(metadata: runtimeIoActorMetadata(actorID), as: Bool.self) { _, _ in }
            let next = try builder.ioActor(metadata: runtimeIoActorMetadata(nextID), as: Bool.self) { _, _ in }
            let transport = TestTransport()
            let host = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await host.start()
            defer { await host.stop() }

            func associate(_ index: Int, with actor: String) async -> RuntimeReceipt {
                let source = String(format: "00000000-0000-4000-8000-%012d", index)
                let payload = """
                {"ioSourceId":"\(source)","ioActorId":"\(actor)","associatingRoute":"external/\(index)"}
                """
                return await host.receive(.profile(
                    route: "coaty/3/io/ASC:context/\(source)", payload: Array(payload.utf8), nowMS: 1
                ))
            }
            for index in 1...rows {
                try #require(await associate(index, with: actorID) == .accepted)
            }
            try await waitUntil("all external routes subscribed") {
                await transport.externalSubscriptions().count == rows
            }
            #expect(await host.conformanceObservation().state.associationSourceIDs.count == rows)
            let withdrawal = try RuntimeLifecyclePayload.deadvertise(objectID: first.id)
            if explicit {
                // Reuse the released slot before the pump can send any unsubscribe.
                await transport.blockNextPublication()
                defer { await transport.releasePublication() }
                try #require(await host.publish(.deadvertise(withdrawal)) == .accepted)
                #expect(await host.conformanceObservation().state.associationSourceIDs.isEmpty)
                try #require(await associate(rows + 1, with: nextID) == .accepted)
                if rows == 64 {
                    let before = await host.conformanceObservation().state
                    let second = try RuntimeLifecyclePayload.deadvertise(objectID: next.id)
                    #expect(await host.publish(.deadvertise(second)) == .rejected(.capacityExceeded))
                    let rejected = await host.conformanceObservation()
                    #expect(rejected.actions.isEmpty)
                    #expect(rejected.state == before)
                    #expect(await transport.externalUnsubscriptions().isEmpty)
                }
            }
            await host.stop()
            let routes = (1...(rows + (explicit ? 1 : 0))).map { "external/\($0)" }
            #expect(await transport.externalSubscriptions() == routes)
            #expect(await transport.externalUnsubscriptions() == routes)
            let sent = await transport.publications().filter { $0.route.contains("/DAD/") }
            let expected = try [
                withdrawal,
                RuntimeLifecyclePayload.deadvertise(objectID: next.id),
                RuntimeLifecyclePayload.deadvertise(identity)
            ]
            #expect(sent.map(\.payload) == expected)
            #expect(await host.conformanceObservation().state.associationSourceIDs.isEmpty)
        } catch {
            Issue.record(error)
        }
    }

    @Test("Soft recovery retires pending withdrawal effects and makes all release slots reusable")
    func recoverBlockedWithdrawal() async {
        do {
            let actorID = "00000000-0000-4000-8000-0000000000a1"
            var builder = try RuntimeBuilder(sourceID: .zero, namespace: "io")
            let actor = try builder.ioActor(metadata: runtimeIoActorMetadata(actorID), as: Bool.self) { _, _ in }
            let transport = TestTransport()
            let host = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await host.start()
            defer {
                await transport.releasePublication()
                await host.stop()
            }
            let withdrawal = try RuntimeLifecyclePayload.deadvertise(objectID: actor.id)
            for round in 1...2 {
                for index in 1...64 {
                    let source = String(format: "00000000-0000-4000-8000-%012d", index)
                    let payload = """
                    {"ioSourceId":"\(source)","ioActorId":"\(actorID)","associatingRoute":"external/\(index)"}
                    """
                    try #require(await host.receive(.profile(
                        route: "coaty/3/io/ASC:context/\(source)", payload: Array(payload.utf8), nowMS: 1
                    )) == .accepted)
                }
                try await waitUntil("all route references established") {
                    await transport.externalSubscriptions().count == 64 * round
                }
                if round == 1 { await transport.blockNextPublication() }
                try #require(await host.publish(.deadvertise(withdrawal)) == .accepted)
                if round == 1 {
                    try await waitUntil("withdrawal in flight") { await transport.waitingForPublication() }
                    await transport.reportFailure()
                    try await waitUntil("reset") { await host.state() == .reconnecting }
                    await transport.releasePublication()
                    await transport.recover()
                    try await waitUntil("soft recovery") { await host.state() == .running }
                }
            }
            await host.stop()
            let released = await transport.externalUnsubscriptions()
            let expected = (1...64).map { "external/\($0)" }
            #expect(released.sorted() == (expected + expected).sorted())
        } catch { Issue.record(error) }
    }

    @Test("source withdrawal charges only the local actor's external route to transport")
    func sourceWithdrawalWithOneLocalActor() async {
        do {
            var builder = try RuntimeBuilder(
                sourceID: .zero, namespace: "io", capacities: RuntimeCapacities(dispatch: 2)
            )
            // All 64 rows involve this local source. Only one needs a subscription.
            let source = "00000000-0000-4000-8000-0000000000b1"
            let local = "00000000-0000-4000-8000-0000000000a1"
            let endpoint = try builder.ioSource(metadata: runtimeIoSourceMetadata(source), as: Bool.self)
            _ = try builder.ioActor(metadata: runtimeIoActorMetadata(local), as: Bool.self) { _, _ in }
            let transport = TestTransport()
            let host = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await host.start()
            defer { await host.stop() }
            // The host takes 256 objects, but no more associations than one
            // withdrawal can release.
            for index in 1...65 {
                let actor = index == 64 ? local : String(format: "00000000-0000-4000-8000-%012d", index)
                let payload = """
                {"ioSourceId":"\(source)","ioActorId":"\(actor)","associatingRoute":"external/\(index)"}
                """
                try #require(await host.receive(.profile(
                    route: "coaty/3/io/ASC:context/\(source)", payload: Array(payload.utf8), nowMS: 2
                )) == (index <= 64 ? .accepted : .rejected(.capacityExceeded)))
            }
            #expect(await host.conformanceObservation().state.associationSourceIDs.count == 64)
            let withdrawal = try RuntimeLifecyclePayload.deadvertise(objectID: endpoint.id)
            #expect(await host.publish(.deadvertise(withdrawal)) == .accepted)
            let observation = await host.conformanceObservation()
            #expect(observation.state.associationSourceIDs.isEmpty)
            #expect(observation.actions.count == 2)
            await host.stop()
            #expect(await transport.externalSubscriptions() == ["external/64"])
            #expect(await transport.externalUnsubscriptions() == ["external/64"])
        } catch {
            Issue.record(error)
        }
    }

    @Test("lifecycle configuration rejects collisions and insufficient bounds before connecting")
    func invalidEndpointLifecycle() async {
        do {
            let id = "00000000-0000-4000-8000-000000000001"
            let endpoint = try #require(UUID16(parsing: id))
            for (owner, capacities, option) in [
                (endpoint, try RuntimeCapacities(), "identity"),
                (.zero, try RuntimeCapacities(protocolMaximumObjects: 1), "protocolMaximumObjects"),
                (.zero, try RuntimeCapacities(protocolMaximumPayloadBytes: 92), "lastWill")
            ] {
                var builder = try RuntimeBuilder(
                    identity: RuntimeIdentity(id: owner, name: "owner"), namespace: "io", capacities: capacities
                )
                _ = try builder.ioSource(metadata: runtimeIoSourceMetadata(id), as: Bool.self)
                let transport = TestTransport()
                let host = AxolotyRuntime(definition: try builder.finish(), transport: transport)
                do {
                    try await host.start()
                    Issue.record("invalid lifecycle configuration accepted")
                    await host.stop()
                } catch AxolotyError.invalidConfiguration(let rejected, _) {
                    #expect(rejected == option)
                }
                #expect(await transport.startCount() == 0)
                #expect(await host.state() == .initialized)
            }
        } catch {
            Issue.record(error)
        }
    }

    @Test("the complete will must fit before transport startup")
    func endpointWillCapacity() async {
        do {
            let identity = try RuntimeIdentity(id: .zero, name: "capacity")
            var builder = try RuntimeBuilder(identity: identity, namespace: "io")
            var ids = [CoatyRoute.uuidString(identity.id)]
            for index in 1...52 {
                let id = String(format: "00000000-0000-4000-8000-%012d", index)
                _ = try builder.ioSource(metadata: runtimeIoSourceMetadata(id), as: Bool.self)
                ids.append(id)
                guard index >= 51 else { continue }
                let transport = TestTransport()
                let host = AxolotyRuntime(definition: try builder.finish(), transport: transport)
                defer { await host.stop() }
                if index == 51 {
                    try await host.start()
                    let will = try #require(await transport.lastWills.first ?? nil)
                    let decoded = try JSONDecoder().decode([String: [String]].self, from: Data(will.payload))
                    #expect(decoded["objectIds"] == ids)
                } else {
                    do {
                        try await host.start()
                        Issue.record("oversized will accepted")
                    } catch AxolotyError.invalidConfiguration(let option, _) {
                        #expect(option == "lastWill")
                    }
                    #expect(await transport.startCount() == 0)
                    #expect(await transport.sentCount() == 0)
                    #expect(await host.state() == .initialized)
                }
            }
        } catch {
            Issue.record(error)
        }
    }
}
