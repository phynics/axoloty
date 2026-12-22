// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// A format-neutral wire codec bound to one ``WireProfile``.
///
/// The codec is the format seam selected by a transport binding at
/// composition time. It constructs ``WireReader`` and ``WireWriter`` values
/// whose accessor and writer method names stay profile-neutral; the JSON or
/// CBOR engine behind them is selected by ``profile`` and never appears as a
/// conditional in caller code. Every wire DTO therefore decodes and encodes
/// both profiles from one implementation.
///
/// The default engine remains JSON, so a reader or writer constructed
/// directly through ``WireReader`` or ``WireWriter`` keeps the sealed
/// `coaty/3` byte contract.
public struct WireCodec: Sendable, Equatable {
    /// The wire profile whose encoding this codec selects.
    public let profile: WireProfile

    private let configuredLimit: Int?

    /// Frame limit for reading and validation, excluding route and packet overhead.
    /// Only an explicit limit also caps caller-owned output buffers and bare IO values.
    public var maximumPayloadBytes: Int { configuredLimit ?? WireBufferConfig.maxPayloadSize }

    /// Creates a codec for one wire profile.
    ///
    /// - Parameter profile: The profile whose payloads this codec reads and
    ///   writes. The binding selects exactly one profile at composition
    ///   time; there is no per-message negotiation.
    public init(profile: WireProfile) {
        self.profile = profile
        self.configuredLimit = nil
    }

    /// Creates a codec with a finite frame bound. This does not allocate
    /// storage or change structural, route, runtime or transport limits.
    ///
    /// - Parameters:
    ///   - profile: The encoding selected by the binding.
    ///   - maximumPayloadBytes: Largest complete encoded frame. Nonpositive
    ///     values admit no nonempty frame.
    public init(profile: WireProfile, maximumPayloadBytes: Int) {
        self.profile = profile
        self.configuredLimit = max(0, maximumPayloadBytes)
    }

    /// Applies the processor's frame bound, respecting any explicit codec cap.
    ///
    /// - Parameter limit: Maximum payload admitted by the composition.
    /// - Returns: A codec bound to the effective capacity.
    @_spi(AxolotyProtocol) public func constrained(to limit: Int) -> WireCodec {
        WireCodec(profile: profile, maximumPayloadBytes: min(limit, configuredLimit ?? limit))
    }

    /// Creates a format-neutral reader over borrowed payload bytes.
    ///
    /// `coaty/3` reads tokenize JSON once into bounded borrowed slots;
    /// `axoloty/1` reads index one deterministic CBOR map the same way. The
    /// returned reader borrows the input: use it only while the caller's
    /// buffer stays pinned, and copy any borrowed field before an
    /// asynchronous or isolation-domain boundary.
    ///
    /// - Parameters:
    ///   - bytes: A pointer to the borrowed payload bytes.
    ///   - length: The number of valid payload bytes.
    /// - Returns: A reader over the payload in this codec's format.
    ///
    /// In a build without `_JSONCore`, a `.coaty3JSON` reader records
    /// ``WireDecodeError/Reason/invalidValue``. Its `validate()` method and
    /// wire DTO decoders throw that error; field accessors return `nil`.
    public func reader(bytes: UnsafePointer<UInt8>, length: Int) -> WireReader {
        switch profile {
        case .coaty3JSON:
            #if canImport(_JSONCore)
            return WireReader(bytes: bytes, length: length, maximumPayloadBytes: maximumPayloadBytes)
            #else
            return WireReader(
                bytes: bytes,
                length: length,
                failure: WireDecodeError(.invalidValue)
            )
            #endif
        case .axoloty1CBOR:
            return WireReader(cborBytes: bytes, length: length, maximumPayloadBytes: maximumPayloadBytes)
        }
    }

    /// Indexes a borrowed frame using caller-owned scratch for JSON.
    ///
    /// - Parameters:
    ///   - bytes: Input kept alive through the last read.
    ///   - length: Number of valid payload bytes.
    ///   - workspace: At least 32 bytes for JSON. CBOR uses no external scratch.
    /// - Returns: A reader whose validation reports capacity or syntax errors.
    @_spi(AxolotyRuntimeAdapter) public func reader<Workspace: WireParserWorkspace & ~Copyable>(
        bytes: UnsafePointer<UInt8>, length: Int, workspace: inout Workspace
    ) -> WireReader {
        #if canImport(_JSONCore)
        if profile == .coaty3JSON {
            return WireReader(bytes: bytes, length: length, maximumPayloadBytes: maximumPayloadBytes,
                              workspace: &workspace)
        }
        #endif
        return reader(bytes: bytes, length: length)
    }

