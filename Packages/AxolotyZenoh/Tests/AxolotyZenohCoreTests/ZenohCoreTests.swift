// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Testing

import CAxolotyZenoh
import CAxolotyZenohTestSupport
import AxolotyWire
@testable import AxolotyZenohCore

/// Public Core seam tests share the process-wide, unlocked C session registry.
@Suite("Axoloty Zenoh Core", .serialized)
struct AxolotyZenohCoreTests {
    @Test("every C result maps to a distinct Swift result")
    func exhaustiveResultTranslation() {
        let cases: [(axoloty_zenoh_result_t, ZenohResult)] = [
            (AXOLOTY_ZENOH_OK, .success),
            (AXOLOTY_ZENOH_INVALID_ARGUMENT, .invalidArgument),
            (AXOLOTY_ZENOH_NOT_OPEN, .notOpen),
            (AXOLOTY_ZENOH_CAPACITY_EXCEEDED, .capacityExceeded),
            (AXOLOTY_ZENOH_TRANSPORT_ERROR, .transportError),
            (AXOLOTY_ZENOH_QUEUE_EMPTY, .queueEmpty),
            (AXOLOTY_ZENOH_QUEUE_FULL, .queueFull),
            (AXOLOTY_ZENOH_FRAME_TOO_LARGE, .frameTooLarge),
            (AXOLOTY_ZENOH_UNSUPPORTED_ENCODING, .unsupportedEncoding),
            (AXOLOTY_ZENOH_DAMAGED_FRAME, .damagedFrame),
        ]

        for (cResult, expected) in cases {
            #expect(ZenohResult(cResult: cResult) == expected)
        }
        for left in cases.indices {
            for right in cases.indices where right > left {
                #expect(cases[left].1 != cases[right].1)
            }
        }
    }

    @Test("open, publish, and close use the synchronous borrowed-byte API")
    func sessionLifecycleAndPublish() {
        var session = ZenohSession()
        #expect(session.open(configuration: ZenohConfiguration(mode: .peer)) == .success)
        #expect(session.open(configuration: ZenohConfiguration(mode: .peer)) == .invalidArgument)

        let published = withSlice("axoloty/core/publish") { key in
            withSlice("payload") { payload in
                session.publish(key: key, payload: payload)
            }
        }
        #expect(published == .success)

        let oversized = withSlice("x") { key in
            let payload = ByteSlice(bytes: UnsafePointer<UInt8>(bitPattern: 1)!, length: 2049)
            return session.publish(key: key, payload: payload)
        }
        #expect(oversized == .invalidArgument)
        #expect(session.close() == .success)
        #expect(session.close() == .notOpen)
        #expect(session.publish(key: .empty, payload: .empty) == .notOpen)
    }

    @Test("connected-router query reports zero and preserves closed-session failure")
    func connectedRouterCount() {
        var session = ZenohSession()
        #expect(session.open(configuration: ZenohConfiguration(mode: .peer)) == .success)
        #expect(session.connectedRouterCount() == .count(0))
        #expect(session.lostRouterCount() == 0)
        #expect(session.close() == .success)
        #expect(session.connectedRouterCount() == .failure(.notOpen))
        #expect(session.lostRouterCount() == 0)
    }

