// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Foundation
import Testing

import Axoloty
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@testable import AxolotyZenoh
@testable import AxolotyZenohCore

@Suite("Zenoh receive pump")
struct ZenohBindingReceivePumpTests {
    @Test("copies and classifies queued profile and external frames at receive time")
    func copiesAndClassifiesFrames() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session, clock: { 1234 })
        let counters = RuntimeTransportDiagnostics()
        await binding.setDiagnostics(counters)
        let recorder = FrameRecorder()
        try await binding.start { recorder.append($0) }
        try await binding.activateProfileInterest(namespace: "node")
        let externalRoute = "legacy/source/value"
        try await binding.perform(.externalRouteActivated(transition(externalRoute)))
        let profileRoute = "axoloty/1/node/IOV/00000000-0000-4000-8000-000000000001"
        session.enqueue(.frame(PollFrameSource(key: Array(profileRoute.utf8), payload: [0, 1, 255])), for: 1)
        session.enqueue(.frame(PollFrameSource(key: Array(externalRoute.utf8), payload: [3, 4])), for: 3)

        binding.drainReceiveQueues()

        let frames = recorder.snapshot()
        #expect(frames.count == 2)
        #expect(frames.first == .profile(route: profileRoute, payload: [0, 1, 255], nowMS: 1234))
        #expect(frames.last == .externalIo(route: externalRoute, payload: [3, 4], nowMS: 1234))
        #expect(counters.snapshot().receivedFrames == 2)
        await binding.stop()
    }

    @Test("a full receive queue ends the session as a failure after the frames before it")
    func fullReceiveQueueIsAFailure() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)
        let counters = RuntimeTransportDiagnostics()
        await binding.setDiagnostics(counters)
        let failures = FailureRecorder()
        await binding.setFailureHandler { failures.append($0) }
        let recorder = FrameRecorder()
        try await binding.start { recorder.append($0) }
        try await binding.activateProfileInterest(namespace: "node")
        let route = "axoloty/1/node/IOV/00000000-0000-4000-8000-000000000001"
        session.enqueue(.frame(PollFrameSource(key: Array(route.utf8), payload: [1])), for: 1)
        session.enqueue(.result(.queueFull), for: 1)

        #expect(!binding.drainReceiveQueues())

        #expect(recorder.snapshot() == [.profile(route: route, payload: [1], nowMS: 0)])
        #expect(counters.snapshot().receiveDrops == 1)
        #expect(failures.snapshot().map(\.code) == [.capacityExceeded])
        await binding.stop()
    }

    @Test("a damaged frame counts as dropped, and the session goes on")
    func damagedFrameIsDropped() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)
        let counters = RuntimeTransportDiagnostics()
        await binding.setDiagnostics(counters)
        let failures = FailureRecorder()
        await binding.setFailureHandler { failures.append($0) }
        let recorder = FrameRecorder()
        try await binding.start { recorder.append($0) }
        try await binding.activateProfileInterest(namespace: "node")
        let route = "axoloty/1/node/IOV/00000000-0000-4000-8000-000000000001"
        session.enqueue(.result(.damagedFrame), for: 1)
        session.enqueue(.frame(PollFrameSource(key: Array(route.utf8), payload: [1])), for: 1)

        #expect(binding.drainReceiveQueues())

        #expect(recorder.snapshot() == [.profile(route: route, payload: [1], nowMS: 0)])
        #expect(counters.snapshot().receiveDrops == 1)
        #expect(failures.snapshot().isEmpty)
        await binding.stop()
    }

    @Test("consumes advisory notifications without delivering frames")
    func consumesDropNotifications() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)
        let counters = RuntimeTransportDiagnostics()
        await binding.setDiagnostics(counters)
        let recorder = FrameRecorder()
        try await binding.start { recorder.append($0) }
        try await binding.activateProfileInterest(namespace: "node")
        session.enqueue(.result(.frameTooLarge), for: 1)
        session.enqueue(.result(.unsupportedEncoding), for: 1)

        binding.drainReceiveQueues()

        #expect(recorder.snapshot().isEmpty)
        #expect(session.pollCount >= 3)
        #expect(counters.snapshot().receiveDrops == 0)
        #expect(counters.snapshot().oversizedSamples == 1)
        #expect(counters.snapshot().sessionOpens == 1)
        await binding.stop()
    }

    @Test("drops and counts frames above configured receive key and payload limits")
    func dropsFramesAboveConfiguredReceiveLimits() async throws {
        let session = RecordingZenohSession()
        let configuration = try ZenohBindingConfiguration(
            receiveKeyCapacity: 1,
            receivePayloadCapacity: 1
        )
        let binding = ZenohBinding(
            configuration: configuration,
            session: session,
            clock: { 0 },
            receivePumpIntervalNanoseconds: 60_000_000_000
        )
        let counters = RuntimeTransportDiagnostics()
        await binding.setDiagnostics(counters)
        let recorder = FrameRecorder()
        try await binding.start { recorder.append($0) }
        try await binding.perform(.externalRouteActivated(transition("x")))
        session.enqueue(.frame(PollFrameSource(key: Array("xx".utf8), payload: [1])), for: 1)
        session.enqueue(.frame(PollFrameSource(key: Array("x".utf8), payload: [1, 2])), for: 1)

        binding.drainReceiveQueues()

        #expect(recorder.snapshot().isEmpty)
        #expect(counters.snapshot().receivedFrames == 0)
        #expect(counters.snapshot().receiveDrops == 0)
        #expect(counters.snapshot().oversizedSamples == 2)
        await binding.stop()
    }

    @Test("forwards transport and closed-session poll failures")
    func forwardsPollFailures() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)
        let failures = FailureRecorder()
        await binding.setFailureHandler { failures.append($0) }
        try await binding.start { _ in }
        try await binding.activateProfileInterest(namespace: "node")
        session.enqueue(.result(.transportError), for: 1)

        #expect(!binding.drainReceiveQueues())
        session.enqueue(.result(.notOpen), for: 1)
        #expect(!binding.drainReceiveQueues())

        #expect(failures.snapshot() == [
            RuntimeTransportFailure(code: .brokerUnavailable, detail: "Zenoh receive poll failed in the Zenoh transport"),
            RuntimeTransportFailure(code: .notStarted, detail: "Zenoh receive poll requires an open Zenoh session"),
        ])
        await binding.stop()
    }

    @Test("owns copied buffers and joins the pump on stop")
    func ownsBuffersAndStops() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)
        let recorder = FrameRecorder()
        try await binding.start { recorder.append($0) }
        try await binding.perform(.externalRouteActivated(transition("legacy/value")))
        session.mutateQueuedBytesAfterPoll = true
        session.enqueue(.frame(PollFrameSource(key: Array("legacy/value".utf8), payload: [8, 9])), for: 1)

        binding.drainReceiveQueues()
        await binding.stop()
        let countAfterStop = session.pollCount
        binding.drainReceiveQueues()

        #expect(recorder.snapshot() == [.externalIo(route: "legacy/value", payload: [8, 9], nowMS: 0)])
        #expect(session.pollCount == countAfterStop)
        #expect(session.operations.last == .close)
    }

    @Test("bounds poll-batch bytes independently and gives small control frames round-robin progress")
    func boundsPollBatchBytesAndPreservesSmallProgress() async throws {
        let eightMiB = 8 * 1024 * 1024
        let session = RecordingZenohSession()
        let configuration = try ZenohBindingConfiguration(maximumPayloadBytes: eightMiB)
        let binding = ZenohBinding(
            configuration: configuration,
            session: session,
            clock: { 0 },
            receivePumpIntervalNanoseconds: 60_000_000_000
        )
        let recorder = FrameRecorder()
        try await binding.start { recorder.append($0) }
        try await binding.activateProfileInterest(namespace: "node")

        let largeRoute = "axoloty/1/node/CHN:bulk/00000000-0000-4000-8000-000000000001"
        let controlRoute = "axoloty/1/node/RTN/00000000-0000-4000-8000-000000000002/00000000-0000-4000-8000-000000000003"
        let largePayload = [UInt8](repeating: 0x2A, count: eightMiB)
        let smallPayload: [UInt8] = [0xA1, 0x61, 0x72, 0x01]

        // Subscription 1 is the 5-segment profile filter; subscription 2 is 6-segment.
        session.enqueue(.frame(PollFrameSource(key: Array(largeRoute.utf8), payload: largePayload)), for: 1)
        session.enqueue(.frame(PollFrameSource(key: Array(largeRoute.utf8), payload: largePayload)), for: 1)
        session.enqueue(.frame(PollFrameSource(key: Array(controlRoute.utf8), payload: smallPayload)), for: 2)

        // Step 1 starts at subscription 1, polls one 8 MiB frame, and stops at
        // the 8 MiB poll-batch ceiling with the round-robin cursor on subscription 2.
        let step1 = binding.drainReceiveQueuesStep()
        #expect(step1.isActive)
        #expect(step1.hasMoreQueuedWork)
        #expect(recorder.snapshot().count == 1)

        let retentionAfterStep1 = binding.retentionSnapshot()
        #expect(retentionAfterStep1.pollBatchFrames == 0)
        #expect(retentionAfterStep1.pollBatchBytes == 0)
        #expect(retentionAfterStep1.peakPollBatchBytes == eightMiB)

        // Step 2 starts at subscription 2 so the small control frame is
        // delivered immediately ahead of subscription 1's second 8 MiB frame.
        let step2 = binding.drainReceiveQueuesStep()
        #expect(step2.isActive)
        if step2.hasMoreQueuedWork {
            _ = binding.drainReceiveQueuesStep()
        }

        let delivered = recorder.snapshot()
        #expect(delivered.count == 3)
        let secondIsControl = delivered.dropFirst().first == .profile(route: controlRoute, payload: smallPayload, nowMS: 0)
        #expect(secondIsControl)
        let finalRetention = binding.retentionSnapshot()
        #expect(finalRetention.pollBatchFrames == 0)
        #expect(finalRetention.pollBatchBytes == 0)
        #expect(finalRetention.peakPollBatchBytes == eightMiB + smallPayload.count)
        await binding.stop()
    }

    private func makeBinding(
        session: any ZenohBindingSession,
        clock: @escaping @Sendable () -> UInt32 = { 0 }
    ) throws -> ZenohBinding {
        let configuration = try ZenohBindingConfiguration()
        return ZenohBinding(
            configuration: configuration,
            session: session,
            clock: clock,
            receivePumpIntervalNanoseconds: 60_000_000_000
        )
    }

    private func transition(_ route: String) throws(ProtocolError) -> OwnedExternalRouteTransition {
        try OwnedExternalRouteTransition(sourceID: .zero, actorID: .zero, route: Array(route.utf8))
    }
}

private final class FrameRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [RuntimeInboundFrame] = []

    func append(_ frame: RuntimeInboundFrame) {
        lock.withLock { frames.append(frame) }
    }

    func snapshot() -> [RuntimeInboundFrame] {
        lock.withLock { frames }
    }
}
#endif
