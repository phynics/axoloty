// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyExperimental) @testable import Axoloty
import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire
import Testing

private typealias Reader = RuntimeOrderedReader

private extension ProtocolExecutor {
    var orderedByteCount: Int { orderedReaders.reduce(0) { $0 + $1.bytes } }
    var readerCount: Int { orderedReaders.count }
    var hasWaitingReader: Bool { orderedReaders.contains { $0.waiting != nil } }
}

private extension Reader {
    func read() async throws -> Batch {
        let value = try await next()
        return try #require(value)
    }
}

private extension ScopedReaderHost {
    var key: Reader.Key { .init(sourceID: first, objectID: first) }

    func frame(
        _ capability: ProtocolCapability, _ payload: [UInt8], source: UUID16? = nil,
        channel: String? = nil, correlation: UUID16? = nil
    ) throws -> RuntimeInboundFrame {
        let route = try CoatyRoute.route(
            for: ProtocolRoutingKey(capability: capability, sourceID: source ?? first, correlationID: correlation),
            namespace: "presence", eventTypeFilter: channel.map { Array($0.utf8) }, profile: .axoloty1CBOR
        )
        return .profile(route: route, payload: payload, nowMS: 3)
    }

    func announce(_ id: UUID16, type: String = "coaty.IoSource", epoch: Int = 1) throws -> RuntimeInboundFrame {
        let payload = try RuntimeWirePayload.advertiseEnvelope(
            object: presenceObject(id, type: type), leaseMS: 1_000, ownerEpoch: epoch, profile: .axoloty1CBOR
        )
        return try frame(.advertise, payload, channel: "IoSource")
    }
}

extension AxolotyRuntimeTests {
    @Test("A reset invalidates handed-off work and supersedes the unread backlog", .timeLimit(.minutes(1)), arguments: [true, false])
    func orderedReaderReset(owned: Bool) async throws {
        let host = try ScopedReaderHost()
        let runtime = host.runtime
        try await host.run(owned: owned) {
            try await runtime.withOrderedReader(objectTypes: ["coaty.IoSource"]) { reader in
                let round = try await reader.discover(payload: [0xa0], timeoutMS: 5_000)
                try await host.resolve()
                let start = try await reader.read()
                #expect(start.change == .started(deadlineMS: 5_000))
                #expect(start.ordinal == round)
                let answer = try await reader.read()
                #expect(answer.change == .answered(host.key))
                #expect(answer.event?.context.isTracked == nil)
                #expect(answer.round == round)
                #expect(await reader.isCurrent(answer))
                #expect(await runtime.receive(try host.announce(host.first)) == .accepted)
                await runtime.reconnect()
                #expect(!(await reader.isCurrent(answer)))
                let reset = try await reader.read()
                #expect(reset.change == .interrupted)
                #expect(reset.generation == answer.generation + 1)
                #expect(reset.ordinal == answer.ordinal + 2)
                #expect(reset.round == round)
                let resumed = try await reader.read()
                #expect(resumed.change == .resumed)
                #expect(resumed.round == nil)
                #expect(await runtime.diagnosticsSnapshot().pendingRequests == 0)
                // A rebased clock alone was not evidence. A real zero-action
                // post-reset renewal revalidates only the previously known lease.
                #expect(await runtime.receive(try host.announce(host.first)) == .accepted)
                let renewal = try await reader.read()
                #expect(renewal.change == .renewed(host.key, receiptMS: 3, leaseMS: 1_000, ownerEpoch: 1))
                #expect(renewal.generation == resumed.generation)
                let second = try await reader.discover(payload: [0xa0], timeoutMS: 5_000)
                await reader.finish(round: round)
                #expect(await runtime.diagnosticsSnapshot().pendingRequests == 1)
                await reader.finish(round: second)
                #expect(try await reader.read().round == second)
                #expect(try await reader.read().change == .ended(.completed))
            }
            #expect(await runtime.executor.readerCount == 0)
            await host.checkDetached()
        }
    }

