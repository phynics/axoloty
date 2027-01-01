// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire
import Testing
@testable import Axoloty

private extension StalledCaller {
    func discover(_ runtime: AxolotyRuntime, gate: Gate) async throws -> RuntimeCollectedReplies<[UInt8]> {
        try await runtime.collect(.discover(payload: [0xa0]), limit: 1, accepting: { _ in
            gate.pass()
            return true
        }, deadline: .now.advanced(by: .seconds(10)))
    }
}

struct ScopedReaderHost: Sendable {
    let transport = TestTransport(wireProfile: .axoloty1CBOR)
    let clock = PresenceTestClock()
    let runtime: AxolotyRuntime
    let first = UUID16(parsing: "11111111-1111-4111-8111-100000000000")!
    let second = UUID16(parsing: "22222222-1111-4111-8111-100000000000")!

    init(capacities: RuntimeCapacities? = nil) throws {
        runtime = AxolotyRuntime(
            definition: try presenceBuilder(capacities: capacities).finish(), transport: transport,
            presence: RuntimePresenceEnvironment(clock: clock.clock)
        )
    }

    func run(owned: Bool, _ body: @escaping @Sendable () async throws -> Void) async throws {
        if owned {
            try await runtime.withRunning { _ in try await body() }
            #expect(await runtime.state() == .closed)
        } else {
            try await runtime.start()
            try await body()
            #expect(await runtime.state() == .running)
            await runtime.close()
        }
    }

    func resolve() async throws {
        try await waitUntil("Discover on the wire") {
            await transport.publications().contains { routeEventType($0.route) == "DSC" }
        }
        let request = try #require(await transport.publications().first { routeEventType($0.route) == "DSC" })
        let segment = try #require(request.route.split(separator: "/").last)
        let id = try #require(UUID16(parsing: String(segment)))
        let route = try CoatyRoute.route(
            for: ProtocolRoutingKey(capability: .resolve, sourceID: first, correlationID: id),
            namespace: "presence", profile: .axoloty1CBOR
        )
        let payload = try RuntimeWirePayload.advertiseEnvelope(object: presenceObject(first), profile: .axoloty1CBOR)
        #expect(await runtime.receive(.profile(route: route, payload: payload, nowMS: monotonicNowMS())) == .accepted)
    }

    func checkDetached() async {
        let snapshot = await runtime.scopeSnapshotForTesting()
        #expect(snapshot.scopeIDs.isEmpty)
        #expect(await runtime.diagnosticsSnapshot().pendingRequests == 0)
        #expect(await runtime.state() == .running)
    }
}

extension AxolotyRuntimeTests {
    @Test("W3 scoped results can outlive their connection", .timeLimit(.minutes(1)), arguments: [false, true])
    func scopedReaderReconnect(owned: Bool) async throws {
        let host = try ScopedReaderHost()
        let runtime = host.runtime
        try await host.run(owned: owned) {
            try await runtime.observe(.family(.advertise), overflow: .lossSensitive(capacity: 2)) { stream in
                let gate = Gate()
                let firstRound = Task { try await StalledCaller().discover(runtime, gate: gate) }
                defer {
                    gate.open()
                    firstRound.cancel()
                }
                try await host.resolve()
                try await waitUntil("reader paused in accepting") { gate.entered }
                let announcement = try presenceAdvertiseFrame(host.first, leaseMS: 45_000)
                #expect(await runtime.receive(announcement) == .accepted)
                await runtime.reconnect()
                #expect(await runtime.state() == .running)
                let id = host.second
                #expect(await runtime.request(.discover(correlationID: id, payload: [0xa0], timeoutMS: nil)) == .accepted)
                gate.open()
                let old = try await firstRound.value
                #expect(old.completion == .limitReached)
                #expect(old.replies.first?.context.sourceID == host.first)
                #expect(old.replies.first?.context.isTracked == nil)
                var iterator = stream.makeAsyncIterator()
                let unread = try await nextValue(&iterator)
                #expect(unread.context.sourceID == host.first)
                #expect(unread.context.isTracked == true)
                #expect(await runtime.cancel(correlationID: id))
            }
            try await host.clock.tick(at: 1_000)
            try await runtime.observe(.family(.advertise), overflow: .lossSensitive(capacity: 2)) { stream in
                // A new observation gets neither a replay nor a silent renewal.
                let renewal = try presenceAdvertiseFrame(host.first, leaseMS: 45_000)
                #expect(await runtime.receive(renewal) == .accepted)
                #expect(await runtime.receive(try presenceAdvertiseFrame(host.second)) == .accepted)
                var iterator = stream.makeAsyncIterator()
                #expect(try await nextValue(&iterator).context.sourceID == host.second)
            }
            await host.checkDetached()
        }
    }

    @Test("L1 the old value precedes the overflow error", .timeLimit(.minutes(1)), arguments: [false, true])
    func scopedReaderOverflow(owned: Bool) async throws {
        let host = try ScopedReaderHost()
        let runtime = host.runtime
        try await host.run(owned: owned) {
            try await runtime.observe(.family(.advertise), overflow: .lossSensitive(capacity: 2)) { other async throws -> Void in
                do {
                    try await runtime.observe(.family(.advertise), overflow: .lossSensitive(capacity: 1)) { stream in
                        for peer in [host.first, host.second] {
                            let frame = try presenceAdvertiseFrame(peer)
                            #expect(await runtime.receive(frame) == .accepted)
                        }
                        var unread: [UUID16] = []
                        for await value in stream { unread.append(value.context.sourceID) }
                        #expect(unread == [host.first])
                    }
                    Issue.record("missing overflow")
                } catch let error as RuntimeObservationError {
                    #expect(error == .overflowed(capacity: 1))
                }
                var iterator = other.makeAsyncIterator()
                for peer in [host.first, host.second] {
                    let value = try await nextValue(&iterator)
                    #expect(value.context.sourceID == peer)
                }
            }
            await host.checkDetached()
        }
    }
}
