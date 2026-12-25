// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
@_spi(AxolotyRuntimeAdapter) @testable import Axoloty
import AxolotyProtocol
@testable import AxolotyZenoh
import AxolotyZenohCore
import Synchronization
import Testing

private let second: UInt64 = 1_000_000_000

@Suite("Zenoh links")
struct ZenohLinkTests {
    private let session = RecordingZenohSession()
    private let now = NanosecondTestClock()
    private let counters = RuntimeTransportDiagnostics()
    private let recorder = Recorder()

    @Test("a peer reports each change of its links and each new link")
    func peerReports() async throws {
        let binding = try await startBinding(mode: .peer)
        #expect(recorder.links.isEmpty)

        session.links = ZenohLinkStatus(count: 1, opened: 1)
        settle(binding)
        poll(binding)
        // One link was lost and another one opened between two polls.
        session.links = ZenohLinkStatus(count: 1, opened: 2, lost: 1)
        settle(binding)
        session.links = ZenohLinkStatus(count: 0, opened: 2, lost: 2)
        poll(binding)
        #expect(recorder.links == [
            RuntimeTransportLinks(count: 1, hasNewLink: true),
            RuntimeTransportLinks(count: 1, hasNewLink: true),
            RuntimeTransportLinks(count: 0, hasNewLink: false),
        ])
        #expect(recorder.failures.isEmpty)
        await binding.stop()
        #expect(recorder.links.count == 3)
    }

    @Test("a new link counts after 200 ms, and a lost one stops counting at once")
    func newLinkSettles() async throws {
        let binding = try await startBinding(mode: .peer)
        session.links = ZenohLinkStatus(count: 1, opened: 1)
        poll(binding)
        now.advance(by: 199_000_000)
        poll(binding)
        #expect(recorder.links.isEmpty)
        now.advance(by: 1_000_000)
        poll(binding)
        #expect(recorder.links == [RuntimeTransportLinks(count: 1, hasNewLink: true)])

        // All links are lost while two of them are new.
        session.links = ZenohLinkStatus(count: 3, opened: 3)
        poll(binding)
        #expect(recorder.links.count == 1)
        session.links = ZenohLinkStatus(count: 0, opened: 3, lost: 3)
        poll(binding)
        #expect(recorder.links.last == RuntimeTransportLinks(count: 0, hasNewLink: false))
        settle(binding)
        #expect(recorder.links.count == 2)
        await binding.stop()
    }

    @Test("links that exist when the session opens are new, and a stop ends them")
    func linksAtStart() async throws {
        session.links = ZenohLinkStatus(count: 2)
        let binding = try await startBinding(mode: .router)
        settle(binding)
        #expect(recorder.links == [RuntimeTransportLinks(count: 2, hasNewLink: true)])
        await binding.stop()
        #expect(recorder.links.last == RuntimeTransportLinks(count: 0, hasNewLink: false))
    }

    @Test("a client reports only a router that replaced another one at once as new")
    func clientReports() async throws {
        session.links = ZenohLinkStatus(count: 1)
        session.connectedRouters = 1
        let binding = try await startBinding(mode: .client)
        settle(binding)
        #expect(recorder.links == [RuntimeTransportLinks(count: 1, hasNewLink: false)])

        session.lostRouters = 1
        session.links = ZenohLinkStatus(count: 1, opened: 1, lost: 1)
        settle(binding)
        #expect(recorder.links.last == RuntimeTransportLinks(count: 1, hasNewLink: true))

        // The runtime announces its objects itself after a reported loss.
        session.lostRouters = 2
        session.connectedRouters = 0
        session.links = ZenohLinkStatus(count: 0, opened: 1, lost: 2)
        poll(binding)
        now.advance(by: second)
        poll(binding)
        #expect(recorder.failures == [.brokerUnavailable])
        session.connectedRouters = 1
        session.links = ZenohLinkStatus(count: 1, opened: 2, lost: 2)
        settle(binding)
        #expect(recorder.links.last == RuntimeTransportLinks(count: 1, hasNewLink: false))
        await binding.stop()
    }

    @Test("a peer counts possible loss for a lost link, but not while it is alone")
    func peerLoss() async throws {
        let binding = try await startBinding(mode: .peer)
        try await publish(4, on: binding)
        session.links = ZenohLinkStatus(count: 2, opened: 2)
        poll(binding)
        try await publish(3, on: binding)
        session.links = ZenohLinkStatus(count: 1, opened: 2, lost: 1)
        poll(binding)
        #expect(counters.snapshot().possiblyLostFrames == 3)
        try await publish(2, on: binding)
        #expect(counters.snapshot().possiblyLostFrames == 3)
        session.links = ZenohLinkStatus(count: 0, opened: 2, lost: 2)
        poll(binding)
        #expect(counters.snapshot().possiblyLostFrames == 5)
        try await publish(1, on: binding)
        await binding.stop()
        #expect(counters.snapshot().possiblyLostFrames == 5)
        #expect(recorder.failures.isEmpty)
    }

    @Test("a multicast peer without links opens a new session every 30 seconds")
    func newSession() async throws {
        session.links = ZenohLinkStatus()
        let binding = try await startBinding(mode: .peer)
        try await binding.activateProfileInterest(namespace: "links")
        let route = Array("external/links".utf8)
        try await binding.perform(.externalRouteActivated(
            OwnedExternalRouteTransition(sourceID: .zero, actorID: .zero, route: route)
        ))
        let before = session.operations.count

        now.advance(by: 29 * second)
        #expect(!binding.drainReceiveQueuesStep().needsNewSession)
        now.advance(by: second)
        #expect(binding.drainReceiveQueuesStep().needsNewSession)
        await binding.openNewSession()
        let operations = session.operations.dropFirst(before)
        #expect(operations.first == .close)
        #expect(operations.contains(.open([], mode: .peer, multicastScoutingEnabled: true)))
        let routes = operations.compactMap { operation -> [UInt8]? in
            guard case .subscribe(let route, _) = operation else { return nil }
            return route
        }
        #expect(routes == ZenohBindingSupport.profileInterestRoutes(namespace: "links").map { Array($0.utf8) } + [route])
        #expect(counters.snapshot().reconnects == 1)
        #expect(recorder.failures.isEmpty)

        #expect(!binding.drainReceiveQueuesStep().needsNewSession)
        now.advance(by: 30 * second)
        #expect(binding.drainReceiveQueuesStep().needsNewSession)
        // A link that appears first makes the new session unnecessary.
        session.links = ZenohLinkStatus(count: 1, opened: 1)
        let count = session.operations.count
        await binding.openNewSession()
        #expect(session.operations.count == count)
        await binding.stop()
    }

    @Test("a host whose new session does not open keeps running and tries again")
    func newSessionFails() async throws {
        session.links = ZenohLinkStatus()
        let binding = try await startBinding(mode: .peer)
        try await binding.activateProfileInterest(namespace: "links")
        now.advance(by: 30 * second)
        session.openResult = .transportError
        await binding.openNewSession()
        #expect(counters.snapshot().sessionFailures == 1)
        let failed = session.operations.count

        // Nobody is linked, so the message reaches nobody. A route is noted.
        try await publish(1, on: binding)
        let route = Array("external/links".utf8)
        try await binding.perform(.externalRouteActivated(
            OwnedExternalRouteTransition(sourceID: .zero, actorID: .zero, route: route)
        ))
        #expect(binding.drainReceiveQueuesStep().isActive)
        #expect(session.operations.count == failed)

        now.advance(by: 29 * second)
        #expect(!binding.drainReceiveQueuesStep().needsNewSession)
        now.advance(by: second)
        #expect(binding.drainReceiveQueuesStep().needsNewSession)
        session.openResult = .success
        await binding.openNewSession()
        let routes = session.operations.dropFirst(failed).compactMap { operation -> [UInt8]? in
            guard case .subscribe(let route, _) = operation else { return nil }
            return route
        }
        #expect(routes == ZenohBindingSupport.profileInterestRoutes(namespace: "links").map { Array($0.utf8) } + [route])
        #expect(recorder.failures.isEmpty)
        #expect(counters.snapshot().possiblyLostFrames == 0)
        await binding.stop()
    }

    @Test("a host can stop while its new session does not open")
    func stopWithoutSession() async throws {
        session.links = ZenohLinkStatus()
        let binding = try await startBinding(mode: .peer)
        try await binding.activateProfileInterest(namespace: "links")
        now.advance(by: 30 * second)
        session.openResult = .transportError
        await binding.openNewSession()
        let failed = session.operations.count
        try await binding.deactivateProfileInterest(namespace: "links")
        await binding.stop()
        #expect(session.operations.count == failed)

        session.openResult = .success
        try await binding.start(receive: { _ in }, lastWill: nil)
        try await binding.activateProfileInterest(namespace: "links")
        await binding.stop()
        #expect(recorder.failures.isEmpty)
    }

    @Test("links that keep appearing do not hold back earlier ones")
    func steadyNewLinks() async throws {
        let binding = try await startBinding(mode: .peer)
        for index in 1...5 {
            session.links = ZenohLinkStatus(count: UInt32(index), opened: UInt32(index))
            poll(binding)
            now.advance(by: 100_000_000)
        }
        poll(binding)
        #expect(recorder.links == (1...4).map { RuntimeTransportLinks(count: $0, hasNewLink: true) })
        await binding.stop()
    }

    @Test("a peer counts a publication that waited while its only link was lost")
    func linkLostDuringAPublication() async throws {
        let binding = try await startBinding(mode: .peer)
        session.links = ZenohLinkStatus(count: 1, opened: 1)
        poll(binding)
        let gate = session.holdNextPublication()
        async let waiting: Void = publish(1, on: binding)
        #expect(await gate.waitUntilEntered())
        session.links = ZenohLinkStatus(count: 0, opened: 1, lost: 1)
        poll(binding)
        gate.release()
        try await waiting
        #expect(counters.snapshot().possiblyLostFrames == 1)
        await binding.stop()
    }

    @Test("a peer counts a link that is lost just before the stop")
    func linkLostBeforeStop() async throws {
        let binding = try await startBinding(mode: .peer)
        session.links = ZenohLinkStatus(count: 1, opened: 1)
        poll(binding)
        try await publish(2, on: binding)
        session.links = ZenohLinkStatus(count: 0, opened: 1, lost: 1)
        await binding.stop()
        #expect(counters.snapshot().possiblyLostFrames == 2)
    }

    @Test("a host that does not use multicast keeps its session", arguments: [ZenohBindingMode.client, .peer, .router])
    func keepsSession(mode: ZenohBindingMode) async throws {
        session.links = ZenohLinkStatus()
        let binding = try await startBinding(mode: mode, multicast: false)
        now.advance(by: 100 * second)
        #expect(!binding.drainReceiveQueuesStep().needsNewSession)
        await binding.stop()
    }

    private func startBinding(mode: ZenohBindingMode, multicast: Bool? = nil) async throws -> ZenohBinding {
        let now = now
        let binding = ZenohBinding(
            configuration: try ZenohBindingConfiguration(
                mode: mode, listenEndpoints: mode == .router ? ["tcp/127.0.0.1:7447"] : [],
                multicastScoutingEnabled: multicast
            ),
            session: session,
            clock: { 0 },
            receivePumpIntervalNanoseconds: 60 * second,
            monotonicNowNanoseconds: { now.value },
            routerLossDebounceNanoseconds: second
        )
        await binding.setDiagnostics(counters)
        await binding.setLinkHandler { [recorder] in recorder.append($0) }
        await binding.setFailureHandler { [recorder] in recorder.append($0.code) }
        try await binding.start(receive: { _ in }, lastWill: nil)
        return binding
    }

    private func poll(_ binding: ZenohBinding) { _ = binding.drainReceiveQueues() }

    /// Polls before and after the time in which a new link does not count yet.
    private func settle(_ binding: ZenohBinding) {
        poll(binding)
        now.advance(by: ZenohBinding.linkSettleNanoseconds)
        poll(binding)
    }

    private func publish(_ count: Int, on binding: ZenohBinding) async throws {
        for _ in 0 ..< count {
            try await binding.perform(.publish(RuntimeOutboundMessage(
                route: "axoloty/1/links/CHN:n/00000000-0000-4000-8000-000000000001", payload: [0xA0]
            )))
        }
    }

    private final class Recorder: Sendable {
        private let state = Mutex<([RuntimeTransportLinks], [AxolotyError.RuntimeErrorCode])>(([], []))
        var links: [RuntimeTransportLinks] { state.withLock { $0.0 } }
        var failures: [AxolotyError.RuntimeErrorCode] { state.withLock { $0.1 } }
        func append(_ links: RuntimeTransportLinks) { state.withLock { $0.0.append(links) } }
        func append(_ code: AxolotyError.RuntimeErrorCode) { state.withLock { $0.1.append(code) } }
    }
}
#endif