    /// Reports whether `bytes` contains one complete JSON value.
    ///
    /// This profile-specific validation entry point is available in every
    /// build. A CBOR-only build returns `false` because it has no JSON parser;
    /// a `.coaty3JSON` reader reports a typed validation error without it.
    ///
    /// - Parameter bytes: The borrowed encoded value to validate.
    /// - Returns: `true` when this codec selects JSON and the bytes form one
    ///   complete JSON value.
    @_spi(AxolotyObjectModel) public func isValidJSONValue(_ bytes: ByteSlice) -> Bool {
        guard profile == .coaty3JSON else { return false }
        #if canImport(_JSONCore)
        return WireReader.isValidJSONValue(bytes, maximumPayloadBytes: maximumPayloadBytes)
        #else
        return false
        #endif
    }

    /// Creates a format-neutral writer into a caller-owned buffer.
    ///
    /// `coaty/3` writers emit JSON exactly as before; `axoloty/1` writers
    /// emit deterministic CBOR, including the RFC 8949 §4.2.1 map-key order.
    ///
    /// - Parameters:
    ///   - buffer: A caller-owned byte buffer the writer encodes into.
    ///   - capacity: The number of bytes available at `buffer`.
    /// - Returns: A writer limited by the physical buffer and any explicit frame cap.
    ///   A profile-only codec retains the caller's full output capacity and
    ///   the legacy validation limit for raw fragments.
    public func writer(buffer: UnsafeMutablePointer<UInt8>, capacity: Int) -> WireWriter {
        WireWriter(buffer: buffer, capacity: capacity, profile: profile, configuredLimit: configuredLimit)
    }

    /// Returns whether a payload is acceptable as a bare IO value.
    ///
    /// Both `coaty/3` and `axoloty/1` admit any nonempty bare IO value payload
    /// without guessing JSON from its leading byte; payloads that must be JSON
    /// are validated at the boundary that explicitly claims JSON. Empty
    /// payloads and values exceeding an explicit frame cap are rejected.
    /// In a build without `_JSONCore`, `.coaty3JSON` has
    /// no parser and rejects every payload.
    ///
    /// - Parameter payload: The borrowed bare-value payload to accept.
    /// - Returns: Whether the payload passes the profile's bare-value gate.
    public func isValidBareValue(_ payload: ByteSlice) -> Bool {
        guard payload.length > 0 else { return false }
        if let configuredLimit, payload.length > configuredLimit { return false }
        switch profile {
        case .coaty3JSON:
            #if canImport(_JSONCore)
            return true
            #else
            return false
            #endif
        case .axoloty1CBOR:
            return true
        }
    }

    /// Copies string content after the profile's string decoding.
    ///
    /// `coaty/3` string content carries JSON escape sequences, which are
    /// decoded while copying. `axoloty/1` string content is plain UTF-8,
    /// which is validated while copying.
    ///
    /// - Parameters:
    ///   - content: The borrowed string content returned by
    ///     ``WireReader/readString(_:)``.
    ///   - output: Fixed storage receiving the decoded UTF-8 bytes.
    /// - Returns: The number of decoded bytes written.
    /// - Throws: ``WireDecodeError`` for malformed escapes, invalid UTF-8,
    ///   or capacity exhaustion.
    public func copyDecodedString<let capacity: Int>(
        _ content: ByteSlice,
        into output: inout InlineArray<capacity, UInt8>
    ) throws(WireDecodeError) -> Int {
        switch profile {
        case .coaty3JSON:
            #if canImport(_JSONCore)
            return try content.copyDecodedJSONString(into: &output)
            #else
            throw WireDecodeError(.invalidValue, byteOffset: content.length)
            #endif
        case .axoloty1CBOR:
            guard content.isValidUTF8() else {
                throw WireDecodeError(.invalidUTF8, byteOffset: content.length)
            }
            guard content.length <= capacity else {
                throw WireDecodeError(.payloadExceedsLimit, byteOffset: content.length)
            }
            content.withBytes { pointer, count in
                for index in 0..<count {
                    output[index] = pointer.load(fromByteOffset: index, as: UInt8.self)
                }
            }
            return content.length
        }
    }
}
