// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import AxolotyWire
import CAxolotyZenoh

private typealias ZenohKeyBytes = InlineArray<256, UInt8>

#if hasFeature(Embedded)
private typealias ZenohPayloadBytes = InlineArray<2048, UInt8>

/// Fixed-inline receive storage sized to the embedded façade's common frame.
///
/// This value owns no heap allocation. Its key and payload views are borrowed
/// only for the duration of their respective `with...Bytes` calls.
public struct ZenohFrameStorage: ~Copyable {
    /// Maximum key-expression length supported by the façade, in bytes.
    public static let keyCapacity = Int(AXOLOTY_ZENOH_MAX_KEY_BYTES)
    /// Default common publication payload length supported by the façade, in bytes.
    public static let payloadCapacity = Int(AXOLOTY_ZENOH_MAX_PAYLOAD_BYTES)

    private var keyStorage: ZenohKeyBytes
    private var payloadStorage: ZenohPayloadBytes
    private var keyLength: Int
    private var payloadLength: Int

    /// Creates empty fixed-inline frame storage.
    public init() {
        keyStorage = InlineArray(repeating: 0)
        payloadStorage = InlineArray(repeating: 0)
        keyLength = 0
        payloadLength = 0
    }

    /// The number of key bytes in the last successfully polled frame.
    public var storedKeyLength: Int { keyLength }

    /// The number of payload bytes in the last successfully polled frame.
    public var storedPayloadLength: Int { payloadLength }

    /// Borrows the last polled key bytes for a synchronous operation.
    ///
    /// - Parameter body: A closure that reads the borrowed key bytes.
    /// - Returns: The closure's result.
    public func withKeyBytes<R>(_ body: (ByteSlice) -> R) -> R {
        withUnsafeBytes(of: keyStorage) { raw in
            let pointer = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            return body(ByteSlice(bytes: pointer, length: keyLength))
        }
    }

    /// Borrows the last polled payload bytes for a synchronous operation.
    ///
    /// - Parameter body: A closure that reads the borrowed payload bytes.
    /// - Returns: The closure's result.
    public func withPayloadBytes<R>(_ body: (ByteSlice) -> R) -> R {
        withUnsafeBytes(of: payloadStorage) { raw in
            let pointer = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            return body(ByteSlice(bytes: pointer, length: payloadLength))
        }
    }

    /// Copies the stored payload into an owned array and resets the storage.
    public mutating func takePayloadBytes() -> [UInt8] {
        let bytes = withPayloadBytes { $0.ownedBytes() }
        keyLength = 0
        payloadLength = 0
        return bytes
    }

    mutating func withMutableBuffers<R>(
        _ body: (UnsafeMutableBufferPointer<UInt8>, UnsafeMutableBufferPointer<UInt8>) -> R
    ) -> R {
        withUnsafeMutableBytes(of: &keyStorage) { keyRaw in
            withUnsafeMutableBytes(of: &payloadStorage) { payloadRaw in
                let keyBuffer = UnsafeMutableBufferPointer(
                    start: keyRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    count: keyRaw.count
                )
                let payloadBuffer = UnsafeMutableBufferPointer(
                    start: payloadRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    count: payloadRaw.count
                )
                keyLength = 0
                payloadLength = 0
                return body(keyBuffer, payloadBuffer)
            }
        }
    }

    mutating func setLengths(key: Int, payload: Int) {
        keyLength = key
        payloadLength = payload
    }
}
#else
/// Bounded, actual-length owned sample storage across the C/Swift boundary.
///
/// An empty `ZenohFrameStorage` owns no payload allocation. On a successful
/// `ZenohSession.poll(from:into:)`, it takes ownership of the façade's
/// actual-length payload allocation and releases it automatically on the next
/// poll, explicit release, `takePayloadBytes()`, or `deinit`.
public struct ZenohFrameStorage: ~Copyable {
    /// Maximum key-expression length supported by the façade, in bytes.
    public static let keyCapacity = Int(AXOLOTY_ZENOH_MAX_KEY_BYTES)
    /// Default common publication payload length supported by the façade, in bytes.
    public static let payloadCapacity = Int(AXOLOTY_ZENOH_MAX_PAYLOAD_BYTES)
    /// Maximum hosted reference payload length accepted by the host C façade, in bytes.
    public static let hostedReferencePayloadCapacity = Int(AXOLOTY_ZENOH_MAX_HOSTED_PAYLOAD_BYTES)