    @Test("Whole delivery or one gap, including when the transport falls silent", .timeLimit(.minutes(1)),
          arguments: [Reader.Limit.batches, .keys, .bytes, .changes])
    func orderedReaderLoss(limit: RuntimeOrderedReader.Limit) async throws {
        let host = try ScopedReaderHost()
        let runtime = host.runtime
        let limits = Reader.Limits(
            keys: limit == .keys ? 1 : 3, batches: limit == .batches ? 1 : 3,
            changes: limit == .changes ? 1 : 3, bytes: limit == .bytes ? 1 : 4_096
        )
        try await runtime.withRunning { _ in
            try await runtime.withOrderedReader(objectTypes: ["coaty.IoSource"], limits: limits) { first async throws -> Void in
                try await runtime.withOrderedReader(objectTypes: ["coaty.IoSource"]) { second async throws -> Void in
                    for id in [host.first, host.second] {
                        #expect(await runtime.receive(try presenceAdvertiseFrame(id)) == .accepted)
                    }
                    #expect(await runtime.executor.readerCount == 1)
                    #expect(try await first.read().change == .gap(limit))
                    #expect(try await first.next() == nil)
                    for id in [host.first, host.second] {
                        let received = try await second.read()
                        #expect(received.change == .announced(.init(sourceID: id, objectID: id), .leased))
                    }
                }
            }
        }
    }

    @Test("Renewal changes lease evidence alone. Expiry and return at one tick stay ordered", .timeLimit(.minutes(1)))
    func orderedReaderLease() async throws {
        let host = try ScopedReaderHost()
        try await host.runtime.withRunning { runtime in
            #expect(await runtime.receive(try host.announce(host.first)) == .accepted)
            try await runtime.withOrderedReader(objectTypes: ["coaty.IoSource"]) { reader in
                // Existing rows, including renewals unseen by this attachment, do not introduce a key.
                #expect(await runtime.receive(try host.announce(host.first)) == .accepted)
                #expect(await runtime.receive(try host.announce(host.first, epoch: 2)) == .accepted)
                let new = try await reader.read()
                #expect(new.ordinal == 1)
                #expect(new.change == .announced(host.key, .leased))
                #expect(new.event?.context.receiptTimeMS == 3)
                try await host.clock.tick(at: 500)
                #expect(await runtime.receive(try host.announce(host.first, type: "other.Type", epoch: 2)) == .accepted)
                let renewal = try await reader.read()
                #expect(renewal.change == .renewed(host.key, receiptMS: 3, leaseMS: 1_000, ownerEpoch: 2))
                #expect(renewal.commitMS == 500)
                #expect(renewal.event == nil)
                try await host.clock.tick(at: 1_500)
                #expect(await runtime.receive(try host.announce(host.first)) == .accepted)
                let expired = try await reader.read()
                let returned = try await reader.read()
                #expect(expired.change == .removed([host.key], .expired))
                #expect(returned.change == .announced(host.key, .leased))
                #expect(expired.commitMS == returned.commitMS)
                #expect(expired.ordinal + 1 == returned.ordinal)
                #expect(await runtime.receive(try host.announce(host.first, type: "other.Type", epoch: 3)) == .accepted)
                #expect(try await reader.read().change == .removed([host.key], .replaced))
            }
        }
    }

    @Test("Local displacement is visible before any later refresh", .timeLimit(.minutes(1)))
    func orderedReaderDisplacement() async throws {
        let host = try ScopedReaderHost(capacities: RuntimeCapacities(protocolMaximumObjects: 1))
        try await host.runtime.withRunning { runtime in
            try await runtime.withOrderedReader(objectTypes: ["coaty.IoSource"]) { reader async throws -> Void in
                #expect(await runtime.receive(try host.announce(host.first)) == .accepted)
                #expect(await runtime.advertise(objectID: host.second, object: try presenceObject(host.second), leaseMS: 45_000) == .accepted)
                #expect(try await reader.read().change == .announced(host.key, .leased))
                #expect(try await reader.read().change == .displaced(host.key))
                #expect(await runtime.receive(try host.announce(host.first)) == .accepted)
                #expect(try await reader.read().change == .announced(host.key, .untracked))
                // The runtime keeps the lease of the object without a slot, and the lease ends.
                try await host.clock.tick(at: 1_500)
                #expect(try await reader.read().change == .removed([host.key], .expired))
            }
        }
    }

