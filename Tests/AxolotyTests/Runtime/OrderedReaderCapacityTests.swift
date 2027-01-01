// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyExperimental) @testable import Axoloty
import AxolotyTestSupport
import AxolotyWire
import Testing

private typealias Reader = RuntimeOrderedReader

private extension AxolotyRuntime {
    // Keep all registrations alive until the innermost scope has finished.
    func withReaders(
        _ count: Int, channel: String = "load", attached: [Reader] = [],
        body: @Sendable ([Reader]) async throws -> Void
    ) async throws {
        guard attached.count < count else { return try await body(attached) }
        let limits = Reader.Limits(keys: 512, batches: 512, changes: 1_024, bytes: 8_388_608)
        try await withOrderedReader(objectTypes: ["test.Object"], channel: channel, limits: limits) { reader in
            try await self.withReaders(count, channel: channel, attached: attached + [reader], body: body)
        }
    }
}

private func reading(_ index: Int, channel: String = "load", bytes: Int = 256) -> RuntimeInboundFrame {
    let id = "11111111-1111-4111-8111-100000000\(100 + index)"
    let prefix = #"{"object":{"objectId":"\#(id)","coreType":"CoatyObject","objectType":"test.Object","name":""#
    let suffix = #""}}"#
    let name = String(repeating: "x", count: bytes - prefix.utf8.count - suffix.utf8.count)
    return .profile(
        route: "coaty/3/test/CHN:\(channel)/22222222-1111-4111-8111-100000000000",
        payload: Array((prefix + name + suffix).utf8), nowMS: 1
    )
}

private func checkQueue(_ reader: Reader, count: Int, bytes: Int) async throws {
    for ordinal in 1...count {
        let batch = try await reader.next()
        try #require(batch?.ordinal == UInt64(ordinal))
        #expect(batch?.event?.value.count == bytes)
    }
}

extension AxolotyRuntimeTests {
    @Test("Only the older reader gets the last shared key, change or envelope reservation",
          .timeLimit(.minutes(1)), arguments: [Reader.Limit.keys, .changes, .bytes])
    func orderedReaderSharedCapacity(limit: RuntimeOrderedReader.Limit) async throws {
        let capacities = RuntimeCapacities(
            hosted: try RuntimeHostedLimits(maximumPayloadBytes: 1_048_576), base: try RuntimeCapacities()
        )
        let builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: capacities)
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())
        try await runtime.start()
        defer { await runtime.close() }

        // Leave room for one more delivery. Each of four readers holds one
        // fewer than a quarter of the budget. A fifth holds three deliveries.
        let count = limit == .keys ? 255 : (limit == .changes ? 511 : 3)
        let bytes = limit == .bytes ? 1_048_576 : 256
        let probe = reading(0, channel: "probe", bytes: bytes)
        try await runtime.withReaders(4) { readers in
            for index in 0..<count {
                let frame = reading(limit == .keys ? index : 0, bytes: bytes)
                try #require(await runtime.receive(frame) == .accepted)
            }
            try await runtime.withReaders(1, channel: "reserve") { reserve in
                for index in 0..<3 {
                    let frame = reading(index, channel: "reserve", bytes: bytes)
                    try #require(await runtime.receive(frame) == .accepted)
                }
                try await runtime.withReaders(2, channel: "probe") { pair in
                    // Both have ample local room. Read the gap first, in silence.
                    try #require(await runtime.receive(probe) == .accepted)
                    let gap = try await pair[1].next()
                    try #require(gap?.change == .gap(.shared))
                    #expect(try await pair[1].next() == nil)
                    #expect(try await pair[0].next()?.event?.value.count == bytes)
                }
                try await checkQueue(reserve[0], count: 3, bytes: bytes)
            }
            for reader in readers {
                try await checkQueue(reader, count: count, bytes: bytes)
            }
        }
        // Even keys, which survive a drain, must be available after scope exit.
        try await runtime.withOrderedReader(
            objectTypes: ["test.Object"], channel: "probe", limits: .init(bytes: bytes)
        ) { reader in
            try #require(await runtime.receive(probe) == .accepted)
            let batch = try await reader.next()
            #expect(batch?.ordinal == 1)
            #expect(batch?.event?.value.count == bytes)
        }
        #expect(await runtime.state() == .running)
    }

    @Test("Full registration and request tables reject atomically and allow reuse", .timeLimit(.minutes(1)))
    func orderedReaderSharedWork() async throws {
        let host = try ScopedReaderHost(capacities: RuntimeCapacities(protocolMaximumPendingCorrelations: 1))
        let runtime = host.runtime
        try await host.run(owned: false) {
            try await runtime.withReaders(8) { readers in
                await #expect(throws: Reader.Failure.capacityExceeded) {
                    try await runtime.withOrderedReader(objectTypes: ["test.Object"]) { _ in Issue.record("ninth reader") }
                }
                let first = try await readers[0].discover(payload: [0xa0], timeoutMS: 5_000)
                await #expect(throws: Reader.Failure.rejected(.rejected(.capacityExceeded))) {
                    try await readers[1].discover(payload: [0xa0], timeoutMS: 5_000)
                }
                #expect(await runtime.diagnosticsSnapshot().pendingRequests == 1)
                await readers[0].finish(round: first)
                let second = try await readers[1].discover(payload: [0xa0], timeoutMS: 5_000)
                #expect(second == 1)
                #expect(try await readers[1].next()?.change == .started(deadlineMS: 5_000))
                // Leave the second request open through scope exit.
            }
            await host.checkDetached()
            try await runtime.withReaders(8) { readers in
                let reused = try await readers[7].discover(payload: [0xa0], timeoutMS: 5_000)
                #expect(reused == 1)
            }
            await host.checkDetached()
        }
    }
}
