// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyTestSupport
import Synchronization
import Testing
@testable import Axoloty

/// What happens to 200 received messages, for each way to read them.
///
/// A real burst has no fixed result, because the queue drains while messages
/// arrive. These tests therefore hold the executor, or send one message at a
/// time and wait until the runtime has processed it.
extension AxolotyRuntimeTests {
    @Test("the ingress queue takes 256 waiting messages, and 400 end the runtime", arguments: [256, 400])
    func burstAtIngressLimit(count: Int) async throws {
        var builder = try burstBuilder()
        // A strict stream would end the runtime too, for its own reason.
        let events = try builder.events(
            matching: .channel(identifier: "burst"), buffering: .dropOldest(capacity: 64)
        )
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())
        let run = Task { try await runtime.run() }
        try await waitUntil("the start") { await runtime.state() == .running }

        await runtime.executor.receiveWhileHeld((1...count).map { burstFrame($0) })
        if count == 256 {
            // The stream keeps the newest 64 of them.
            try await waitUntil("the drain") {
                await runtime.conformanceObservation().state.generation >= 256
            }
            var iterator = events.makeAsyncIterator()
            for number in 193...256 { #expect(await iterator.next().map(burstNumber) == number) }
            #expect(await runtime.state() == .running)
            await runtime.stop()
            try await run.value
        } else {
            let error = await #expect(throws: AxolotyError.self) { try await run.value }
            guard case .runtime(code: .capacityExceeded, _) = error else {
                Issue.record("unexpected error: \(String(describing: error))")
                return
            }
            #expect(await runtime.diagnosticsSnapshot().ingressSaturation == 1)
        }
    }

    @Test("a builder stream without a reader ends the runtime or drops, as its policy says", arguments: [
        (RuntimeBufferingPolicy.failAfterDrop(capacity: 64), 65, 1...64),
        (.fail(capacity: 64), 65, 2...65),
        (.dropOldest(capacity: 64), nil, 137...200),
        (.dropNewest(capacity: 64), nil, 1...64),
        (.coalesceLatest, nil, 200...200),
    ] as [(RuntimeBufferingPolicy, Int?, ClosedRange<Int>)])
    func unreadBuilderStream(policy: RuntimeBufferingPolicy, endsAt: Int?, kept: ClosedRange<Int>) async throws {
        try await checkUnreadBuilderStream(policy: policy, hosted: false, endsAt: endsAt, kept: kept)
        // A hosted runtime discards the unread events when it ends.
        try await checkUnreadBuilderStream(
            policy: policy, hosted: true, endsAt: endsAt, kept: endsAt == nil ? kept : nil
        )
    }

    @Test("unread events of several streams never use up the received payloads of a hosted runtime")
    func severalUnreadHostedStreams() async throws {
        let transport = TestTransport()
        var builder = try burstBuilder(hosted: true)
        let large = try builder.events(matching: .family(.channel), buffering: .dropOldest(capacity: 64))
        let small = try builder.events(
            matching: .channel(identifier: "burst"), buffering: .dropOldest(capacity: 16)
        )
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        let general = await runtime.events()
        try await receiveAll(1...200, runtime: runtime, transport: transport)

        // 64 distinct payloads. The small stream shares its 16 with the large one.
        #expect(await runtime.diagnosticsSnapshot().eventRetention?.frames == 64)
        #expect(await runtime.diagnosticsSnapshot().ingressRetention?.frames == 0)
        for (stream, first) in [(large, 137), (small, 185)] {
            var iterator = stream.makeAsyncIterator()
            for number in first...200 { #expect(await iterator.next().map(burstNumber) == number) }
        }
        #expect(await runtime.diagnosticsSnapshot().eventRetention?.bytes == 0)
        #expect(await runtime.state() == .running)
        withExtendedLifetime(general) {}
        await runtime.close()
    }

    /// The byte budget holds four of these messages.
    @Test("a full byte budget applies the policy of the stream", arguments: [
        (RuntimeBufferingPolicy.failAfterDrop(capacity: 64), 5, nil),
        (.fail(capacity: 64), 5, nil),
        (.dropOldest(capacity: 64), nil, 7...10),
        (.dropNewest(capacity: 64), nil, 1...4),
        (.coalesceLatest, nil, 10...10),
    ] as [(RuntimeBufferingPolicy, Int?, ClosedRange<Int>?)])
    func unreadHostedStreamAtByteLimit(
        policy: RuntimeBufferingPolicy, endsAt: Int?, kept: ClosedRange<Int>?
    ) async throws {
        let transport = TestTransport()
        // Three digits each, so that all ten messages have the same size.
        let frames = (1...10).map { burstFrame(100 + $0) }
        guard case .profile(_, let payload, _) = frames[0] else { return }
        var builder = try RuntimeBuilder(
            sourceID: .zero, namespace: "burst",
            capacities: runtimeRetentionTrial(limit: payload.count, bytes: 4 * payload.count)
        )
        let events = try builder.events(matching: .channel(identifier: "burst"), buffering: policy)
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        #expect(try await receivePaced(
            1...10, runtime: runtime, transport: transport, frame: { frames[$0 - 1] }
        ) == endsAt)
        #expect(await runtime.state() == .running || endsAt != nil)
        if let kept {
            var iterator = events.makeAsyncIterator()
            for number in kept { #expect(await iterator.next().map(burstNumber) == 100 + number) }
        }
        await runtime.close()
        withExtendedLifetime(events) {}
    }

