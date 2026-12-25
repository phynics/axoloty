// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Testing

import AxolotyZenohContract
import CAxolotyZenoh
import CAxolotyZenohTestSupport

/// Receive-queue coverage through the public C façade seam.
///
/// The suite is serialized because the façade owns one fixed session registry
/// for the process. Each receive test uses two local peer sessions, proving
/// callback-to-owned-queue-to-poll delivery without a router.
extension CAxolotyZenohSessionLifecycleTests {
    func openPeer() async throws -> OpaquePointer {
        for _ in 0..<200 {
            var config = axoloty_zenoh_config_t()
            config.mode = AXOLOTY_ZENOH_MODE_PEER
            config.multicast_scouting_enabled = true
            var session: OpaquePointer?
            let result = axoloty_zenoh_open(&config, &session)
            if result == AXOLOTY_ZENOH_OK, let session {
                return session
            }
            if result != AXOLOTY_ZENOH_CAPACITY_EXCEEDED {
                Issue.record("Session open failed with result \(result.rawValue)")
                throw SessionOpenTimeout()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for a session registry slot")
        throw SessionOpenTimeout()
    }

    private struct SessionOpenTimeout: Error {}

    func subscribe(_ session: OpaquePointer, to key: [UInt8]) -> (axoloty_zenoh_result_t, OpaquePointer?) {
        var subscription: OpaquePointer?
        let result = key.withUnsafeBufferPointer { buffer in
            axoloty_zenoh_subscribe(session, buffer.baseAddress, UInt32(buffer.count), &subscription)
        }
        return (result, subscription)
    }

    private func openPublisher() throws -> UnsafeMutableRawPointer {
        try #require(axoloty_zenoh_test_publisher_open())
    }

    func publish(
        _ publisher: UnsafeMutableRawPointer,
        key: [UInt8],
        payload: [UInt8]
    ) -> Int32 {
        key.withUnsafeBufferPointer { keyBuffer in
            payload.withUnsafeBufferPointer { payloadBuffer in
                axoloty_zenoh_test_publisher_put(
                    publisher,
                    keyBuffer.baseAddress,
                    keyBuffer.count,
                    payloadBuffer.baseAddress,
                    payloadBuffer.count
                )
            }
        }
    }

    /// Publishes caller bytes labelled `application/json` from the test peer.
    private func publishJSON(
        _ publisher: UnsafeMutableRawPointer,
        key: [UInt8],
        payload: [UInt8]
    ) -> Int32 {
        key.withUnsafeBufferPointer { keyBuffer in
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
    }

    private func publishUnlabeled(
        _ publisher: UnsafeMutableRawPointer,
        key: [UInt8],
        payload: [UInt8]
    ) -> Int32 {
        key.withUnsafeBufferPointer { keyBuffer in
            payload.withUnsafeBufferPointer { payloadBuffer in
                axoloty_zenoh_test_publisher_put_unlabeled(
                    publisher,
                    keyBuffer.baseAddress,
                    keyBuffer.count,
                    payloadBuffer.baseAddress,
                    payloadBuffer.count
                )
            }
        }
    }

    private func waitForDepth(_ expected: UInt32, on session: OpaquePointer, subscription: OpaquePointer) async throws -> UInt32 {
        for _ in 0..<200 {
            var depth: UInt32 = 0
            #expect(axoloty_zenoh_queue_depth(session, subscription, &depth) == AXOLOTY_ZENOH_OK)
            if depth >= expected {
                return depth
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for receive queue depth \(expected)")
        return 0
    }

    /// Retries a peer publication until the subscriber queue proves delivery.
    /// The deadline is the success bound; the short pause only paces retries
    /// and does not assume that peer discovery completes within a fixed delay.
    func publishUntilDepth(
        _ expected: UInt32,
        publisher: UnsafeMutableRawPointer,
        key: [UInt8],
        payload: [UInt8],
        on session: OpaquePointer,
        subscription: OpaquePointer
    ) async throws(any Error) -> UInt32 {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(15))
        var nextPublishAt = clock.now

        while clock.now < deadline {
            if clock.now >= nextPublishAt {
                guard publish(publisher, key: key, payload: payload) == 0 else {
                    Issue.record("Peer publisher rejected a retry")
                    return 0
                }
                nextPublishAt = clock.now.advanced(by: .milliseconds(500))
            }

            var depth: UInt32 = 0
            guard axoloty_zenoh_queue_depth(session, subscription, &depth) == AXOLOTY_ZENOH_OK else {
                Issue.record("Failed to read receive queue depth during peer delivery")
                return 0
            }
            if depth >= expected { return depth }

            // Poll delivery state between rate-limited retries. The delay
            // paces checks; only queue depth completes this wait.
            try await Task.sleep(for: .milliseconds(10))
        }

        Issue.record("Timed out retrying peer publication until receive queue depth \(expected)")
        return 0
    }

    func poll(_ session: OpaquePointer, subscription: OpaquePointer) -> (axoloty_zenoh_result_t, [UInt8], [UInt8]) {
        var key = [UInt8](repeating: 0, count: Int(AXOLOTY_ZENOH_MAX_KEY_BYTES))
        var payload = [UInt8](repeating: 0, count: Int(AXOLOTY_ZENOH_MAX_PAYLOAD_BYTES))
        var keyLength: UInt32 = 0
        var payloadLength: UInt32 = 0
        let result = key.withUnsafeMutableBufferPointer { keyBuffer in
            payload.withUnsafeMutableBufferPointer { payloadBuffer in
                axoloty_zenoh_poll(
                    session,
                    subscription,
                    keyBuffer.baseAddress,
                    UInt32(keyBuffer.count),
                    &keyLength,
                    payloadBuffer.baseAddress,
                    UInt32(payloadBuffer.count),
                    &payloadLength
                )
            }
        }
        return (result, Array(key.prefix(Int(keyLength))), Array(payload.prefix(Int(payloadLength))))
    }

    @Test("a second peer publishes into the owned queue and poll returns copied bytes")
    func subscribePollRoundTripAndUnsubscribe() async throws {
        let contract = try ZenohFacadeContract.load()
        #expect(contract.contractVersion == "2.5.0")
        let receiver = try await openPeer()
        let publisher = try openPublisher()
        let route = Array(contract.vectors.roundTrip.key.utf8)
        var subscriptionKey = route
        let (subscribeResult, openedSubscription) = subscribe(receiver, to: subscriptionKey)
        #expect(subscribeResult == AXOLOTY_ZENOH_OK)
        let subscription = try #require(openedSubscription)
        #expect(subscribe(receiver, to: route).0 == AXOLOTY_ZENOH_OK)
        subscriptionKey = [0xFF]
        // Peer discovery is asynchronous. Let the two local sessions establish
        // their matching before publishing the first sample.
        try await Task.sleep(for: .milliseconds(250))

        var sourceKey = route
        var sourcePayload = contract.vectors.roundTrip.payload
        #expect(publish(publisher, key: sourceKey, payload: sourcePayload) == 0)
        sourceKey = [0xFF]
        sourcePayload = [0x00]

        #expect(try await waitForDepth(1, on: receiver, subscription: subscription) == 1)
        var shortKey: [UInt8] = [0]
        var shortPayload: [UInt8] = [0]
        var shortKeyLength: UInt32 = 0
        var shortPayloadLength: UInt32 = 0
        let shortPoll = shortKey.withUnsafeMutableBufferPointer { keyBuffer in
            shortPayload.withUnsafeMutableBufferPointer { payloadBuffer in
                axoloty_zenoh_poll(
                    receiver,
                    subscription,
                    keyBuffer.baseAddress,
                    UInt32(keyBuffer.count),
                    &shortKeyLength,
                    payloadBuffer.baseAddress,
                    UInt32(payloadBuffer.count),
                    &shortPayloadLength
                )
            }
        }
        #expect(shortPoll == AXOLOTY_ZENOH_INVALID_ARGUMENT)
        var depthAfterShortPoll: UInt32 = 0
        #expect(axoloty_zenoh_queue_depth(receiver, subscription, &depthAfterShortPoll) == AXOLOTY_ZENOH_OK)
        #expect(depthAfterShortPoll == 1)
        let (pollResult, receivedKey, receivedPayload) = poll(receiver, subscription: subscription)
        #expect(pollResult == AXOLOTY_ZENOH_OK)
        #expect(receivedKey == route)
        #expect(receivedPayload == contract.vectors.roundTrip.payload)
        #expect(poll(receiver, subscription: subscription).0 == AXOLOTY_ZENOH_QUEUE_EMPTY)

        #expect(publish(publisher, key: route, payload: [0x66]) == 0)
        #expect(try await waitForDepth(1, on: receiver, subscription: subscription) == 1)
        #expect(axoloty_zenoh_unsubscribe(receiver, subscription) == AXOLOTY_ZENOH_OK)
        #expect(axoloty_zenoh_unsubscribe(receiver, subscription) == AXOLOTY_ZENOH_INVALID_ARGUMENT)
        #expect(poll(receiver, subscription: subscription).0 == AXOLOTY_ZENOH_INVALID_ARGUMENT)
        #expect(publish(publisher, key: route, payload: [0x55]) == 0)
        try await Task.sleep(for: .milliseconds(100))
        var unsubscribedDepth: UInt32 = 0
        #expect(axoloty_zenoh_queue_depth(receiver, subscription, &unsubscribedDepth) == AXOLOTY_ZENOH_INVALID_ARGUMENT)
        #expect(unsubscribedDepth == 0)
        let (resubscribeResult, resubscribedSubscription) = subscribe(receiver, to: route)
        #expect(resubscribeResult == AXOLOTY_ZENOH_OK)
        let activeSubscription = try #require(resubscribedSubscription)
        try await Task.sleep(for: .milliseconds(250))
        #expect(publish(publisher, key: route, payload: []) == 0)
        #expect(try await waitForDepth(1, on: receiver, subscription: activeSubscription) == 1)
        let (resubscribedPoll, resubscribedKey, emptyPayload) = poll(receiver, subscription: activeSubscription)
        #expect(resubscribedPoll == AXOLOTY_ZENOH_OK)
        #expect(resubscribedKey == route)
        #expect(emptyPayload.isEmpty)
        #expect(axoloty_zenoh_close(receiver) == AXOLOTY_ZENOH_OK)
        #expect(axoloty_zenoh_unsubscribe(receiver, activeSubscription) == AXOLOTY_ZENOH_NOT_OPEN)
        var closedKey = [UInt8](repeating: 0, count: Int(AXOLOTY_ZENOH_MAX_KEY_BYTES))
        var closedPayload = [UInt8](repeating: 0, count: Int(AXOLOTY_ZENOH_MAX_PAYLOAD_BYTES))
        var closedKeyLength: UInt32 = 0
        var closedPayloadLength: UInt32 = 0
        let closedPoll = closedKey.withUnsafeMutableBufferPointer { keyBuffer in
            closedPayload.withUnsafeMutableBufferPointer { payloadBuffer in
                axoloty_zenoh_poll(
                    receiver,
                    activeSubscription,
                    keyBuffer.baseAddress,
                    UInt32(keyBuffer.count),
                    &closedKeyLength,
                    payloadBuffer.baseAddress,
                    UInt32(payloadBuffer.count),
                    &closedPayloadLength
                )
            }
        }
        #expect(closedPoll == AXOLOTY_ZENOH_NOT_OPEN)
        #expect(subscribe(receiver, to: route).0 == AXOLOTY_ZENOH_NOT_OPEN)
        axoloty_zenoh_test_publisher_close(publisher)
    }

    @Test("each subscriber receives the same publication")
    func multipleSubscribersReceiveSameFrame() async throws {
        let contract = try ZenohFacadeContract.load()
        let firstReceiver = try await openPeer()
        let secondReceiver = try await openPeer()
        let publisher = try openPublisher()
        let vector = contract.vectors.multipleSubscribers
        let route = Array(vector.key.utf8)
        let (firstSubscribeResult, firstSubscription) = subscribe(firstReceiver, to: route)
        let (secondSubscribeResult, secondSubscription) = subscribe(secondReceiver, to: route)
        #expect(firstSubscribeResult == AXOLOTY_ZENOH_OK)
        #expect(secondSubscribeResult == AXOLOTY_ZENOH_OK)
        let firstHandle = try #require(firstSubscription)
        let secondHandle = try #require(secondSubscription)
        try await Task.sleep(for: .milliseconds(250))

        #expect(publish(publisher, key: route, payload: vector.payload) == 0)
        #expect(try await waitForDepth(1, on: firstReceiver, subscription: firstHandle) == 1)
        #expect(try await waitForDepth(1, on: secondReceiver, subscription: secondHandle) == 1)

        let (firstResult, firstKey, firstPayload) = poll(firstReceiver, subscription: firstHandle)
        let (secondResult, secondKey, secondPayload) = poll(secondReceiver, subscription: secondHandle)
        #expect(firstResult == AXOLOTY_ZENOH_OK)
        #expect(secondResult == AXOLOTY_ZENOH_OK)
        #expect(firstKey == route)
        #expect(secondKey == route)
        #expect(firstPayload == vector.payload)
        #expect(secondPayload == vector.payload)

        #expect(axoloty_zenoh_close(firstReceiver) == AXOLOTY_ZENOH_OK)
        #expect(axoloty_zenoh_close(secondReceiver) == AXOLOTY_ZENOH_OK)
        axoloty_zenoh_test_publisher_close(publisher)
    }

    @Test("profile shapes and exact routes have independent slots, queues, and removal")
    func concurrentSubscriptionSlots() async throws {
        let contract = try ZenohFacadeContract.load()
        let vectors = contract.vectors.multiSubscription
        let receiver = try await openPeer()
        let publisher = try openPublisher()
        let profileFourKey = Array("axoloty/1/contracts/*/*".utf8)
        let profileFiveKey = Array("axoloty/1/contracts/*/*/*".utf8)
        let externalKey = Array(vectors.exactExternalRoute.key.utf8)

        let (profileFourResult, profileFourMaybe) = subscribe(receiver, to: profileFourKey)
        let (profileFiveResult, profileFiveMaybe) = subscribe(receiver, to: profileFiveKey)
        let (externalResult, externalMaybe) = subscribe(receiver, to: externalKey)
        #expect(profileFourResult == AXOLOTY_ZENOH_OK)
        #expect(profileFiveResult == AXOLOTY_ZENOH_OK)
        #expect(externalResult == AXOLOTY_ZENOH_OK)
        let profileFour = try #require(profileFourMaybe)
        let profileFive = try #require(profileFiveMaybe)
        let external = try #require(externalMaybe)
        try await Task.sleep(for: .milliseconds(250))

        let four = vectors.profileFourSegments
        #expect(publish(publisher, key: Array(four.key.utf8), payload: four.payload) == 0)
        #expect(try await waitForDepth(1, on: receiver, subscription: profileFour) == 1)
        let (fourResult, fourKey, fourPayload) = poll(receiver, subscription: profileFour)
        #expect(fourResult == AXOLOTY_ZENOH_OK)
        #expect(fourKey == Array(four.key.utf8))
        #expect(fourPayload == four.payload)
        #expect(poll(receiver, subscription: profileFive).0 == AXOLOTY_ZENOH_QUEUE_EMPTY)

        let five = vectors.profileFiveSegments
        #expect(publish(publisher, key: Array(five.key.utf8), payload: five.payload) == 0)
        #expect(try await waitForDepth(1, on: receiver, subscription: profileFive) == 1)
        let (fiveResult, fiveKey, fivePayload) = poll(receiver, subscription: profileFive)
        #expect(fiveResult == AXOLOTY_ZENOH_OK)
        #expect(fiveKey == Array(five.key.utf8))
        #expect(fivePayload == five.payload)

        let overflow = contract.vectors.queueOverflow
        let accepted = payloadsThatFillQueue(overflow)
        for payload in accepted + [overflow.overflowPayload] {
            #expect(publish(publisher, key: Array(five.key.utf8), payload: payload) == 0)
        }
        var profileFiveDrops: UInt32 = 0
        var profileFourDrops: UInt32 = 0
        for _ in 0..<200 {
            #expect(axoloty_zenoh_dropped_frame_count(receiver, profileFive, &profileFiveDrops) == AXOLOTY_ZENOH_OK)
            #expect(axoloty_zenoh_dropped_frame_count(receiver, profileFour, &profileFourDrops) == AXOLOTY_ZENOH_OK)
            if profileFiveDrops == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(profileFiveDrops == 1)
        #expect(profileFourDrops == 0)
        for _ in accepted {
            #expect(poll(receiver, subscription: profileFive).0 == AXOLOTY_ZENOH_OK)
        }
        #expect(poll(receiver, subscription: profileFive).0 == AXOLOTY_ZENOH_QUEUE_FULL)

        let route = vectors.exactExternalRoute
        #expect(publish(publisher, key: externalKey, payload: route.payload) == 0)
        #expect(try await waitForDepth(1, on: receiver, subscription: profileFour) == 1)
        #expect(try await waitForDepth(1, on: receiver, subscription: external) == 1)
        #expect(poll(receiver, subscription: profileFive).0 == AXOLOTY_ZENOH_QUEUE_EMPTY)
        let (profileExternalResult, profileExternalKey, profileExternalPayload) = poll(receiver, subscription: profileFour)
        #expect(profileExternalResult == AXOLOTY_ZENOH_OK)
        #expect(profileExternalKey == externalKey)
        #expect(profileExternalPayload == route.payload)
        let (externalFrameResult, externalFrameKey, externalFramePayload) = poll(receiver, subscription: external)
        #expect(externalFrameResult == AXOLOTY_ZENOH_OK)
        #expect(externalFrameKey == externalKey)
        #expect(externalFramePayload == route.payload)
        #expect(axoloty_zenoh_unsubscribe(receiver, external) == AXOLOTY_ZENOH_OK)
        #expect(axoloty_zenoh_unsubscribe(receiver, external) == AXOLOTY_ZENOH_INVALID_ARGUMENT)

        #expect(publish(publisher, key: externalKey, payload: [0x7A]) == 0)
        #expect(try await waitForDepth(1, on: receiver, subscription: profileFour) == 1)
        let (afterUnsubscribeResult, afterUnsubscribeKey, afterUnsubscribePayload) = poll(receiver, subscription: profileFour)
        #expect(afterUnsubscribeResult == AXOLOTY_ZENOH_OK)
        #expect(afterUnsubscribeKey == externalKey)
        #expect(afterUnsubscribePayload == [0x7A])
        #expect(poll(receiver, subscription: external).0 == AXOLOTY_ZENOH_INVALID_ARGUMENT)

        for index in 0..<(vectors.maximumSubscribers - 2) {
            let fillerKey = Array("axoloty/contract/fill/\(index)".utf8)
            #expect(subscribe(receiver, to: fillerKey).0 == AXOLOTY_ZENOH_OK)
        }
        #expect(poll(receiver, subscription: external).0 == AXOLOTY_ZENOH_INVALID_ARGUMENT)
        var rejectedHandle: OpaquePointer?
        let fullResult = profileFourKey.withUnsafeBufferPointer { buffer in
            axoloty_zenoh_subscribe(receiver, buffer.baseAddress, UInt32(buffer.count), &rejectedHandle)
        }
        #expect(fullResult == AXOLOTY_ZENOH_CAPACITY_EXCEEDED)
        #expect(rejectedHandle == nil)
        let foreign = OpaquePointer(bitPattern: 0xDEAD_BEEF)!
        #expect(axoloty_zenoh_unsubscribe(receiver, foreign) == AXOLOTY_ZENOH_INVALID_ARGUMENT)

        let profileDepth = try await publishUntilDepth(
            1,
            publisher: publisher,
            key: Array(four.key.utf8),
            payload: [0x6B],
            on: receiver,
            subscription: profileFour
        )
        #expect(profileDepth == 1)
        let (profileResult, profileKey, profilePayload) = poll(receiver, subscription: profileFour)
        #expect(profileResult == AXOLOTY_ZENOH_OK)
        #expect(profileKey == Array(four.key.utf8))
        #expect(profilePayload == [0x6B])
        #expect(poll(receiver, subscription: profileFour).0 == AXOLOTY_ZENOH_QUEUE_EMPTY)
        #expect(poll(receiver, subscription: profileFive).0 == AXOLOTY_ZENOH_QUEUE_EMPTY)
        #expect(axoloty_zenoh_close(receiver) == AXOLOTY_ZENOH_OK)
        axoloty_zenoh_test_publisher_close(publisher)
    }

    /// Returns the payloads of the vector, followed by numbered payloads up to
    /// the queue capacity of the implementation under test.
    private func payloadsThatFillQueue(_ vector: ZenohFacadeContract.QueueOverflow) -> [[UInt8]] {
        let numbered = vector.acceptedPayloads.count..<Int(AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY)
        return vector.acceptedPayloads + numbered.map { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
    }

    @Test("a full queue drops newest exactly once per frame and remains pollable")
    func fullQueueDropsNewest() async throws {
        let contract = try ZenohFacadeContract.load()
        let receiver = try await openPeer()
        let publisher = try openPublisher()
        let vector = contract.vectors.queueOverflow
        let route = Array(vector.key.utf8)
        let accepted = payloadsThatFillQueue(vector)
        #expect(accepted.count == Int(AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY))
        #expect(vector.expectedDroppedFrameCount == 1)
        let (subscribeResult, openedSubscription) = subscribe(receiver, to: route)
        #expect(subscribeResult == AXOLOTY_ZENOH_OK)
        let subscription = try #require(openedSubscription)
        try await Task.sleep(for: .milliseconds(250))

        for payload in accepted + [vector.overflowPayload] {
            #expect(publish(publisher, key: route, payload: payload) == 0)
        }
        #expect(try await waitForDepth(UInt32(AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY), on: receiver, subscription: subscription)
            == UInt32(AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY))
        var dropped: UInt32 = 0
        for _ in 0..<200 {
            #expect(axoloty_zenoh_dropped_frame_count(receiver, subscription, &dropped) == AXOLOTY_ZENOH_OK)
            if dropped == vector.expectedDroppedFrameCount { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(dropped == vector.expectedDroppedFrameCount)
        var depth: UInt32 = 0
        #expect(axoloty_zenoh_queue_depth(receiver, subscription, &depth) == AXOLOTY_ZENOH_OK)
        #expect(depth == UInt32(AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY))

        for expected in accepted {
            let (result, key, payload) = poll(receiver, subscription: subscription)
            #expect(result == AXOLOTY_ZENOH_OK)
            #expect(key == route)
            #expect(payload == expected)
        }
        #expect(poll(receiver, subscription: subscription).0 == AXOLOTY_ZENOH_QUEUE_FULL)
        #expect(poll(receiver, subscription: subscription).0 == AXOLOTY_ZENOH_QUEUE_EMPTY)
        #expect(axoloty_zenoh_close(receiver) == AXOLOTY_ZENOH_OK)
        axoloty_zenoh_test_publisher_close(publisher)
    }

    @Test("a full queue is reported at the gap although the queue is never empty")
    func fullQueueIsReportedAtTheGap() async throws {
        let receiver = try await openPeer()
        let publisher = try openPublisher()
        let vector = try ZenohFacadeContract.load().vectors.queueOverflow
        let route = Array(vector.key.utf8)
        let accepted = payloadsThatFillQueue(vector)
        let (subscribeResult, openedSubscription) = subscribe(receiver, to: route)
        #expect(subscribeResult == AXOLOTY_ZENOH_OK)
        let subscription = try #require(openedSubscription)
        try await Task.sleep(for: .milliseconds(250))

        for payload in accepted + [vector.overflowPayload] {
            #expect(publish(publisher, key: route, payload: payload) == 0)
        }
        var dropped: UInt32 = 0
        for _ in 0..<200 where dropped == 0 {
            #expect(axoloty_zenoh_dropped_frame_count(receiver, subscription, &dropped) == AXOLOTY_ZENOH_OK)
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(dropped == 1)

        // Four new frames take the places of the first four.
        let later: [[UInt8]] = (0..<4).map { [0xEE, UInt8($0)] }
        for expected in accepted.prefix(later.count) {
            #expect(poll(receiver, subscription: subscription).2 == expected)
        }
        for payload in later { #expect(publish(publisher, key: route, payload: payload) == 0) }
        #expect(try await waitForDepth(UInt32(accepted.count), on: receiver, subscription: subscription)
            == UInt32(accepted.count))

        for expected in accepted.dropFirst(later.count) {
            #expect(poll(receiver, subscription: subscription).2 == expected)
        }
        #expect(poll(receiver, subscription: subscription).0 == AXOLOTY_ZENOH_QUEUE_FULL)
        for expected in later {
            #expect(poll(receiver, subscription: subscription).2 == expected)
        }
        #expect(poll(receiver, subscription: subscription).0 == AXOLOTY_ZENOH_QUEUE_EMPTY)
        #expect(axoloty_zenoh_close(receiver) == AXOLOTY_ZENOH_OK)
        axoloty_zenoh_test_publisher_close(publisher)
    }

    @Test("maximum key and payload are accepted; maximum plus one is counted and dropped")
    func oversizedFramesAreNotTruncated() async throws {
        let contract = try ZenohFacadeContract.load()
        let receiver = try await openPeer()
        let publisher = try openPublisher()
        let (subscribeResult, openedSubscription) = subscribe(receiver, to: Array("**".utf8))
        #expect(subscribeResult == AXOLOTY_ZENOH_OK)
        let subscription = try #require(openedSubscription)
        try await Task.sleep(for: .milliseconds(250))

        let keyOverflow = contract.vectors.keyOverflow
        let payloadOverflow = contract.vectors.payloadOverflow
        let maxKey = Array((String(repeating: "a/", count: 127) + "aa").utf8)
        let oversizedKey = Array((String(repeating: "a/", count: (keyOverflow.keyLength - 1) / 2) + "a")
            .utf8)
        #expect(maxKey.count == Int(AXOLOTY_ZENOH_MAX_KEY_BYTES))
        #expect(oversizedKey.count == keyOverflow.keyLength)
        let maxPayload = [UInt8](repeating: 0xA5, count: Int(AXOLOTY_ZENOH_MAX_PAYLOAD_BYTES))
        let oversizedPayload = [UInt8](repeating: payloadOverflow.fillByte, count: payloadOverflow.payloadLength)

        #expect(publish(publisher, key: maxKey, payload: maxPayload) == 0)
        #expect(publish(publisher, key: oversizedKey, payload: [keyOverflow.fillByte]) == 0)
        let payloadOverflowKey = Array(String(repeating: "x", count: payloadOverflow.keyLength).utf8)
        #expect(publish(publisher, key: payloadOverflowKey, payload: oversizedPayload)
            == 0)

        #expect(try await waitForDepth(1, on: receiver, subscription: subscription) == 1)
        var oversized: UInt32 = 0
        for _ in 0..<200 {
            #expect(axoloty_zenoh_oversized_frame_count(receiver, subscription, &oversized) == AXOLOTY_ZENOH_OK)
            if oversized == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(oversized == 2)
        let (result, key, payload) = poll(receiver, subscription: subscription)
        #expect(result == AXOLOTY_ZENOH_OK)
        #expect(key == maxKey)
        #expect(payload == maxPayload)
        #expect(poll(receiver, subscription: subscription).0 == AXOLOTY_ZENOH_FRAME_TOO_LARGE)
        #expect(poll(receiver, subscription: subscription).0 == AXOLOTY_ZENOH_FRAME_TOO_LARGE)
        #expect(poll(receiver, subscription: subscription).0 == AXOLOTY_ZENOH_QUEUE_EMPTY)
        #expect(axoloty_zenoh_close(receiver) == AXOLOTY_ZENOH_OK)
        axoloty_zenoh_test_publisher_close(publisher)
    }

    @Test("a foreign encoding on a profile route is admitted and counted")
    func profileRouteForeignEncodingIsAdmitted() async throws {
        let receiver = try await openPeer()
        let publisher = try openPublisher()
        let (subscribeResult, openedSubscription) = subscribe(receiver, to: Array("axoloty/1/**".utf8))
        #expect(subscribeResult == AXOLOTY_ZENOH_OK)
        let subscription = try #require(openedSubscription)
        try await Task.sleep(for: .milliseconds(250))

        // The test publisher labels this sample `application/json`. Zenoh
        // `Encoding` is advisory, so the façade admits the sample, decodes it
        // by route, and counts the non-CBOR label as a diagnostic.
        let key = Array("axoloty/1/core/ADV/00000000-0000-4000-8000-000000000003".utf8)
        let payload: [UInt8] = [0x00, 0x41, 0x80, 0xFF]
        #expect(publishJSON(publisher, key: key, payload: payload) == 0)

        var admitted = false
        for _ in 0..<200 {
            let (result, polledKey, polledPayload) = poll(receiver, subscription: subscription)
            if result == AXOLOTY_ZENOH_OK {
                admitted = true
                #expect(polledKey == key)
                #expect(polledPayload == payload)
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(admitted)

        var count: UInt32 = 0
        #expect(axoloty_zenoh_unsupported_encoding_count(receiver, subscription, &count)
            == AXOLOTY_ZENOH_OK)
        #expect(count >= 1)
        // The advisory hint is reported once after the admitted frame drains.
        #expect(poll(receiver, subscription: subscription).0 == AXOLOTY_ZENOH_UNSUPPORTED_ENCODING)
        #expect(axoloty_zenoh_close(receiver) == AXOLOTY_ZENOH_OK)
        axoloty_zenoh_test_publisher_close(publisher)
    }

    @Test("an unlabeled sample on a profile route is admitted and counted")
    func profileRouteUnlabeledSampleIsAdmitted() async throws {
        let receiver = try await openPeer()
        let publisher = try openPublisher()
        let (subscribeResult, openedSubscription) = subscribe(receiver, to: Array("axoloty/1/**".utf8))
        #expect(subscribeResult == AXOLOTY_ZENOH_OK)
        let subscription = try #require(openedSubscription)
        try await Task.sleep(for: .milliseconds(250))

        // A peer that sets no encoding publishes with the Zenoh default
        // (`zenoh/bytes`). The façade must still admit the CBOR-shaped bytes.
        let key = Array("axoloty/1/core/ADV/00000000-0000-4000-8000-000000000004".utf8)
        let payload: [UInt8] = [0xA1, 0x61, 0x76, 0x01]
        #expect(publishUnlabeled(publisher, key: key, payload: payload) == 0)

        var admitted = false
        for _ in 0..<200 {
            let (result, polledKey, polledPayload) = poll(receiver, subscription: subscription)
            if result == AXOLOTY_ZENOH_OK {
                admitted = true
                #expect(polledKey == key)
                #expect(polledPayload == payload)
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(admitted)

        var count: UInt32 = 0
        #expect(axoloty_zenoh_unsupported_encoding_count(receiver, subscription, &count)
            == AXOLOTY_ZENOH_OK)
        #expect(count >= 1)
        #expect(axoloty_zenoh_close(receiver) == AXOLOTY_ZENOH_OK)
        axoloty_zenoh_test_publisher_close(publisher)
    }

    @Test("a foreign encoding on the fixture external route is admitted")
    func externalRouteForeignEncodingIsAdmitted() async throws {
        let contract = try ZenohFacadeContract.load()
        let route = contract.vectors.multiSubscription.exactExternalRoute
        let receiver = try await openPeer()
        let publisher = try openPublisher()
        let externalKey = Array(route.key.utf8)
        let (subscribeResult, openedSubscription) = subscribe(receiver, to: externalKey)
        #expect(subscribeResult == AXOLOTY_ZENOH_OK)
        let subscription = try #require(openedSubscription)
        try await Task.sleep(for: .milliseconds(250))

        // The exact external route is inside the `axoloty/1/` prefix, so a raw
        // prefix test would misclassify it. Admission follows the validated
        // route: the sample is delivered whatever its advisory label.
        let payload: [UInt8] = [0x7A, 0x7B, 0x7C]
        #expect(publishJSON(publisher, key: externalKey, payload: payload) == 0)

        var admitted = false
        for _ in 0..<200 {
            let (result, polledKey, polledPayload) = poll(receiver, subscription: subscription)
            if result == AXOLOTY_ZENOH_OK {
                admitted = true
                #expect(polledKey == externalKey)
                #expect(polledPayload == payload)
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(admitted)

        var count: UInt32 = 0
        #expect(axoloty_zenoh_unsupported_encoding_count(receiver, subscription, &count)
            == AXOLOTY_ZENOH_OK)
        #expect(count >= 1)
        #expect(axoloty_zenoh_close(receiver) == AXOLOTY_ZENOH_OK)
        axoloty_zenoh_test_publisher_close(publisher)
    }
}
#endif
