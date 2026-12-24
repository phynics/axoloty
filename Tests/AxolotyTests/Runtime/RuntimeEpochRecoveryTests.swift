// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
@testable import Axoloty
import AxolotyObjectModel
import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire

private actor TimerGate {
    private var waiter: CheckedContinuation<Void, Never>?
    var waiting: Bool { waiter != nil }
    func wait() async { await withCheckedContinuation { waiter = $0 } }
    func release() {
        waiter?.resume()
        waiter = nil
    }
}

extension AxolotyRuntimeTests {
    @Test("Failed recovery disarms ingress until a successful retry", arguments: [false, true])
    func retentionFailedRecovery(soft: Bool) async {
        let transport = TestTransport()
        do {
            let identity = try RuntimeIdentity(id: .zero, name: "recovering")
            var builder = try RuntimeBuilder(
                identity: identity, namespace: "test", capacities: runtimeRetentionTrial(frames: 1)
            )
            let stream = try builder.events(matching: .channel(identifier: "probe"))
            let gate = TimerGate()
            _ = try builder.respond(to: .call(operation: "device.read")) { _ in
                await gate.wait()
                return .noResponse
            }
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            defer {
                await gate.release()
                await runtime.close()
            }
            try await runtime.start()

            // A running handler holds the only ingress reservation across recovery.
            let frame = RuntimeInboundFrame.profile(
                route: retentionRoute, payload: Array(#"{"privateData":{}}"#.utf8), nowMS: 1
            )
            try #require(await runtime.receive(.profile(
                route: "coaty/3/test/CLL:device.read/00000000-0000-4000-8000-000000000812/00000000-0000-4000-8000-000000000811",
                payload: Array(#"{"parameters":{}}"#.utf8), nowMS: 1
            )) == .accepted)
            try await waitUntil("the handler") { await gate.waiting }
            try #require(await runtime.diagnosticsSnapshot().ingressRetention?.frames == 1)
            await transport.failNextPublication()
            if soft {
                await transport.reportFailure()
                try await waitUntil("suspended transport") { await runtime.state() == .reconnecting }
                await transport.recover()
                try await waitUntil("failed recovery advertisement") {
                    await runtime.diagnosticsSnapshot().transportFailures >= 2
                }
            } else {
                await runtime.reconnect()
                #expect(await transport.lifecycle.last == "stop")
            }
            try #require(await runtime.state() == .reconnecting)
            await transport.deliver(frame)
            #expect(await runtime.diagnosticsSnapshot().ingressRetention?.countRejections == 0)

            var iterator = stream.makeAsyncIterator()
            await gate.release()
            try await waitUntil("the released reservation") {
                await runtime.diagnosticsSnapshot().ingressRetention?.frames == 0
            }
            await runtime.reconnect()
            try #require(await runtime.state() == .running)
            await transport.deliver(frame)
            _ = try await nextValue(&iterator)
            #expect(await runtime.diagnosticsSnapshot().ingressSaturation == 0)
        } catch { Issue.record(error) }
    }

    @Test("Cancellation while joining the timer releases queued requests before reconnect returns")
    func retentionEarlyCancellation() async {
        let gate = TimerGate()
        let transport = TestTransport(wireProfile: .axoloty1CBOR)
        do {
            let builder = try RuntimeBuilder(
                sourceID: .zero, namespace: "test", capacities: runtimeRetentionTrial(frames: 2),
                presence: RuntimePresenceConfiguration(leaseMS: 1_000)
            )
            let clock = RuntimePresenceClock(nowMS: { 0 }, sleepUntilMS: { _ in await gate.wait() })
            let runtime = AxolotyRuntime(
                definition: try builder.finish(), transport: transport, presence: RuntimePresenceEnvironment(clock: clock)
            )
            defer {
                await gate.release()
                await transport.releasePublication()
                await runtime.close()
            }
            try await runtime.start()
            try await waitUntil("presence sleep") { await gate.waiting }
            await transport.blockNextPublication()
            let channel = RuntimeOneWayOperation.channel(identifier: "marker", payload: [0xA0])
            try #require(await runtime.publish(channel) == .accepted)
            try await waitUntil("in-flight send") { await transport.waitingForPublication() }
            let id = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000000042"))
            try #require(await runtime.request(.discover(correlationID: id, payload: [0xA0], timeoutMS: nil)) == .accepted)
            #expect(await runtime.diagnosticsSnapshot().outboundRetention?.frames == 2)
            let reconnect = Task { await runtime.reconnect() }
            try await waitUntil("reconnect waiting for timer") { await runtime.state() == .reconnecting }
            reconnect.cancel()
            await gate.release()
            await transport.releasePublication()
            await reconnect.value
            #expect(await runtime.state() == .reconnecting)
            #expect(await runtime.diagnosticsSnapshot().outboundRetention?.frames == 0)
            #expect(await runtime.publish(channel) == .accepted)
            #expect(await runtime.publish(channel) == .accepted)
        } catch { Issue.record(error) }
    }

    @Test("Recovery discards queued shared-route transitions", arguments: [false, true], [false, true])
    func retentionRouteReset(soft: Bool, deactivating: Bool) async {
        let transport = TestTransport()
        do {
            let metadata: StaticString = """
            {"objectId":"00000000-0000-4000-8000-000000000812","objectType":"coaty.IoActor","name":"actor","coreType":"IoActor","valueType":"com.example.Bool"}
            """
            var builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: runtimeRetentionTrial())
            let actor = try builder.ioActor(metadata: Object<IoActorMetadata>(decoding: ByteSlice(
                bytes: metadata.utf8Start, length: metadata.utf8CodeUnitCount
            )), as: Bool.self) { _, _ in }
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            defer {
                await transport.releasePublication()
                await runtime.close()
            }
            try await runtime.start()
            func associate(_ active: Bool) async {
                for suffix in ["811", "813"] {
                    let source = "00000000-0000-4000-8000-000000000\(suffix)"
                    let route = active ? #","associatingRoute":"shared/external""# : ""
                    let body = #"{"ioSourceId":"\#(source)","ioActorId":"00000000-0000-4000-8000-000000000812"\#(route)}"#
                    #expect(await runtime.receive(.profile(
                        route: "coaty/3/test/ASC:context/\(source)", payload: Array(body.utf8), nowMS: 1
                    )) == .accepted)
                }
            }
            if deactivating {
                await associate(true)
                try await waitUntil("subscription active") { await transport.externalSubscriptions().count == 2 }
            }
            await transport.blockNextPublication()
            let channel = RuntimeOneWayOperation.channel(identifier: "marker", payload: Array(#"{"privateData":{}}"#.utf8))
            try #require(await runtime.publish(channel) == .accepted)
            try await waitUntil("blocked send") { await transport.waitingForPublication() }
            await associate(!deactivating)
            try #require(await runtime.publish(channel) == .accepted)
            let recovery = Task {
                if soft { await transport.reportFailure() } else { await runtime.reconnect() }
            }
            try await waitUntil("reset") { await runtime.state() == .reconnecting }
            await transport.releasePublication()
            await recovery.value
            if soft { await transport.recover() }
            try await waitUntil("one-way replay after route reset") {
                await transport.deliveredMessages().filter { $0.route.contains("CHN:marker") }.count == 2
            }
            #expect(try await runtime.io.state(of: actor).associationCount == 0)
            #expect(await transport.externalSubscriptions().count == (deactivating ? 2 : 0))
            #expect(await transport.externalUnsubscriptions().count == (deactivating && soft ? 2 : 0))
        } catch { Issue.record(error) }
    }

    @Test("A rejected offline Advertise cannot let competing sends overtake the eligible tail")
    func retentionBusyReplay() async {
        let transport = TestTransport()
        do {
            let limits = try RuntimeCapacities(dispatch: 5, protocolMaximumObjects: 1)
            let builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: limits)
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            defer {
                await transport.releasePublication()
                await runtime.close()
            }
            try await runtime.start()
            await transport.reportFailure()
            try await waitUntil("suspended") { await runtime.state() == .reconnecting }
            for suffix in ["1", "2"] {
                let object = #"{"object":{"objectId":"66666666-6666-4666-8666-66666666666\#(suffix)","coreType":"CoatyObject","objectType":"test.Fixture","name":"full"}}"#
                #expect(await runtime.publish(.advertise(Array(object.utf8))) == .accepted)
            }
            let payload = Array(#"{"privateData":{}}"#.utf8)
            #expect(await runtime.publish(.channel(identifier: "tail", payload: payload)) == .accepted)
            await transport.blockNextPublication()
            await runtime.reconnect()
            try await waitUntil("first advertisement in flight") { await transport.waitingForPublication() }
            for _ in 0..<2 {
                #expect(await runtime.publish(.channel(identifier: "new", payload: payload)) == .accepted)
            }
            await transport.releasePublication()
            try await waitUntil("offline tail and competing traffic") { await transport.deliveredMessages().count == 5 }
            let routes = await transport.deliveredMessages().map(\.route)
            #expect(routes[2].contains("CHN:tail"))
        } catch { Issue.record(error) }
    }
}

