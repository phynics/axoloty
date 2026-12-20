// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// Compile-time configuration for the embedded wire routing path.
///
/// All sizes are compile-time constants so an embedded target can tune
/// them for their memory budget. The embedded path uses these static maximums
/// and rejects overflow with a structured error.
@usableFromInline
internal typealias TopicLevelStorage = InlineArray<7, Int>

internal typealias WireNestingStorage<Element> = InlineArray<32, Element>

public enum WireBufferConfig {
    /// Maximum topic string length (bytes).
    public static let maxTopicLength: Int = 256

    /// Legacy frame limit and constrained storage bound in bytes.
    public static let maxPayloadSize: Int = 2_048

    /// Maximum top-level fields retained by the borrowed JSON or CBOR index.
    public static let maxIndexedFields: Int = 24

    /// Maximum topic levels in a Coaty topic (protocol, version, namespace,
    /// event, sourceId, correlationId, postfix = 7).
    public static let maxTopicLevels: Int = TopicLevelStorage.count

    /// Maximum nesting for both profiles, including the root. Each array,
    /// object, map or CBOR tag consumes one level. Scalars consume none.
    public static let maxCBORNestingDepth: Int = WireNestingStorage<UInt8>.count
}