    @Test("poll replaces both borrowed prefixes and preserves owned snapshots")
    func pollsFrameIntoStorage() async throws {
        var receiver = ZenohSession()
        let configuration = ZenohConfiguration(mode: .peer, multicastScoutingEnabled: true)
        #expect(receiver.open(configuration: configuration) == .success)
        let subscriptionResult = withSlice("axoloty/1/core/reuse/**") { receiver.subscribe(key: $0) }
        guard case let .subscribed(subscription) = subscriptionResult else {
            Issue.record("Could not declare the Core test subscription")
            #expect(receiver.close() == .success)
            return
        }

        guard let publisher = axoloty_zenoh_test_publisher_open() else {
            Issue.record("Could not open the local Zenoh test publisher")
            #expect(receiver.close() == .success)
            return
        }
        defer { axoloty_zenoh_test_publisher_close(publisher) }

        try await Task.sleep(for: .milliseconds(250))
        let key = Array("axoloty/1/core/reuse/frame".utf8)
        let fullKey = key + [UInt8](repeating: 0x61, count: ZenohFrameStorage.keyCapacity - key.count)
        let fullPayload = [UInt8](repeating: 0xA5, count: ZenohFrameStorage.payloadCapacity)
        let binary: [UInt8] = [0x00, 0x41, 0x80, 0xFF]
        let cases: [(key: [UInt8], payload: [UInt8], failure: ZenohResult?)] = [
            (fullKey, fullPayload, nil),
            (key, binary, nil),
            (key, fullPayload + [0], .frameTooLarge),
            (fullKey + [0x61], binary, .frameTooLarge),
            (key, binary, .damagedFrame),
            (key, [], nil),
        ]
        var storage = ZenohFrameStorage()
        var snapshots: [([UInt8], [UInt8])] = []
        for sample in cases {
            let putResult: Int32
            if sample.failure == .damagedFrame {
                let truncated = Array("AXC1".utf8)
                putResult = axoloty_zenoh_test_publisher_put_with_attachment(
                    publisher, sample.key, sample.key.count, sample.payload, sample.payload.count,
                    truncated, truncated.count
                )
            } else {
                putResult = axoloty_zenoh_test_publisher_put(
                    publisher, sample.key, sample.key.count, sample.payload, sample.payload.count
                )
            }
            try #require(putResult == 0)
            var result = receiver.poll(from: subscription, into: &storage)
            for _ in 0..<200 where result == .result(.queueEmpty) {
                try await Task.sleep(for: .milliseconds(10))
                result = receiver.poll(from: subscription, into: &storage)
            }
            if let failure = sample.failure {
                #expect(result == .result(failure))
                #expect(storage.storedKeyLength == 0)
                #expect(storage.storedPayloadLength == 0)
                #expect(storage.withKeyBytes { $0.length } == 0)
                #expect(storage.withPayloadBytes { $0.length } == 0)
                continue
            }
            let frame = ZenohFrame(keyLength: sample.key.count, payloadLength: sample.payload.count)
            try #require(result == .frame(frame))
            #expect(storage.storedKeyLength == sample.key.count)
            #expect(storage.storedPayloadLength == sample.payload.count)
            let accepted = storage.withKeyBytes { storedKey in
                storage.withPayloadBytes { storedPayload in
                    #expect(storedKey.byte(at: sample.key.count) == nil)
                    #expect(storedPayload.byte(at: sample.payload.count) == nil)
                    snapshots.append((storedKey.ownedBytes(), storedPayload.ownedBytes()))
                    // Reject the first visit. The next poll must still replace both prefixes.
                    return snapshots.count != 1
                }
            }
            #expect(accepted == (sample.key != fullKey))
        }
        storage.release()
        try #require(snapshots.count == 3)
        #expect(snapshots[0].0 == fullKey)
        #expect(snapshots[0].1 == fullPayload)
        #expect(snapshots[1].0 == key)
        #expect(snapshots[1].1 == binary)
        #expect(snapshots[2].0 == key)
        #expect(snapshots[2].1.isEmpty)
        #expect(receiver.unsubscribe(subscription) == .success)
        #expect(receiver.close() == .success)
    }