extension AxolotyRuntimeTests {
    @Test("An offline dual advertisement retries after a single remaining slot becomes two")
    func retentionTransientReplay() async {
        let transport = TestTransport()
        do {
            let limits = try runtimeRetentionTrial(dispatch: 2)
            let builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: limits)
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            defer {
                await transport.releasePublication()
                await runtime.close()
            }
            try await runtime.start()
            await transport.reportFailure()
            try await waitUntil("suspended") { await runtime.state() == .reconnecting }
            let payload = Array(#"{"privateData":{}}"#.utf8)
            let object = Array(#"{"object":{"objectId":"66666666-6666-4666-8666-666666666666","coreType":"CoatyObject","objectType":"test.Fixture","name":"retry"}}"#.utf8)
            #expect(await runtime.publish(.channel(identifier: "before", payload: payload)) == .accepted)
            #expect(await runtime.publish(.advertise(object)) == .accepted)
            await transport.blockNextPublication()
            await runtime.reconnect()
            try await waitUntil("first publication blocks one slot") { await transport.waitingForPublication() }
            #expect(await runtime.diagnosticsSnapshot().activeObjects == 0)
            #expect(await runtime.diagnosticsSnapshot().outboundRetention?.frames == 2)
            await transport.releasePublication()
            try await waitUntil("both advertisement topics") { await transport.deliveredMessages().count == 3 }
            #expect(await runtime.diagnosticsSnapshot().activeObjects == 1)
        } catch { Issue.record(error) }
    }
}