    @Test("A Deadvertise batch keeps wire order and cannot be partly accepted", .timeLimit(.minutes(1)), arguments: [1, 2])
    func orderedReaderWithdrawal(changes: Int) async throws {
        let host = try ScopedReaderHost()
        try await host.runtime.withRunning { runtime in
            try await runtime.withOrderedReader(objectTypes: ["coaty.IoSource"], limits: .init(changes: changes)) { reader in
                for id in [host.first, host.second] {
                    #expect(await runtime.receive(try host.announce(id)) == .accepted)
                    _ = try await reader.read()
                }
                let payload = try RuntimeWirePayload.deadvertise(
                    uuid: host.second, additionalIDs: [host.second, host.first], profile: .axoloty1CBOR
                )
                #expect(await runtime.receive(try host.frame(.deadvertise, payload)) == .accepted)
                let keys = [Reader.Key(sourceID: host.first, objectID: host.second), host.key]
                let expected: Reader.Change = changes == 1 ? .gap(.changes) : .removed(keys, .withdrawn)
                #expect(try await reader.read().change == expected)
                if changes == 1 { #expect(try await reader.next() == nil) }
            }
        }
    }

    @Test("Filter before charging and preserve receipt time through delayed delivery", .timeLimit(.minutes(1)))
    func orderedReaderChannel() async throws {
        let host = try ScopedReaderHost()
        try await host.runtime.withRunning { runtime in
            try await runtime.withOrderedReader(
                objectTypes: ["coaty.IoSource"], sourceID: host.first, objectID: host.first,
                channel: "sensor", limits: .init(batches: 1)
            ) { reader in
                try await host.clock.tick(at: 8_000)
                let payload = try RuntimeWirePayload.advertiseEnvelope(object: presenceObject(host.first), profile: .axoloty1CBOR)
                for frame in [
                    try host.frame(.channel, payload, channel: "other"),
                    try host.frame(.channel, payload, source: host.second, channel: "sensor"),
                    try host.announce(host.second),
                    try host.frame(.channel, payload, channel: "sensor")
                ] {
                    #expect(await runtime.receive(frame) == .accepted)
                }
                let value = try await reader.read()
                #expect(value.ordinal == 1)
                #expect(value.change == .reading(host.key))
                #expect(value.event?.value == payload)
                #expect(value.event?.context.receiptTimeMS == 3)
                #expect(value.commitMS == 8_000)
            }
        }
    }

    @Test("A hosted reader that does not drain holds its own limit and leaves the runtime its room", .timeLimit(.minutes(1)))
    func orderedReaderHostedBurst() async throws {
        let capacities = RuntimeCapacities(
            hosted: try RuntimeHostedLimits(maximumPayloadBytes: 4_096, maximumRetainedFrames: 2),
            base: try RuntimeCapacities()
        )
        let host = try ScopedReaderHost(capacities: capacities)
        let runtime = host.runtime
        try await runtime.withRunning { _ in
            try await runtime.observe(.family(.channel), overflow: .lossSensitive(capacity: 1)) { stream in
                try await runtime.withOrderedReader(objectTypes: ["coaty.IoSource"], limits: .init(batches: 64)) { reader in
                    let ids = try (0..<65).map { index in
                        try #require(UUID16(parsing: "33333333-1111-4111-8111-1000000000\(index + 10)"))
                    }
                    for id in ids.prefix(64) {
                        #expect(await runtime.receive(try host.announce(id)) == .accepted)
                    }
                    #expect(await runtime.executor.orderedByteCount > 0)
                    #expect(await runtime.scopeSnapshotForTesting().retention?.frames == 0)
                    #expect(await runtime.diagnosticsSnapshot().ingressRetention?.frames == 0)
                    // Another scope still has its room while the reader is full.
                    let payload = try RuntimeWirePayload.advertiseEnvelope(object: presenceObject(host.first), profile: .axoloty1CBOR)
                    #expect(await runtime.receive(try host.frame(.channel, payload, channel: "sensor")) == .accepted)
                    var events = stream.makeAsyncIterator()
                    #expect(try await nextValue(&events).value == payload)
                    for id in ids.prefix(64) {
                        let change = try await reader.read().change
                        #expect(change == .announced(.init(sourceID: host.first, objectID: id), .leased))
                    }
                    #expect(await runtime.executor.orderedByteCount == 0)
                    for id in ids.reversed() {
                        #expect(await runtime.receive(try host.announce(id, epoch: 2)) == .accepted)
                    }
                    #expect(try await reader.read().change == .gap(.batches))
                    #expect(await runtime.state() == .running)
                }
            }
        }
    }

    @Test("Registration is atomic and a cancelled waiter detaches during silence", .timeLimit(.minutes(1)))
    func orderedReaderCancel() async throws {
        let host = try ScopedReaderHost(capacities: RuntimeCapacities(eventStreams: 1))
        let runtime = host.runtime
        try await runtime.start()
        await #expect(throws: Reader.Failure.invalidConfiguration) {
            try await runtime.withOrderedReader(objectTypes: ["coaty.IoSource", ""]) { _ in Issue.record("attached") }
        }
        let task = Task {
            try await runtime.withOrderedReader(objectTypes: ["coaty.IoSource"]) { reader in
                _ = try await reader.discover(payload: [0xa0], timeoutMS: 5_000)
                _ = try await reader.read()
                return try await reader.next()
            }
        }
        try await waitUntil("reader suspended") { await runtime.executor.hasWaitingReader }
        await #expect(throws: Reader.Failure.capacityExceeded) {
            try await runtime.withOrderedReader(objectTypes: ["test.Object"]) { _ in Issue.record("overcommitted") }
        }
        task.cancel()
        let value = try await task.value
        #expect(value == nil)
        #expect(await runtime.executor.readerCount == 0)
        await host.checkDetached()
        await runtime.close()
    }

    @Test("Withdrawal fences only that source until the current round retires", .timeLimit(.minutes(1)))
    func orderedReaderRoundFence() async throws {
        let host = try ScopedReaderHost()
        try await host.runtime.withRunning { runtime in
            try await runtime.withOrderedReader(objectTypes: ["coaty.IoSource"]) { reader in
                let round = try await reader.discover(payload: [0xa0], timeoutMS: 5_000)
                _ = try await reader.read()
                try await host.resolve()
                let first = try await reader.read()
                let id = try #require(first.event?.context.correlationID)
                let payload = try #require(first.event?.value)
                #expect(first.change == .answered(host.key))
                let departure = try RuntimeWirePayload.deadvertise(uuid: host.first, profile: .axoloty1CBOR)
                #expect(await runtime.receive(try host.frame(.deadvertise, departure)) == .accepted)
                #expect(try await reader.read().change == .removed([host.key], .withdrawn))
                let blocked = try host.frame(.resolve, payload, correlation: id)
                #expect(await runtime.receive(blocked) == .accepted)
                let sibling = try host.frame(.resolve, payload, source: host.second, correlation: id)
                #expect(await runtime.receive(sibling) == .accepted)
                let siblingKey = Reader.Key(sourceID: host.second, objectID: host.first)
                #expect(try await reader.read().change == .answered(siblingKey))
                await reader.finish(round: round)
                #expect(try await reader.read().change == .ended(.completed))
            }
        }
    }

    @Test("A full queue refuses Discover without sending or losing an earlier commit", .timeLimit(.minutes(1)))
    func orderedReaderAdmission() async throws {
        let host = try ScopedReaderHost()
        try await host.runtime.withRunning { runtime in
            try await runtime.withOrderedReader(objectTypes: ["coaty.IoSource"], limits: .init(batches: 1)) { reader in
                let frame = try host.announce(host.first)
                #expect(await runtime.receive(frame) == .accepted)
                await #expect(throws: Reader.Failure.capacityExceeded) {
                    try await reader.discover(payload: [0xa0], timeoutMS: 1_000)
                }
                #expect(await runtime.diagnosticsSnapshot().pendingRequests == 0)
                #expect(await host.transport.sentCount() == 0)
                let announcement = try await reader.read()
                #expect(announcement.change == .announced(host.key, .leased))
                let round = try await reader.discover(payload: [0xa0], timeoutMS: 1_000)
                #expect(round == 2)
                await #expect(throws: Reader.Failure.busy) {
                    try await reader.discover(payload: [0xa0], timeoutMS: 1_000)
                }
                await reader.finish(round: round)
                let gap = try await reader.read()
                #expect(gap.change == .gap(.batches))
                #expect(gap.round == round)
                #expect(await runtime.diagnosticsSnapshot().pendingRequests == 0)
            }
        }
    }

    @Test("Reader costs on one tracked announcement and one answer", .timeLimit(.minutes(1)))
    func orderedReaderCost() async throws {
        let host = try ScopedReaderHost()
        try await host.runtime.withRunning { runtime in
            try await runtime.withOrderedReader(objectTypes: ["coaty.IoSource"]) { reader in
                let started = ContinuousClock.now
                let round = try await reader.discover(payload: [0xa0], timeoutMS: 5_000)
                try await host.resolve()
                #expect(await runtime.receive(try presenceAdvertiseFrame(host.second)) == .accepted)
                let retained = await runtime.executor.orderedByteCount
                _ = try await reader.read()
                let reply = try await reader.read()
                let announcement = try await reader.read()
                await reader.finish(round: round)
                _ = try await reader.read()
                let elapsed = started.duration(to: .now)
                let payload = (reply.event?.value.count ?? 0) + (announcement.event?.value.count ?? 0)
                #expect(retained == 1 + payload)
                #expect(await runtime.executor.orderedByteCount == 0)
                print("Ordered reader sample: \(elapsed), \(retained) logical bytes, "
                    + "key \(MemoryLayout<Reader.Key>.stride), membership \(MemoryLayout<OrderedSubscription.Membership>.stride), "
                    + "entry \(MemoryLayout<OrderedSubscription.Entry>.stride), round \(MemoryLayout<OrderedSubscription.Round>.stride), "
                    + "idle \(MemoryLayout<[OrderedSubscription]>.stride + MemoryLayout<UInt64?>.stride + MemoryLayout<Task<Void, Never>?>.stride)")
            }
        }
    }
}

