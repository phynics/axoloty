// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire

/// One numbered message of a probe host.
///
/// On the wire it is the Channel payload `{"privateData": {"body": <bytes>}}`.
/// The body holds the run, the sequence number, the send time and the sender
/// name, then padding, and ends with a checksum over everything before it.
package struct ProbeMessage: Equatable, Sendable {
    /// The name of the sending host. It is also the identifier of its Channel.
    package let sender: String
    /// When the sending process started, in milliseconds since 1970.
    ///
    /// Sequence numbers begin again with each process. A receiver tells a
    /// restarted sender from a lost message by this value.
    package let run: UInt64
    /// The number of this message in its run, from 1.
    package let sequence: UInt64
    /// When the message was sent, in milliseconds since 1970.
    package let sentMS: UInt64

    package init(sender: String, run: UInt64, sequence: UInt64, sentMS: UInt64) {
        self.sender = sender
        self.run = run
        self.sequence = sequence
        self.sentMS = sentMS
    }

    /// Three numbers, the length of the name and the checksum.
    private static let fixedBytes = 3 * 8 + 1 + 8
    /// Room for the two map headers, the two keys and the head of the body.
    private static let envelopeBytes = 32

    /// The smallest body that holds a message of `sender`.
    package static func minimumBodyBytes(sender: String) -> Int {
        fixedBytes + sender.utf8.count
    }

    /// Encodes the message as a Channel payload.
    ///
    /// - Parameter bodyBytes: The size of the body. A smaller value than
    ///   ``minimumBodyBytes(sender:)`` gives the smallest body.
    package func payload(bodyBytes: Int) throws(WireEncodeError) -> [UInt8] {
        let name = Array(sender.utf8)
        guard name.count <= Int(UInt8.max) else { throw .invalidValue }
        let size = max(bodyBytes, Self.minimumBodyBytes(sender: sender))
        var body: [UInt8] = []
        body.reserveCapacity(size)
        for number in [run, sequence, sentMS] { Self.append(number, to: &body) }
        body.append(UInt8(name.count))
        body.append(contentsOf: name)
        while body.count < size - 8 {
            body.append(UInt8(truncatingIfNeeded: sequence &+ UInt64(body.count)))
        }
        Self.append(Self.checksum(of: body), to: &body)

        var payload = [UInt8](repeating: 0, count: body.count + Self.envelopeBytes)
        let written = payload.withUnsafeMutableBufferPointer { buffer in
            Result { () throws(WireEncodeError) -> Int in
                guard let base = buffer.baseAddress else { throw .bufferOverflow }
                var writer = CBORWriter(buffer: base, capacity: buffer.count)
                try writer.writeMapHeader(1)
                try writer.writeTextString(Self.slice("privateData"))
                try writer.writeMapHeader(1)
                try writer.writeTextString(Self.slice("body"))
                try body.withUnsafeBufferPointer { bytes throws(WireEncodeError) in
                    guard let start = bytes.baseAddress else { throw .invalidValue }
                    try writer.writeByteString(bytes: start, length: bytes.count)
                }
                return writer.position
            }
        }
        payload.removeLast(payload.count - (try written.get()))
        return payload
    }

    /// Decodes a Channel payload.
    ///
    /// - Returns: The message, or `nil` if any byte differs from what a probe sends.
    package static func decode(_ payload: [UInt8]) -> ProbeMessage? {
        payload.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return nil }
            var reader = CBORReader(bytes: base, length: buffer.count, maximumStringLength: buffer.count)
            guard let body = try? readBody(&reader), reader.isAtEnd else { return nil }
            return body.withBytes { start, count in
                decodeBody(UnsafeRawBufferPointer(start: start, count: count))
            }
        }
    }

    private static func readBody(_ reader: inout CBORReader) throws(WireDecodeError) -> ByteSlice? {
        guard try reader.readMapHeader() == 1, try reader.readTextString().equals("privateData"),
              try reader.readMapHeader() == 1, try reader.readTextString().equals("body") else { return nil }
        return try reader.readByteString()
    }

    private static func decodeBody(_ body: UnsafeRawBufferPointer) -> ProbeMessage? {
        guard body.count >= fixedBytes else { return nil }
        let covered = body.count - 8
        guard checksum(UnsafeRawBufferPointer(rebasing: body[..<covered])) == number(in: body, at: covered) else {
            return nil
        }
        let nameEnd = 25 + Int(body[24])
        guard nameEnd <= covered else { return nil }
        return ProbeMessage(
            sender: String(decoding: body[25..<nameEnd], as: UTF8.self),
            run: number(in: body, at: 0),
            sequence: number(in: body, at: 8),
            sentMS: number(in: body, at: 16)
        )
    }

    /// The checksum of `bytes`.
    package static func checksum(of bytes: [UInt8]) -> UInt64 {
        bytes.withUnsafeBytes { checksum($0) }
    }

    /// A 64-bit checksum, eight bytes at a time.
    ///
    /// Each step is reversible, so a change inside one word always changes the
    /// result. It is fast enough for the reader to keep up with a burst.
    private static func checksum(_ bytes: UnsafeRawBufferPointer) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325 ^ UInt64(bytes.count)
        func mix(_ word: UInt64) {
            hash = (hash ^ word) &* 0x9E37_79B9_7F4A_7C15
            hash ^= hash >> 32
        }
        var offset = 0
        while offset + 8 <= bytes.count {
            mix(number(in: bytes, at: offset))
            offset += 8
        }
        while offset < bytes.count {
            mix(UInt64(bytes[offset]))
            offset += 1
        }
        return hash
    }

    private static func number(in bytes: UnsafeRawBufferPointer, at offset: Int) -> UInt64 {
        UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
    }

    private static func append(_ number: UInt64, to bytes: inout [UInt8]) {
        withUnsafeBytes(of: number.bigEndian) { bytes.append(contentsOf: $0) }
    }

    private static func slice(_ key: StaticString) -> ByteSlice {
        ByteSlice(bytes: key.utf8Start, length: key.utf8CodeUnitCount)
    }
}