    @Test("a stream that may drop makes room for a strict stream of a hosted runtime")
    func lossyStreamYieldsToStrictStream() async throws {
        let transport = TestTransport()
        guard case .profile(_, let payload, _) = burstFrame(101) else { return }
        var builder = try RuntimeBuilder(
            sourceID: .zero, namespace: "burst",
            capacities: runtimeRetentionTrial(limit: payload.count, bytes: 4 * payload.count)
        )
        let lossy = try builder.events(matching: .family(.channel), buffering: .dropOldest(capacity: 64))
        let strict = try builder.events(matching: .channel(identifier: "burst"))
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        var iterator = strict.makeAsyncIterator()
        for number in 101...110 {
            try await receiveAll(number...number, runtime: runtime, transport: transport)
            #expect(await iterator.next().map(burstNumber) == number)
        }
        var rest = lossy.makeAsyncIterator()
        for number in 107...110 { #expect(await rest.next().map(burstNumber) == number) }
        #expect(await runtime.state() == .running)
        await runtime.close()
    }

    @Test("a scoped observation without a reader never ends the runtime", arguments: [false, true])
    func unreadObservation(hosted: Bool) async throws {
        // All observations of a hosted runtime share 32 payloads.
        let capacity = hosted ? 32 : 64
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try burstBuilder(hosted: hosted).finish(), transport: transport)
        try await runtime.start()

        let newest = try await runtime.observe(
            .channel(identifier: "burst"), overflow: .lossy(capacity: 64)
        ) { events in
            try await receiveAll(1...200, runtime: runtime, transport: transport)
            var iterator = events.makeAsyncIterator()
            var numbers: [Int] = []
            for _ in 0..<capacity { await iterator.next().map { numbers.append(burstNumber($0)) } }
            return numbers
        }
        #expect(newest == Array((201 - capacity)...200))

        await #expect(throws: RuntimeObservationError.overflowed(capacity: 64)) {
            try await runtime.observe(
                .channel(identifier: "burst"), overflow: .lossSensitive(capacity: 64)
            ) { events in
                try await receiveAll(1...capacity, runtime: runtime, transport: transport)
                let before = await runtime.diagnosticsSnapshot().dispatchSaturation
                try await receiveAll((capacity + 1)...200, runtime: runtime, transport: transport)
                // Only the first lost event counts. The observation has ended then.
                #expect(await runtime.diagnosticsSnapshot().dispatchSaturation == before + 1)
                for await _ in events {}
            }
        }