    @Test("receive admits a sample labelled with a non-CBOR encoding")
    func admitsAdvisoryEncoding() async throws {
        var receiver = ZenohSession()
        let configuration = ZenohConfiguration(mode: .peer, multicastScoutingEnabled: true)
        #expect(receiver.open(configuration: configuration) == .success)
        let subscriptionResult = withSlice("axoloty/1/core/**") { receiver.subscribe(key: $0) }
        guard case let .subscribed(subscription) = subscriptionResult else {
            Issue.record("Could not declare the Core encoding subscription")
            #expect(receiver.close() == .success)
            return
        }

        guard let publisher = axoloty_zenoh_test_publisher_open() else {
            Issue.record("Could not open the local Zenoh test publisher")
            #expect(receiver.close() == .success)
            return
        }
        defer { axoloty_zenoh_test_publisher_close(publisher) }

        try await Task.sleep(for: .milliseconds(250))
        let key = Array("axoloty/1/core/ADV/00000000-0000-4000-8000-000000000001".utf8)
        let payload: [UInt8] = [0x00, 0x41, 0x80, 0xFF]

        let jsonPut = key.withUnsafeBufferPointer { keyBuffer in
            payload.withUnsafeBufferPointer { payloadBuffer in
                axoloty_zenoh_test_publisher_put_json(
                    publisher,
                    keyBuffer.baseAddress,
                    keyBuffer.count,
                    payloadBuffer.baseAddress,
                    payloadBuffer.count
                )
            }
        }
        #expect(jsonPut == 0)

        var storage = ZenohFrameStorage()
        var pollResult = receiver.poll(from: subscription, into: &storage)
        for _ in 0..<200 where pollResult == .result(.queueEmpty) {
            try await Task.sleep(for: .milliseconds(10))
            pollResult = receiver.poll(from: subscription, into: &storage)
        }
        // The Zenoh `Encoding` hint is advisory: the frame is delivered
        // unchanged and is decoded by route.
        #expect(pollResult == .frame(ZenohFrame(keyLength: key.count, payloadLength: payload.count)))

        // The non-CBOR label is still reported once as a diagnostic.
        var advisoryReported = false
        for _ in 0..<10 {
            let next = receiver.poll(from: subscription, into: &storage)
            if next == .result(.unsupportedEncoding) {
                advisoryReported = true
                break
            }
            if next == .result(.queueEmpty) { break }
        }
        #expect(advisoryReported)
        #expect(receiver.unsubscribe(subscription) == .success)
        #expect(receiver.close() == .success)
    }

    @Test("a borrowed session can poll")
    func borrowedPoll() {
        // The binding polls while another thread publishes with the same session.
        func poll(
            _ session: borrowing ZenohSession, from subscription: ZenohSubscription, into storage: inout ZenohFrameStorage
        ) -> ZenohPollResult {
            session.poll(from: subscription, into: &storage)
        }
        var session = ZenohSession()
        #expect(session.open(configuration: ZenohConfiguration(mode: .peer)) == .success)
        guard case let .subscribed(subscription) = withSlice("axoloty/core/borrowed", { session.subscribe(key: $0) }) else {
            Issue.record("the subscription was refused")
            return
        }
        var storage = ZenohFrameStorage()
        #expect(poll(session, from: subscription, into: &storage) == .result(.queueEmpty))
        #expect(session.close() == .success)
    }

    @Test("storage capacities match default receive bounds without inline payload slots and reject oversized publish views")
    func fixedStorageBounds() {
        #expect(MemoryLayout<ZenohFrameStorage>.size < ZenohFrameStorage.payloadCapacity)
        #expect(ZenohFrameStorage.keyCapacity == Int(AXOLOTY_ZENOH_MAX_KEY_BYTES))
        #expect(ZenohFrameStorage.payloadCapacity == Int(AXOLOTY_ZENOH_MAX_PAYLOAD_BYTES))

        var session = ZenohSession()
        #expect(session.open(configuration: ZenohConfiguration(mode: .peer)) == .success)
        let result = withSlice("axoloty/core/bounds") { key in
            let tooLong = ByteSlice(bytes: UnsafePointer<UInt8>(bitPattern: 1)!, length: 2049)
            return session.publish(key: key, payload: tooLong)
        }
        #expect(result == .invalidArgument)
        #expect(session.close() == .success)
    }

