// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyProtocol
import AxolotyWire
import Foundation
import Testing
@testable import AxolotyProtocolTraceTestSupport

/// Returns from ``inject(_:traceID:sequence:)`` before the runtime receives
/// the frame, as every network carrier can.
private final class DeferredTraceTransport: RuntimeTraceCarrier, @unchecked Sendable {
    var capabilities: RuntimeTransportCapabilities { [] }
    private let lock = NSLock()
    private var receive: (@Sendable (RuntimeInboundFrame) -> Void)?

    func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
        lastWill _: RuntimeTransportLastWill?
    ) async throws(AxolotyError) {
        lock.withLock { self.receive = receive }
    }

    func setFailureHandler(_: @escaping @Sendable (RuntimeTransportFailure) -> Void) async {}
    func activateProfileInterest(namespace _: String) async throws(AxolotyError) {}
    func deactivateProfileInterest(namespace _: String) async throws(AxolotyError) {}
    func perform(_: RuntimeTransportEffect) async throws(AxolotyError) {}
    func setOutboundEffectsEnabled(_: Bool) {}

    func stop() async {
        lock.withLock { receive = nil }
    }

    func inject(_ frame: RuntimeInboundFrame, traceID _: String, sequence _: Int) async throws {
        let callback = lock.withLock { receive }
        Task {
            try? await Task.sleep(for: .milliseconds(20))
            callback?(frame)
        }
    }

    func classifyRoute(_ route: ByteSlice) -> ProtocolRouteClassification {
        let prefix = Array("external/".utf8)
        guard route.length >= prefix.count else { return .coaty }
        for index in prefix.indices where route.byte(at: index) != prefix[index] { return .coaty }
        return .external
    }
}

extension ProtocolTraceTests {
    /// A local operation emits its own transition event. The replay must not
    /// take that event for the receipt of the inbound frame that follows it.
    @Test("A frame that arrives after inject returns settles its own step")
    func lateInboundFrameSettlesItsOwnStep() async throws {
        let corpus = try ProtocolTraceCorpus.load()
        let deferred = RuntimeTraceReplayAdapter { DeferredTraceTransport() }
        for trace in corpus {
            let host = try await deferred.replay(trace)
            let device = try await StaticTraceReplayAdapter().replay(trace)
            #expect(host == device, "trace \(trace.id)")
        }
    }
}