extension AxolotyRuntimeTests {
    @Test("Only a reader that saw the managed announcement gets its silent renewal", .timeLimit(.minutes(1)))
    func orderedReaderBorrowedLease() async throws {
        let host = try ScopedReaderHost()
        let runtime = host.runtime
        let key = Reader.Key(sourceID: host.first, objectID: host.second)
        try await host.run(owned: false) {
            try await runtime.withOrderedReader(objectTypes: ["coaty.IoSource"]) { early in
                let original = try host.announce(host.second)
                try #require(await runtime.receive(original) == .accepted)
                #expect(try await early.read().change == .announced(key, .leased))
                try await runtime.withOrderedReader(objectTypes: ["coaty.IoSource"]) { late in
                    try #require(await runtime.receive(original) == .accepted)
                    let renewal = try await early.read()
                    #expect(renewal.change == .renewed(key, receiptMS: 3, leaseMS: 1_000, ownerEpoch: 1))

                    // A new epoch supplies content and orders the earlier silent input without a sleep.
                    let replacement = try host.announce(host.second, epoch: 2)
                    try #require(await runtime.receive(replacement) == .accepted)
                    #expect(try await early.read().change == .announced(key, .leased))
                    let first = try await late.read()
                    #expect(first.ordinal == 1)
                    #expect(first.change == .announced(key, .leased))
                    guard case .profile(_, let payload, _) = replacement else {
                        Issue.record("Expected an Advertise frame")
                        return
                    }
                    #expect(first.event?.value == payload)
                    try #require(await runtime.receive(replacement) == .accepted)
                    #expect(try await late.read().change == .renewed(key, receiptMS: 3, leaseMS: 1_000, ownerEpoch: 2))
                }
            }
            await host.checkDetached()
        }
    }