    @Test("dropping a session releases its façade slot")
    func droppedSessionClosesHandle() {
        do {
            var session = ZenohSession()
            #expect(session.open(configuration: ZenohConfiguration(mode: .peer)) == .success)
        }

        var replacement = ZenohSession()
        #expect(replacement.open(configuration: ZenohConfiguration(mode: .peer)) == .success)
        #expect(replacement.close() == .success)
    }

    @Test("router mode needs a listen endpoint, and a used address fails the open")
    func routerModeListens() {
        var session = ZenohSession()
        var configuration = ZenohConfiguration(mode: .router)
        #expect(session.open(configuration: configuration) == .invalidArgument)

        configuration.listenEndpoints = ["tcp/127.0.0.1:37447"]
        #expect(session.open(configuration: configuration) == .success)
        var second = ZenohSession()
        #expect(second.open(configuration: configuration) == .transportError)
        #expect(session.close() == .success)
        #expect(second.open(configuration: configuration) == .success)
        #expect(second.close() == .success)
    }

    @Test("a session sees the token of another one, also an earlier one, until that session closes")
    func liveliness() async throws {
        var first = ZenohSession()
        var second = ZenohSession()
        #expect(first.declareLiveliness(key: literal("axoloty/core/alive/1")) == .notOpen)
        #expect(first.pollLiveliness() == .result(.notOpen))
        let configuration = ZenohConfiguration(mode: .peer, multicastScoutingEnabled: true)
        #expect(first.open(configuration: configuration) == .success)
        #expect(first.pollLiveliness() == .result(.queueEmpty))
        #expect(first.declareLiveliness(key: literal("axoloty//alive")) == .invalidArgument)
        #expect(first.declareLiveliness(key: literal("axoloty/core/alive/1")) == .success)
        #expect(first.declareLiveliness(key: literal("axoloty/core/alive/2")) == .capacityExceeded)

        #expect(second.open(configuration: configuration) == .success)
        #expect(second.watchLiveliness(key: literal("axoloty/core/alive/*")) == .success)
        #expect(second.watchLiveliness(key: literal("axoloty/core/alive/*")) == .capacityExceeded)
        let key = Array("axoloty/core/alive/1".utf8)
        #expect(await nextLivelinessChange(second) == .change(key: key, isAlive: true))
        #expect(first.close() == .success)
        #expect(await nextLivelinessChange(second) == .change(key: key, isAlive: false))

        // The slot of a closed session starts again without a token.
        #expect(first.open(configuration: configuration) == .success)
        #expect(first.declareLiveliness(key: literal("axoloty/core/alive/2")) == .success)
        let laterKey = Array("axoloty/core/alive/2".utf8)
        #expect(await nextLivelinessChange(second) == .change(key: laterKey, isAlive: true))
        #expect(first.close() == .success)
        #expect(second.close() == .success)
        #expect(second.open(configuration: configuration) == .success)
        #expect(second.pollLiveliness() == .result(.queueEmpty))
        #expect(second.close() == .success)
    }

    @Test("too many waiting liveliness changes are reported as lost, and later ones arrive")
    func livelinessOverflow() async throws {
        var session = ZenohSession()
        #expect(session.open(configuration: ZenohConfiguration(mode: .peer, multicastScoutingEnabled: true)) == .success)
        #expect(session.watchLiveliness(key: literal("axoloty/core/overflow")) == .success)
        guard let publisher = axoloty_zenoh_test_publisher_open() else {
            Issue.record("Could not open the local Zenoh test publisher")
            return
        }
        defer { axoloty_zenoh_test_publisher_close(publisher) }
        let key = Array("axoloty/core/overflow".utf8)
        try await Task.sleep(for: .milliseconds(250))
        // Each time gives two changes, and 512 fit.
        #expect(axoloty_zenoh_test_publisher_toggle_liveliness(publisher, key, key.count, 400) == 0)
        try await Task.sleep(for: .seconds(1))
        #expect(session.pollLiveliness() == .result(.queueFull))
        #expect(session.pollLiveliness() == .result(.queueEmpty))
        #expect(axoloty_zenoh_test_publisher_toggle_liveliness(publisher, key, key.count, 1) == 0)
        #expect(await nextLivelinessChange(session) == .change(key: key, isAlive: true))
        #expect(await nextLivelinessChange(session) == .change(key: key, isAlive: false))
        #expect(session.close() == .success)
    }

