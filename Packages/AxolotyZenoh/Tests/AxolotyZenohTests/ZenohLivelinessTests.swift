// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
@_spi(AxolotyRuntimeAdapter) @testable import Axoloty
import AxolotyWire
@testable import AxolotyZenoh
import AxolotyZenohCore
import Synchronization
import Testing

/// What the binding declares, and how it reads the tokens of others (#1284).
@Suite("Zenoh liveliness")
struct ZenohLivelinessTests {
    private let session = RecordingZenohSession()
    private let now = NanosecondTestClock()
    private let host = RuntimeHostStart(
        sourceID: UUID16(parsing: "00000000-0000-4000-8000-0000000000AB")!, ownerEpoch: 2_147_483_647
    )

    @Test("the token precedes the subscriptions, once in each session")
    func declaresOncePerSession() async throws {
        session.links = ZenohLinkStatus()
        let binding = try makeBinding()
        await binding.setLiveliness(of: host) { _ in }
        try await binding.start(receive: { _ in }, lastWill: nil)
        try await binding.activateProfileInterest(namespace: "alive")
        try await binding.deactivateProfileInterest(namespace: "alive")
        try await binding.activateProfileInterest(namespace: "alive")
        let declarations: [RecordingZenohSession.Operation] = [
            .declareLiveliness("axoloty/1-live/alive/00000000-0000-4000-8000-0000000000ab/2147483647"),
            .watchLiveliness("axoloty/1-live/alive/*/*"),
        ]
        #expect(Array(session.operations.dropFirst().prefix(2)) == declarations)
        #expect(session.operations.filter(declarations.contains).count == 2)

        // A peer that is alone for 30 seconds opens a new session.
        let before = session.operations.count
        now.advance(by: ZenohBinding.defaultAloneLimitNanoseconds)
        await binding.openNewSession()
        let later = session.operations.dropFirst(before)
        #expect(later.first == .close)
        #expect(Array(later.dropFirst(2).prefix(2)) == declarations)

        await binding.stop()
        try await binding.start(receive: { _ in }, lastWill: nil)
        try await binding.activateProfileInterest(namespace: "alive")
        #expect(session.operations.filter(declarations.contains).count == 6)
        await binding.stop()
    }

    @Test("a runtime without presence declares nothing")
    func declaresNothing() async throws {
        let binding = try makeBinding()
        try await binding.start(receive: { _ in }, lastWill: nil)
        try await binding.activateProfileInterest(namespace: "alive")
        session.livelinessPolls = [.result(.queueFull)]
        #expect(binding.drainReceiveQueues())
        #expect(session.livelinessPolls.count == 1)
        #expect(!session.operations.contains(.watchLiveliness("axoloty/1-live/alive/*/*")))
        await binding.stop()
    }

    @Test("one poll reports all waiting changes and skips foreign keys")
    func reportsChanges() async throws {
        let recorder = Recorder()
        let binding = try makeBinding()
        await binding.setLiveliness(of: host) { recorder.append($0) }
        try await binding.start(receive: { _ in }, lastWill: nil)
        try await binding.activateProfileInterest(namespace: "alive")
        let key = "axoloty/1-live/alive/00000000-0000-4000-8000-0000000000ab/2147483647"
        session.livelinessPolls = [
            change(key, true),
            change("axoloty/1-live/alive/not-a-uuid/1", false),
            change("axoloty/1-live/alive/00000000-0000-4000-8000-0000000000ab/-1", false),
            change("axoloty/1-live/alive/00000000-0000-4000-8000-0000000000ab/4294967296", false),
            .result(.queueFull),
            change(key, false),
        ]
        #expect(binding.drainReceiveQueues())
        #expect(recorder.changes == [.appeared(host), .unknown, .disappeared(host)])
        #expect(session.livelinessPolls.isEmpty)
        await binding.stop()
    }

    private func change(_ key: String, _ isAlive: Bool) -> ZenohLivelinessPollResult {
        .change(key: Array(key.utf8), isAlive: isAlive)
    }

    private func makeBinding() throws -> ZenohBinding {
        let now = now
        return ZenohBinding(
            configuration: try ZenohBindingConfiguration(mode: .peer),
            session: session,
            clock: { 0 },
            receivePumpIntervalNanoseconds: 60_000_000_000,
            monotonicNowNanoseconds: { now.value }
        )
    }

    private final class Recorder: Sendable {
        private let state = Mutex<[RuntimeLivelinessChange]>([])
        var changes: [RuntimeLivelinessChange] { state.withLock { $0 } }
        func append(_ change: RuntimeLivelinessChange) { state.withLock { $0.append(change) } }
    }
}
#endif