    @Test("A withdrawal that names only its sender removes all objects of this peer", .timeLimit(.minutes(1)), arguments: [false, true])
    func orderedReaderPeerWithdrawal(duringRound: Bool) async throws {
        let host = try ScopedReaderHost()
        let runtime = host.runtime
        let third = try #require(UUID16(parsing: "33333333-1111-4111-8111-100000000000"))
        let objects = [host.second, third].map { Reader.Key(sourceID: host.first, objectID: $0) }
        try await host.run(owned: false) {
            try await runtime.withOrderedReader(objectTypes: ["coaty.IoSource"]) { reader in
                // The reader never sees the identity of this peer.
                for key in objects {
                    try #require(await runtime.receive(try host.announce(key.objectID)) == .accepted)
                    #expect(try await reader.read().change == .announced(key, .leased))
                }
                let other = Reader.Key(sourceID: host.second, objectID: host.second)
                try #require(await runtime.receive(try presenceAdvertiseFrame(host.second)) == .accepted)
                let last = try await reader.read()
                #expect(last.change == .announced(other, .leased))
                if duringRound {
                    _ = try await reader.discover(payload: [0xa0], timeoutMS: 5_000)
                    #expect(try await reader.read().change == .started(deadlineMS: 5_000))
                }
                let identity = try RuntimeWirePayload.deadvertise(uuid: host.first, profile: .axoloty1CBOR)
                try #require(await runtime.receive(try host.frame(.deadvertise, identity)) == .accepted)
                let removal = try await reader.read()
                guard case .removed(let keys, .withdrawn) = removal.change else {
                    Issue.record("expected a withdrawal, got \(removal.change)")
                    return
                }
                #expect(keys.count == 2)
                #expect(Set(keys) == Set(objects))
                #expect(removal.event?.value == identity)
                // Nothing of this peer is left, and the other peer is not affected.
                try #require(await runtime.receive(try host.frame(.deadvertise, identity)) == .accepted)
                let departure = try RuntimeWirePayload.deadvertise(uuid: host.second, profile: .axoloty1CBOR)
                try #require(await runtime.receive(try host.frame(.deadvertise, departure, source: host.second)) == .accepted)
                let next = try await reader.read()
                #expect(next.ordinal == removal.ordinal + 1)
                #expect(next.change == .removed([other], .withdrawn))
            }
            await host.checkDetached()
        }
    }
}