        let latest = try await runtime.observe(
            .channel(identifier: "burst"), overflow: .latestValue
        ) { events in
            try await receiveAll(1...200, runtime: runtime, transport: transport)
            var iterator = events.makeAsyncIterator()
            return await iterator.next().map(burstNumber)
        }
        #expect(latest == 200)
        #expect(await runtime.state() == .running)
        await runtime.close()
    }

    @Test("the documented pattern keeps every message of a burst for a slow reader")
    func documentedBurstPattern() async throws {
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try burstBuilder().finish(), transport: transport)
        let refreshes = Mutex(0)
        let numbers = Mutex<[Int]>([])
        try await follow(runtime, .channel(identifier: "burst")) { input in
            switch input {
            case .refresh:
                refreshes.withLock { $0 += 1 }
                _ = Task { try await receivePaced(1...200, runtime: runtime, transport: transport) }
            case .event(let event):
                let count = numbers.withLock { values in
                    values.append(burstNumber(event))
                    return values.count
                }
                try await Task.sleep(for: .milliseconds(3))
                if count == 200 { await runtime.stop() }
            }
        }
        #expect(refreshes.withLock { $0 } == 1)
        #expect(numbers.withLock { $0 } == Array(1...200))
    }

    @Test("a slow handler refuses the messages above its limit and the runtime continues")
    func slowHandlerDuringBurst() async throws {
        let transport = TestTransport()
        let handled = Mutex(0)
        let gate = AsyncStream<Void>.makeStream()
        var builder = try burstBuilder()
        _ = try builder.respond(to: .call(operation: "burst")) { _ in
            handled.withLock { $0 += 1 }
            for await _ in gate.stream {}
            return .noResponse
        }
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        #expect(try await receivePaced(1...200, runtime: runtime, transport: transport, frame: burstCall) == nil)

        #expect(await runtime.diagnosticsSnapshot().handlerSaturation == 199)
        #expect(await runtime.state() == .running)
        try await waitUntil("the handler") { handled.withLock { $0 } == 1 }
        gate.continuation.finish()
        await runtime.close()
        #expect(handled.withLock { $0 } == 1)
    }

    @Test("a fast handler answers every message")
    func fastHandlerDuringBurst() async throws {
        let transport = TestTransport()
        var builder = try burstBuilder()
        _ = try builder.respond(to: .call(operation: "burst"), maximumConcurrentInvocations: 4) { _ in
            .response(Array(#"{"result":1}"#.utf8))
        }
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        for number in 1...200 {
            await transport.deliver(burstCall(number))
            try await waitUntil("reply \(number)", pollInterval: .milliseconds(1)) {
                await transport.deliveredMessages().count == number
            }
        }
        #expect(await runtime.diagnosticsSnapshot().handlerSaturation == 0)
        await runtime.close()
    }

    /// Prints the time that one received message takes. It asserts no time.
    @Test("a full ingress queue of 256 messages drains", arguments: [200, 2_000, 64_000])
    func ingressDrainTime(payloadBytes: Int) async throws {
        let hosted = payloadBytes > 2_048
        let runtime = AxolotyRuntime(
            definition: try burstBuilder(hosted: hosted).finish(), transport: TestTransport()
        )
        try await runtime.start()
        let before = await runtime.conformanceObservation().state.generation
        let frames = (1...256).map { burstFrame($0, padding: payloadBytes) }
        let start = ContinuousClock.now
        await runtime.executor.receiveWhileHeld(frames)
        try await waitUntil("the drain", pollInterval: .milliseconds(1)) {
            await runtime.conformanceObservation().state.generation == before + 256
        }
        print("ingress: payload=\(payloadBytes) time per message=\((ContinuousClock.now - start) / 256)")
        if let retention = await runtime.diagnosticsSnapshot().ingressRetention {
            print("ingress: payload=\(payloadBytes) peak=\(retention.peakBytes) bytes")
        }
        #expect(await runtime.state() == .running)
        await runtime.close()
    }

    private func checkUnreadBuilderStream(
        policy: RuntimeBufferingPolicy, hosted: Bool, endsAt: Int?, kept: ClosedRange<Int>?
    ) async throws {
        let transport = TestTransport()
        var builder = try burstBuilder(hosted: hosted)
        let events = try builder.events(matching: .channel(identifier: "burst"), buffering: policy)
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        #expect(try await receivePaced(1...200, runtime: runtime, transport: transport) == endsAt)
        let isRunning = await runtime.state() == .running
        #expect(isRunning == (endsAt == nil))
        let expected = kept.map(Array.init) ?? []
        var numbers: [Int] = []
        if isRunning {
            var iterator = events.makeAsyncIterator()
            for _ in expected { await iterator.next().map { numbers.append(burstNumber($0)) } }
        }
        await runtime.close()
        for await event in events { numbers.append(burstNumber(event)) }
        #expect(numbers == expected)
    }
}

// The example in "Read messages in bursts" of docs/API.md. Keep them in step.
private enum Input: Sendable {
    case refresh
    case event(RuntimeEventValue)
}

private struct InboxFull: Error {}

private func follow(
    _ runtime: AxolotyRuntime,
    _ selector: RuntimeEventSelector,
    handle: @escaping @Sendable (Input) async throws -> Void
) async throws {
    try await runtime.withRunning { running in
        let (inputs, inbox) = AsyncStream.makeStream(
            of: Input.self, bufferingPolicy: .bufferingOldest(1_000)
        )
        async let moving: Void = moveEvents(from: running, selector, to: inbox)
        for await input in inputs { try await handle(input) }
        try await moving
    }
}

private func moveEvents(
    from runtime: AxolotyRuntime,
    _ selector: RuntimeEventSelector,
    to inbox: AsyncStream<Input>.Continuation
) async throws {
    defer { inbox.finish() }
    while true {
        do {
            return try await runtime.observe(
                selector, from: .peers, overflow: .lossSensitive(capacity: 64)
            ) { events in
                inbox.yield(.refresh)
                for await event in events {
                    guard case .enqueued = inbox.yield(.event(event)) else { throw InboxFull() }
                }
            }
        } catch RuntimeObservationError.overflowed {
            continue
        }
    }
}

private func burstBuilder(hosted: Bool = false) throws -> RuntimeBuilder {
    let base = try RuntimeCapacities()
    return try RuntimeBuilder(
        sourceID: .zero, namespace: "burst",
        capacities: hosted
            ? RuntimeCapacities(hosted: RuntimeHostedLimits(maximumPayloadBytes: 65_536), base: base)
            : base
    )
}

private func burstFrame(_ number: Int, padding: Int = 0) -> RuntimeInboundFrame {
    let text = String(repeating: "a", count: max(0, padding - 48))
    return .profile(
        route: "coaty/3/burst/CHN:burst/00000000-0000-4000-8000-000000000901",
        payload: Array(#"{"privateData":{"n":\#(number),"text":"\#(text)"}}"#.utf8),
        nowMS: 1
    )
}

private func burstFrame(_ number: Int) -> RuntimeInboundFrame { burstFrame(number, padding: 0) }

private func burstCall(_ number: Int) -> RuntimeInboundFrame {
    let suffix = String(1_000 + number)
    return .profile(
        route: "coaty/3/burst/CLL:burst/00000000-0000-4000-8000-000000000901/00000000-0000-4000-8000-00000000\(suffix)",
        payload: Array(#"{"parameters":{}}"#.utf8),
        nowMS: 1
    )
}

private func burstNumber(_ event: RuntimeEventValue) -> Int {
    let digits = event.value.drop { !(0x30...0x39).contains($0) }.prefix { (0x30...0x39).contains($0) }
    return Int(String(decoding: digits, as: UTF8.self)) ?? 0
}

/// Sends one message at a time, each after the runtime processed the one before.
///
/// - Returns: The number of the message that ended the runtime, or `nil`.
private func receivePaced(
    _ numbers: ClosedRange<Int>, runtime: AxolotyRuntime, transport: TestTransport,
    frame: (Int) -> RuntimeInboundFrame = burstFrame
) async throws -> Int? {
    for number in numbers {
        let before = await runtime.conformanceObservation().state.generation
        await transport.deliver(frame(number))
        try await waitUntil("message \(number)", pollInterval: .milliseconds(1)) {
            if await runtime.state() != .running { return true }
            return await runtime.conformanceObservation().state.generation != before
        }
        // The strict policies end the runtime while it processes the message.
        if await runtime.state() != .running { return number }
    }
    return nil
}

/// Sends messages as `receivePaced` does and expects the runtime to survive.
private func receiveAll(
    _ numbers: ClosedRange<Int>, runtime: AxolotyRuntime, transport: TestTransport
) async throws {
    #expect(try await receivePaced(numbers, runtime: runtime, transport: transport) == nil)
}

private extension ProtocolExecutor {
    /// Receives all frames while nothing else runs on the executor, so that the
    /// queue cannot drain in between.
    func receiveWhileHeld(_ frames: [RuntimeInboundFrame]) {
        let receive = transportReceiveHandler()
        for frame in frames { receive(frame) }
    }
}
