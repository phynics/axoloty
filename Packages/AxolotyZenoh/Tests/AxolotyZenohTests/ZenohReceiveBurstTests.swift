// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Foundation
import Testing

@_spi(AxolotyRuntimeAdapter) import Axoloty
import AxolotyWire
@testable import AxolotyZenoh
@testable import AxolotyProtocolTraceTestSupport

@Suite("Zenoh receive bursts", .timeLimit(.minutes(1)))
struct ZenohReceiveBurstTests {
    private static let route = "axoloty/1/burst/CHN:burst/00000000-0000-4000-8000-000000000001"

    @Test("a pump step passes on only as many frames as the runtime has room for")
    func pumpRespectsRoom() async throws {
        let session = RecordingZenohSession()
        let binding = try Self.makeBinding(session: session, pumpInterval: 60_000_000_000)
        let counters = RuntimeTransportDiagnostics()
        await binding.setDiagnostics(counters)
        let room = LockedRoom(3)
        await binding.setReceiveRoom { room.value }
        try await binding.start { _ in }
        try await binding.activateProfileInterest(namespace: "burst")
        for sequence in 0..<6 { Self.enqueue(sequence, in: session) }

        let first = binding.drainReceiveQueuesStep()
        #expect(first.frames.count == 3)
        #expect(first.isWaitingForRoom)

        room.value = 0
        let blocked = binding.drainReceiveQueuesStep()
        #expect(blocked.frames.isEmpty)
        #expect(blocked.isActive)
        #expect(blocked.isWaitingForRoom)

        room.value = 100
        let last = binding.drainReceiveQueuesStep()
        #expect(last.frames.count == 3)
        #expect(!last.isWaitingForRoom)
        #expect(counters.snapshot().receivedFrames == 6)
        await binding.stop()
    }

    @Test("a runtime survives a burst that is larger than its ingress queue")
    func runtimeSurvivesBurst() async throws {
        let session = RecordingZenohSession()
        let binding = try Self.makeBinding(session: session, pumpInterval: 1_000_000)
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "burst")
        let events = try builder.events(
            matching: .channel(identifier: "burst"), buffering: .dropOldest(capacity: 64)
        )
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: binding)
        try await runtime.start()
        let room = try #require(binding.stateLock.withLock { binding.receiveRoom })
        #expect(room() == 128)

        for sequence in 0..<1_000 { Self.enqueue(sequence, in: session) }

        // A slow reader can miss events, because the stream drops the oldest.
        var last = -1
        for await event in events {
            let sequence = Self.sequence(of: event)
            #expect(sequence > last)
            last = sequence
            if sequence == 999 { break }
        }
        #expect(last == 999)
        #expect(await runtime.state() == .running)
        #expect(await runtime.diagnosticsSnapshot().receivedFrames == 1_000)
        await runtime.stop()
    }

    @Test("a hosted runtime with unread events survives a burst")
    func hostedRuntimeWithUnreadEventsSurvivesBurst() async throws {
        let payloadLimit = 8_192
        let session = RecordingZenohSession()
        let binding = ZenohBinding(
            configuration: try ZenohBindingConfiguration(maximumPayloadBytes: payloadLimit),
            session: session,
            clock: { 0 },
            receivePumpIntervalNanoseconds: 1_000_000
        )
        let capacities = RuntimeCapacities(
            hosted: try RuntimeHostedLimits(maximumPayloadBytes: payloadLimit), base: try RuntimeCapacities()
        )
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "burst", capacities: capacities)
        // Nobody reads this stream during the burst. Its events do not use the
        // payloads that the runtime can hold for received messages.
        let unread = try builder.events(
            matching: .channel(identifier: "burst"), buffering: .dropOldest(capacity: 60)
        )
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: binding)
        try await runtime.start()
        let room = try #require(binding.stateLock.withLock { binding.receiveRoom })
        let idleRoom = room()

        for sequence in 0..<200 { Self.enqueue(sequence, in: session) }
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline, await runtime.state() == .running {
            if await runtime.diagnosticsSnapshot().receivedFrames == 200, room() == idleRoom { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(await runtime.state() == .running)
        #expect(await runtime.diagnosticsSnapshot().receivedFrames == 200)
        #expect(room() == idleRoom)
        var iterator = unread.makeAsyncIterator()
        #expect(await iterator.next().map(Self.sequence) == 140)
        await runtime.stop()
    }

    @Test("a full receive queue puts the runtime in reconnecting, and a reconnect restores it")
    func overflowIsRecoverable() async throws {
        let session = RecordingZenohSession()
        let binding = try Self.makeBinding(session: session, pumpInterval: 1_000_000)
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "burst")
        let events = try builder.events(matching: .channel(identifier: "burst"))
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: binding)
        try await runtime.start()

        // Subscription 1 is the first profile interest of the session. The runtime
        // drops what it has not handled when the loss arrives, so read 5 first.
        Self.enqueue(5, in: session)
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next().map(Self.sequence) == 5)
        session.enqueue(.result(.queueFull), for: 1)
        // This one is from after the gap.
        Self.enqueue(6, in: session)
        let deadline = ContinuousClock.now + .seconds(10)
        while await runtime.state() != .reconnecting, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await runtime.state() == .reconnecting)
        #expect(await runtime.diagnosticsSnapshot().receiveDrops == 1)

        await runtime.reconnect()
        #expect(await runtime.state() == .running)
        Self.enqueue(7, in: session)
        #expect(await iterator.next().map(Self.sequence) == 7)
        await runtime.stop()
    }

    private static func enqueue(_ sequence: Int, in session: RecordingZenohSession) {
        // CBOR for {"privateData":{"seq":256 + sequence}}. axoloty/1 refuses two
        // bytes for a number below 256.
        let number = 256 + sequence
        let payload: [UInt8] = [0xA1, 0x6B] + Array("privateData".utf8) + [0xA1, 0x63] + Array("seq".utf8)
            + [0x19, UInt8(number >> 8), UInt8(number & 0xFF)]
        session.enqueuePublication(route: route, payload: payload)
    }

    private static func sequence(of event: RuntimeEventValue) -> Int {
        event.value.suffix(2).reduce(0) { $0 << 8 | Int($1) } - 256
    }

    private static func makeBinding(
        session: RecordingZenohSession, pumpInterval: UInt64
    ) throws -> ZenohBinding {
        ZenohBinding(
            configuration: try ZenohBindingConfiguration(),
            session: session,
            clock: { 0 },
            receivePumpIntervalNanoseconds: pumpInterval
        )
    }
}

private final class LockedRoom: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Int

    init(_ value: Int) { storage = value }

    var value: Int {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}
#endif