extension AxolotyRuntimeTests {
    @Test("One tick ends Discover and expires both peers across UInt32 wrap", .timeLimit(.minutes(1)))
    func orderedReaderSimultaneousExpiry() async throws {
        let host = try ScopedReaderHost()
        let start = UInt64(UInt32.max) - 499
        host.clock.advance(to: start)
        try await host.run(owned: false) {
            let runtime = host.runtime
            try await runtime.withOrderedReader(objectTypes: ["coaty.IoSource"]) { reader in
                let round = try await reader.discover(payload: [0xa0], timeoutMS: 1_000)
                for id in [host.first, host.second] {
                    try #require(await runtime.receive(try presenceAdvertiseFrame(id)) == .accepted)
                }
                // Leave the start and both announcements unread across the wrap.
                try await host.clock.tick(at: start + 950)
                #expect(await runtime.diagnosticsSnapshot().activeObjects == 2)
                #expect(await runtime.diagnosticsSnapshot().pendingRequests == 1)
                try await host.clock.tick(at: start + 1_000)
                #expect(await runtime.diagnosticsSnapshot().activeObjects == 0)
                #expect(try await reader.read().change == .started(deadlineMS: start + 1_000))
                for id in [host.first, host.second] {
                    let batch = try await reader.read()
                    #expect(batch.change == .announced(.init(sourceID: id, objectID: id), .leased))
                    #expect(batch.commitMS == start)
                }
                let end = try await reader.read()
                #expect(end.change == .ended(.deadline))
                #expect(end.round == round)
                #expect(end.ordinal == 4)
                #expect(end.commitMS == start + 1_000)
                var expired = Set<Reader.Key>()
                for ordinal in 5...6 {
                    let batch = try await reader.read()
                    #expect(batch.commitMS == end.commitMS)
                    #expect(batch.ordinal == UInt64(ordinal))
                    #expect(batch.round == nil)
                    guard case .removed(let keys, .expired) = batch.change else {
                        Issue.record("Expected expiry, received \(batch.change)")
                        return
                    }
                    #expect(keys.count == 1)
                    expired.formUnion(keys)
                }
                #expect(expired == [host.key, Reader.Key(sourceID: host.second, objectID: host.second)])
            }
            await host.checkDetached()
        }
    }
}

