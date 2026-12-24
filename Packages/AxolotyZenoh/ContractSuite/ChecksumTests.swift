// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Testing

import AxolotyZenohContract
import CAxolotyZenoh
import CAxolotyZenohTestSupport

/// The checksum attachment, from the façade and to the façade.
extension CAxolotyZenohSessionLifecycleTests {
    @Test("a publication carries the checksum of its key and payload")
    func publicationCarriesChecksum() async throws {
        let vector = try ZenohFacadeContract.load().vectors.checksum
        let sender = try await openPeer()
        let observer = try #require(axoloty_zenoh_test_publisher_open())
        let key = Array(vector.key.utf8)
        #expect(axoloty_zenoh_test_publisher_observe(observer, key, key.count) == 0)

        var attachment: [UInt8] = []
        let deadline = ContinuousClock.now + .seconds(15)
        while attachment.isEmpty, ContinuousClock.now < deadline {
            #expect(axoloty_zenoh_publish(
                sender, key, UInt32(key.count), vector.payload, UInt32(vector.payload.count)
            ) == AXOLOTY_ZENOH_OK)
            try await Task.sleep(for: .milliseconds(100))
            var buffer = [UInt8](repeating: 0, count: 64)
            let length = axoloty_zenoh_test_publisher_observed_attachment(observer, &buffer, buffer.count)
            attachment = Array(buffer.prefix(length))
        }
        #expect(attachment == vector.attachment)
        #expect(axoloty_zenoh_close(sender) == AXOLOTY_ZENOH_OK)
        axoloty_zenoh_test_publisher_close(observer)
    }

    @Test("a frame that does not match its checksum is dropped and reported")
    func damagedFramesAreDropped() async throws {
        let vector = try ZenohFacadeContract.load().vectors.checksum
        let receiver = try await openPeer()
        let publisher = try #require(axoloty_zenoh_test_publisher_open())
        let (subscribeResult, opened) = subscribe(receiver, to: Array("axoloty/**".utf8))
        #expect(subscribeResult == AXOLOTY_ZENOH_OK)
        let subscription = try #require(opened)
        let key = Array(vector.key.utf8)
        func put(_ key: [UInt8], _ payload: [UInt8], _ attachment: [UInt8]) {
            #expect(axoloty_zenoh_test_publisher_put_with_attachment(
                publisher, key, key.count, payload, payload.count, attachment, attachment.count
            ) == 0)
        }
        /// Frames of one publisher arrive in order, so the marker comes last.
        func framesBeforeMarker() async throws -> (payloads: [[UInt8]], damaged: Int) {
            put(key, vector.payload, vector.attachment)
            var payloads: [[UInt8]] = []
            var damaged = 0
            let deadline = ContinuousClock.now + .seconds(15)
            while ContinuousClock.now < deadline {
                let (result, _, payload) = poll(receiver, subscription: subscription)
                switch result {
                case AXOLOTY_ZENOH_OK: payloads.append(payload)
                case AXOLOTY_ZENOH_DAMAGED_FRAME: damaged += 1
                // Reports come after the queued frames.
                case AXOLOTY_ZENOH_QUEUE_EMPTY where payloads.last == vector.payload: return (payloads.dropLast(), damaged)
                default: try await Task.sleep(for: .milliseconds(10))
                }
            }
            Issue.record("The marker did not arrive")
            return (payloads, damaged)
        }
        _ = try await publishUntilDepth(
            1, publisher: publisher, key: key, payload: [1], on: receiver, subscription: subscription
        )
        _ = try await framesBeforeMarker()

        var changedPayload = vector.payload
        changedPayload[5] ^= 1
        put(key, changedPayload, vector.attachment)
        put(Array("axoloty/1/contracts/CHN:sun/source".utf8), vector.payload, vector.attachment)
        put(key, [2], [])
        put(key, [2], Array(vector.attachment.prefix(7)))
        put(key, vector.payload, vector.attachment + [0])
        // Damage can also hit the first four bytes of the attachment.
        put(key, vector.payload, [0] + vector.attachment.dropFirst())
        // The checksum also protects a key outside the profile.
        put(Array("axoloty/contract/other".utf8), vector.payload, vector.attachment)
        let damaged = try await framesBeforeMarker()
        #expect(damaged.payloads.isEmpty)
        #expect(damaged.damaged == 7)

        #expect(publish(publisher, key: key, payload: [3]) == 0)
        put(Array("axoloty/contract/other".utf8), [4], [9, 9])
        let accepted = try await framesBeforeMarker()
        #expect(accepted.payloads == [[3], [4]])
        #expect(accepted.damaged == 0)
        #expect(axoloty_zenoh_close(receiver) == AXOLOTY_ZENOH_OK)
        axoloty_zenoh_test_publisher_close(publisher)
    }
}
#endif