    private var keyStorage: ZenohKeyBytes
    private var ownedSample: axoloty_zenoh_sample_t
    private var hasOwnedSample: Bool
    private var mockPayload: [UInt8]
    private var keyLength: Int
    private var payloadLength: Int

    /// Creates empty owned-sample frame storage without allocating payload memory.
    public init() {
        keyStorage = InlineArray(repeating: 0)
        ownedSample = axoloty_zenoh_sample_t()
        hasOwnedSample = false
        mockPayload = []
        keyLength = 0
        payloadLength = 0
    }

    deinit {
        if hasOwnedSample {
            var sample = ownedSample
            axoloty_zenoh_sample_release(&sample)
        }
    }

    /// The number of key bytes in the last successfully polled frame.
    public var storedKeyLength: Int { keyLength }

    /// The number of payload bytes in the last successfully polled frame.
    public var storedPayloadLength: Int { payloadLength }

    /// Releases any owned C or mock payload storage and resets lengths to zero.
    public mutating func release() {
        if hasOwnedSample {
            axoloty_zenoh_sample_release(&ownedSample)
            hasOwnedSample = false
        }
        if !mockPayload.isEmpty {
            mockPayload.removeAll(keepingCapacity: false)
        }
        keyLength = 0
        payloadLength = 0
    }

    /// Borrows the last polled key bytes for a synchronous operation.
    ///
    /// - Parameter body: A closure that reads the borrowed key bytes.
    /// - Returns: The closure's result.
    public func withKeyBytes<R>(_ body: (ByteSlice) -> R) -> R {
        if hasOwnedSample {
            return withUnsafeBytes(of: ownedSample.key) { raw in
                let pointer = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                return body(ByteSlice(bytes: pointer, length: keyLength))
            }
        }
        return withUnsafeBytes(of: keyStorage) { raw in
            let pointer = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            return body(ByteSlice(bytes: pointer, length: keyLength))
        }
    }

    /// Borrows the last polled payload bytes for a synchronous operation.
    ///
    /// - Parameter body: A closure that reads the borrowed payload bytes.
    /// - Returns: The closure's result.
    public func withPayloadBytes<R>(_ body: (ByteSlice) -> R) -> R {
        if hasOwnedSample {
            guard payloadLength > 0, let pointer = ownedSample.payload else {
                return body(.empty)
            }
            return body(ByteSlice(bytes: pointer, length: payloadLength))
        }
        guard payloadLength > 0 else { return body(.empty) }
        return mockPayload.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return body(.empty) }
            return body(ByteSlice(bytes: base, length: payloadLength))
        }
    }

    /// Copies the polled payload into an exact-length array and immediately
    /// releases the C façade's owned allocation.
    public mutating func takePayloadBytes() -> [UInt8] {
        let bytes = withPayloadBytes { $0.ownedBytes() }
        release()
        return bytes
    }

    mutating func storeOwnedSample(_ sample: axoloty_zenoh_sample_t) {
        release()
        ownedSample = sample
        hasOwnedSample = true
        keyLength = Int(sample.key_length)
        payloadLength = Int(sample.payload_length)
    }

    mutating func storeMockFrame(key: [UInt8], payload: [UInt8]) {
        release()
        let boundedKeyCount = min(key.count, Self.keyCapacity)
        withUnsafeMutableBytes(of: &keyStorage) { keyRaw in
            guard let base = keyRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for index in 0..<boundedKeyCount {
                base[index] = key[index]
            }
        }
        mockPayload = payload.withUnsafeBufferPointer { Array($0) }
        keyLength = boundedKeyCount
        payloadLength = payload.count
    }
}
#endif
#endif