extension AxolotyRuntimeTests {
    @Test("A provisioned peer can leave before its first answer without hiding later readings",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func orderedReaderUnseenDeparture(provider: Bool) async throws {
        let host = try ScopedReaderHost()
        let runtime = host.runtime
        let key = Reader.Key(sourceID: host.first, objectID: host.second)
        try await host.run(owned: false) {
            try await runtime.withOrderedReader(
                objectTypes: ["coaty.IoSource"], sourceID: host.first, objectID: host.second,
                channel: "sensor", limits: .init(keys: 1)
            ) { reader in
                let round = try await reader.discover(payload: [0xa0], timeoutMS: 5_000)
                _ = try await reader.read()
                try await waitUntil("Discover sent") { await host.transport.sentCount() == 1 }
                let route = try #require(await host.transport.publications().first?.route)
                let segment = try #require(route.split(separator: "/").last)
                let id = try #require(UUID16(parsing: String(segment)))
                let removal = try RuntimeWirePayload.deadvertise(
                    uuid: provider ? host.first : host.second, profile: .axoloty1CBOR
                )
                let value = try RuntimeWirePayload.advertiseEnvelope(object: presenceObject(host.second), profile: .axoloty1CBOR)
                let late = try host.frame(.resolve, value, correlation: id)
                let unrelated = try host.frame(.deadvertise, removal, source: host.second)
                try #require(await runtime.receive(unrelated) == .accepted)
                #expect(await runtime.orderedReaderSnapshot().keys == 0)
                try #require(await runtime.receive(try host.frame(.deadvertise, removal)) == .accepted)
                let pending = await runtime.orderedReaderSnapshot()
                #expect(pending.keys == 1)
                #expect(pending.batches == 1)
                #expect(pending.changes == 1)
                #expect(pending.bytes == removal.count + 1)
                try #require(await runtime.receive(late) == .accepted)
                try #require(await runtime.receive(try host.frame(.channel, value, channel: "sensor")) == .accepted)
                try #require(await runtime.receive(late) == .accepted)
                await reader.finish(round: round)
                let departure = try await reader.read()
                try #require(departure.change == .removed([key], .withdrawn))
                #expect(departure.event?.context.sourceID == host.first)
                let reading = try await reader.read()
                try #require(reading.change == .reading(key))
                #expect(try await reader.read().change == .ended(.completed))
            }
            await host.checkDetached()
        }
    }
}