    /// Waits up to five seconds for a change.
    private func nextLivelinessChange(_ session: borrowing ZenohSession) async -> ZenohLivelinessPollResult {
        for _ in 0..<500 {
            let result = session.pollLiveliness()
            if result != .result(.queueEmpty) { return result }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return .result(.queueEmpty)
    }

    @Test("a session refuses endpoint lists outside its bounds")
    func endpointListBounds() {
        func result(mode: ZenohMode, further: [String] = [], listen: [String] = []) -> ZenohResult {
            var session = ZenohSession()
            var configuration = ZenohConfiguration(mode: mode)
            configuration.furtherConnectEndpoints = further
            configuration.listenEndpoints = listen
            return session.open(configuration: configuration)
        }
        #expect(result(mode: .client, listen: ["tcp/127.0.0.1:0"]) == .invalidArgument)
        #expect(result(mode: .peer, listen: [""]) == .invalidArgument)
        #expect(result(mode: .peer, listen: ["tcp/\"x\":1"]) == .invalidArgument)
        #expect(result(mode: .peer, listen: Array(repeating: "tcp/127.0.0.1:0", count: 5)) == .invalidArgument)
        #expect(result(mode: .peer, further: Array(repeating: "tcp/127.0.0.1:1", count: 4)) == .invalidArgument)
        #expect(result(mode: .peer, listen: ["tcp/127.0.0.1:0", "tcp/[::1]:0"]) == .success)
    }

    @Test("concurrent session opens and closes protect registry slots")
    func concurrentSessionOpenAndCloseProtectRegistrySlots() async {
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    var session = ZenohSession()
                    let openResult = session.open(
                        configuration: ZenohConfiguration(mode: .peer, multicastScoutingEnabled: false)
                    )
                    guard openResult == .success else {
                        return openResult == .capacityExceeded
                    }
                    let published = withSlice("axoloty/core/concurrent") { key in
                        withSlice("ok") { payload in
                            session.publish(key: key, payload: payload)
                        }
                    }
                    let closed = session.close()
                    return published == .success && closed == .success
                }
            }
            for await ok in group {
                #expect(ok)
            }
        }

        // All four registry slots remain reusable after concurrent churn.
        var s0 = ZenohSession()
        var s1 = ZenohSession()
        var s2 = ZenohSession()
        var s3 = ZenohSession()
        var overflow = ZenohSession()
        let config = ZenohConfiguration(mode: .peer, multicastScoutingEnabled: false)
        #expect(s0.open(configuration: config) == .success)
        #expect(s1.open(configuration: config) == .success)
        #expect(s2.open(configuration: config) == .success)
        #expect(s3.open(configuration: config) == .success)
        #expect(overflow.open(configuration: config) == .capacityExceeded)
        #expect(s0.close() == .success)
        #expect(s1.close() == .success)
        #expect(s2.close() == .success)
        #expect(s3.close() == .success)
    }

    private func literal(_ value: StaticString) -> ByteSlice {
        ByteSlice(bytes: value.utf8Start, length: value.utf8CodeUnitCount)
    }

    private func withSlice<R>(_ value: StaticString, _ body: (ByteSlice) -> R) -> R {
        body(ByteSlice(bytes: value.utf8Start, length: value.utf8CodeUnitCount))
    }

    @Test("hosted 8 MiB limit accepts exact frames, rejects +1 byte, and releases C allocations on poll")
    func hosted8MiBOwnershipAndBounds() async throws {
        try await exerciseHostedCoreRoundTrip(limit: 8 * 1024 * 1024)
    }

    @Test("hosted 64 MiB reference limit accepts exact frames, rejects +1 byte, and releases after close")
    func hosted64MiBReferenceAndPostCloseRelease() async throws {
        try await exerciseHostedCoreRoundTrip(limit: ZenohFrameStorage.hostedReferencePayloadCapacity)
    }

    @Test("unsubscribe and close release unpolled actual-length C sample allocations")
    func unsubscribeAndCloseReleaseUnpolledSamples() async throws {
        let initial = ZenohSession.processAllocationStats()
        #expect(initial.activeAllocations == 0)
        #expect(initial.activeAllocatedBytes == 0)

        var receiver = ZenohSession()
        let config = ZenohConfiguration(
            mode: .peer,
            multicastScoutingEnabled: true,
            maximumPayloadBytes: 8 * 1024 * 1024
        )
        #expect(receiver.open(configuration: config) == .success)
        let sub1Result = withSlice("axoloty/core/cleanup/one/**") { receiver.subscribe(key: $0) }
        let sub2Result = withSlice("axoloty/core/cleanup/two/**") { receiver.subscribe(key: $0) }
        guard case let .subscribed(sub1) = sub1Result,
              case let .subscribed(sub2) = sub2Result else {
            Issue.record("Could not declare cleanup subscriptions")
            _ = receiver.close()
            return
        }

        guard let publisher = axoloty_zenoh_test_publisher_open() else {
            Issue.record("Could not open test publisher")
            _ = receiver.close()
            return
        }
        defer { axoloty_zenoh_test_publisher_close(publisher) }

        let ping1 = Array("axoloty/core/cleanup/one/ping".utf8)
        let ping2 = Array("axoloty/core/cleanup/two/ping".utf8)
        let pingByte: [UInt8] = [0x01]
        var sub1Matched = false
        var sub2Matched = false
        let readyDeadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < readyDeadline, !(sub1Matched && sub2Matched) {
            if !sub1Matched {
                ping1.withUnsafeBufferPointer { kb in
                    pingByte.withUnsafeBufferPointer { pb in
                        _ = axoloty_zenoh_test_publisher_put(publisher, kb.baseAddress, kb.count, pb.baseAddress, pb.count)
                    }
                }
                var tmp = ZenohFrameStorage()
                if case .frame = receiver.poll(from: sub1, into: &tmp) {
                    sub1Matched = true
                }
            }
            if !sub2Matched {
                ping2.withUnsafeBufferPointer { kb in
                    pingByte.withUnsafeBufferPointer { pb in
                        _ = axoloty_zenoh_test_publisher_put(publisher, kb.baseAddress, kb.count, pb.baseAddress, pb.count)
                    }
                }
                var tmp = ZenohFrameStorage()
                if case .frame = receiver.poll(from: sub2, into: &tmp) {
                    sub2Matched = true
                }
            }
            if !(sub1Matched && sub2Matched) {
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        #expect(sub1Matched && sub2Matched)
        for subscription in [sub1, sub2] {
            while true {
                var tmp = ZenohFrameStorage()
                if receiver.poll(from: subscription, into: &tmp) == .result(.queueEmpty) { break }
            }
        }

        let key1 = Array("axoloty/core/cleanup/one/data".utf8)
        let key2 = Array("axoloty/core/cleanup/two/data".utf8)
        let payloadSize = 512 * 1024
        let payload = [UInt8](repeating: 0x3C, count: payloadSize)

        key1.withUnsafeBufferPointer { kb in
            payload.withUnsafeBufferPointer { pb in
                #expect(axoloty_zenoh_test_publisher_put(publisher, kb.baseAddress, kb.count, pb.baseAddress, pb.count) == 0)
            }
        }
        key2.withUnsafeBufferPointer { kb in
            payload.withUnsafeBufferPointer { pb in
                #expect(axoloty_zenoh_test_publisher_put(publisher, kb.baseAddress, kb.count, pb.baseAddress, pb.count) == 0)
            }
        }
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if (receiver.memoryStats()?.readySampleBytes ?? 0) >= 2 * payloadSize { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let beforeUnsubscribeStats = receiver.memoryStats()
        let beforeUnsubscribe = try #require(beforeUnsubscribeStats)
        #expect(beforeUnsubscribe.readySampleCount >= 2)
        #expect(beforeUnsubscribe.readySampleBytes >= 2 * payloadSize)

        // Unsubscribing sub1 releases sub1's queued sample while keeping sub2 queued.
        #expect(receiver.unsubscribe(sub1) == .success)
        let afterUnsubscribeStats = receiver.memoryStats()
        let afterUnsubscribe = try #require(afterUnsubscribeStats)
        #expect(afterUnsubscribe.readySampleCount >= 1)
        #expect(afterUnsubscribe.readySampleBytes >= payloadSize)

        // Closing the session releases remaining unpolled sub2 sample(s).
        _ = sub2
        #expect(receiver.close() == .success)
        let finalStats = ZenohSession.processAllocationStats()
        #expect(finalStats.activeAllocations == 0)
        #expect(finalStats.activeAllocatedBytes == 0)
    }

    @Test("compares retained sample handles vs actual-length owned copies on pinned zenoh-c")
    func compareRetainedHandlesVsOwnedCopies() {
        for payloadSize in [8 * 1024 * 1024, 64 * 1024 * 1024] {
            var retainedCb: UInt64 = 0
            var retainedRel: UInt64 = 0
            var retainedRss: UInt64 = 0
            let retainedRc = axoloty_zenoh_test_compare_sample_ownership(
                payloadSize,
                2,
                1,
                &retainedCb,
                &retainedRel,
                &retainedRss
            )
            var copiedCb: UInt64 = 0
            var copiedRel: UInt64 = 0
            var copiedRss: UInt64 = 0
            let copiedRc = axoloty_zenoh_test_compare_sample_ownership(
                payloadSize,
                2,
                0,
                &copiedCb,
                &copiedRel,
                &copiedRss
            )
            #expect(retainedRc == 0)
            #expect(copiedRc == 0)
            print("ZENOH_OWNERSHIP_COMPARE bytes=\(payloadSize) retained_cb_ns=\(retainedCb) retained_rel_ns=\(retainedRel) retained_rss_kib=\(retainedRss) copied_cb_ns=\(copiedCb) copied_rel_ns=\(copiedRel) copied_rss_kib=\(copiedRss)")
        }
    }

    private func exerciseHostedCoreRoundTrip(limit: Int) async throws {
        var receiver = ZenohSession()
        let config = ZenohConfiguration(
            mode: .peer,
            multicastScoutingEnabled: true,
            maximumPayloadBytes: limit
        )
        #expect(receiver.open(configuration: config) == .success)
        let subResult = withSlice("axoloty/core/hosted/**") { receiver.subscribe(key: $0) }
        guard case let .subscribed(subscription) = subResult else {
            Issue.record("Could not declare hosted Core subscription")
            #expect(receiver.close() == .success)
            return
        }

        // Outbound one-byte-over rejection without reading past caller slice.
        let oversizedOut = withSlice("axoloty/core/hosted/over") { key in
            let tooLong = ByteSlice(bytes: UnsafePointer<UInt8>(bitPattern: 1)!, length: limit + 1)
            return receiver.publish(key: key, payload: tooLong)
        }
        #expect(oversizedOut == .invalidArgument)

        guard let publisher = axoloty_zenoh_test_publisher_open() else {
            Issue.record("Could not open test publisher")
            #expect(receiver.close() == .success)
            return
        }
        defer { axoloty_zenoh_test_publisher_close(publisher) }

        // First complete multicast scouting with a 1-byte readiness ping so only one large exactPayload enters transit.
        let pingKey = Array("axoloty/core/hosted/ping".utf8)
        let pingPayload: [UInt8] = [0xAA]
        let readyDeadline = ContinuousClock.now + .seconds(15)
        var ready = false
        while ContinuousClock.now < readyDeadline {
            pingKey.withUnsafeBufferPointer { kb in
                pingPayload.withUnsafeBufferPointer { pb in
                    #expect(axoloty_zenoh_test_publisher_put(publisher, kb.baseAddress, kb.count, pb.baseAddress, pb.count) == 0)
                }
            }
            var pingStorage = ZenohFrameStorage()
            if case .frame = receiver.poll(from: subscription, into: &pingStorage) {
                ready = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(ready)

        // Drain any extra readiness pings before publishing the exact-limit payload once.
        while true {
            var drain = ZenohFrameStorage()
            if receiver.poll(from: subscription, into: &drain) == .result(.queueEmpty) {
                break
            }
        }

        let key = Array("axoloty/core/hosted/exact".utf8)
        var exactPayload = [UInt8](repeating: 0x4B, count: limit)
        exactPayload[0] = 0x11
        exactPayload[limit - 1] = 0x99

        key.withUnsafeBufferPointer { kb in
            exactPayload.withUnsafeBufferPointer { pb in
                #expect(axoloty_zenoh_test_publisher_put(publisher, kb.baseAddress, kb.count, pb.baseAddress, pb.count) == 0)
            }
        }

        let deadline = ContinuousClock.now + .seconds(20)
        var stats: ZenohSessionMemoryStats?
        while ContinuousClock.now < deadline {
            stats = receiver.memoryStats()
            if (stats?.readySampleBytes ?? 0) >= limit { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect((stats?.readySampleBytes ?? 0) >= limit)

        // Poll into latestStorage until exactPayload arrives; break immediately so latestStorage keeps ownership.
        var latestStorage = ZenohFrameStorage()
        var polledExact = false
        while true {
            let poll = receiver.poll(from: subscription, into: &latestStorage)
            if case let .frame(frame) = poll {
                if frame.payloadLength == limit {
                    latestStorage.withPayloadBytes { slice in
                        #expect(slice.length == limit)
                        #expect(slice.byte(at: 0) == 0x11)
                        #expect(slice.byte(at: limit - 1) == 0x99)
                    }
                    polledExact = true
                    break
                }
            } else if poll == .result(.queueEmpty) {
                break
            }
        }
        #expect(polledExact)

        // One-byte-over inbound frame is rejected without allocating a C sample.
        let beforeOver = ZenohSession.processAllocationStats()
        let overPayload = [UInt8](repeating: 0x5E, count: limit + 1)
        key.withUnsafeBufferPointer { kb in
            overPayload.withUnsafeBufferPointer { pb in
                #expect(axoloty_zenoh_test_publisher_put(publisher, kb.baseAddress, kb.count, pb.baseAddress, pb.count) == 0)
            }
        }
        var gotTooLarge = false
        for _ in 0..<1500 {
            var tmp = ZenohFrameStorage()
            let poll = receiver.poll(from: subscription, into: &tmp)
            if poll == .result(.frameTooLarge) {
                gotTooLarge = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(gotTooLarge)
        let afterOver = ZenohSession.processAllocationStats()
        #expect(afterOver.totalAllocations == beforeOver.totalAllocations)

        // Close session while latestStorage still holds the polled C sample,
        // then drop latestStorage and prove the C allocation is freed.
        #expect(receiver.close() == .success)
        #expect(ZenohSession.processAllocationStats().activeAllocations == 1)
        #expect(ZenohSession.processAllocationStats().activeAllocatedBytes == UInt64(limit))
        latestStorage.release()
        #expect(ZenohSession.processAllocationStats().activeAllocations == 0)
        #expect(ZenohSession.processAllocationStats().activeAllocatedBytes == 0)
    }

}
#endif
