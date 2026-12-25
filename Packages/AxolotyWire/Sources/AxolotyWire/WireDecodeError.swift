// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// A structured, allocation-free decode error for the wire codec.
///
/// Designed for typed throws under Embedded Swift. Carries a machine-readable
/// reason, the byte offset where decoding failed, and an optional field name
/// (as a StaticString, so no allocation).
public struct WireDecodeError: Error, Sendable {
    /// The machine-readable failure reason.
    public let reason: Reason
    /// The byte offset in the input where decoding failed.
    public let byteOffset: Int
    /// The name of the field being decoded when the failure occurred, if any.
    public let field: StaticString?

    /// The categorized cause of a decode failure.
    public enum Reason: Sendable {
        /// An unexpected byte was encountered at the current position.
        case unexpectedToken(expected: StaticString, actual: UInt8?)
        /// A required field was absent from the JSON object.
        case missingField
        /// A field's value did not match the expected type.
        case typeMismatch(expected: StaticString)
        /// The input contained invalid UTF-8.
        case invalidUTF8
        /// The input ended before decoding completed.
        case unexpectedEndOfInput
        /// A UUID field did not parse as a valid 36-byte hyphenated string.
        case malformedUUID
        /// The topic did not parse as a valid Coaty topic.
        case malformedTopic
        /// An integer field's value overflowed the target `Int` width.
        case integerOverflow
        /// The topic length exceeded ``WireBufferConfig.maxTopicLength``.
        case topicExceedsLimit
        /// The payload length exceeded the active frame bound, or the
        /// duplicate-key check of an unsorted CBOR map or of a nested JSON
        /// object exceeded its work limit.
        case payloadExceedsLimit
        /// The caller-provided parser workspace is too small for the container stack.
        case workspaceExceedsLimit
        /// The bounded top-level field index could not accept another field.
        case fieldIndexOverflow
        /// A top-level key, or a key of a nested JSON object, occurred more than once.
        case duplicateField
        /// A JSON number did not follow the required grammar.
        case invalidNumber
        /// A decoded field value violated its domain constraints.
        case invalidValue
        /// A JSON string contained an invalid escape or surrogate sequence.
        case invalidEscape
        /// JSON containers were mismatched or exceeded the nesting limit.
        case invalidNesting
        /// A JSON literal was misspelled or truncated.
        case invalidLiteral
        /// A CBOR item used an indefinite-length encoding, which the
        /// deterministic profile forbids.
        case cborIndefiniteLength
        /// A CBOR initial byte used a reserved additional-information value.
        case cborInvalidAdditionalInfo
        /// A CBOR integer or length was not encoded in its shortest form.
        case cborNonMinimalInteger
        /// A CBOR item declared a major type other than the one expected.
        case cborUnexpectedMajorType(expected: UInt8)
        /// A CBOR semantic tag was outside the profile allow-list.
        case cborUnsupportedTag
        /// A CBOR map contained the same key more than once.
        case cborDuplicateMapKey
        /// CBOR containers exceeded the configured nesting bound.
        case cborNestingTooDeep
        /// A CBOR simple value was reserved or undefined.
        case cborUnsupportedSimpleValue
    }

    /// Creates a decode error.
    ///
    /// - Parameters:
    ///   - reason: The categorized failure reason.
    ///   - byteOffset: The byte offset where decoding failed. Defaults to 0.
    ///   - field: The field name being decoded, if applicable.
    public init(_ reason: Reason, byteOffset: Int = 0, field: StaticString? = nil) {
        self.reason = reason
        self.byteOffset = byteOffset
        self.field = field
    }
}
