// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyProtocol) import AxolotyWire

/// The decision for an offer that answers Discover by object type alone.
/// Wire rejection and delivery to a raw handler are separate from this decision.
@_spi(AxolotyExperimental) @_spi(AxolotyRuntimeAdapter)
public enum ProtocolDiscoverMatch: Equatable, Sendable {
    /// At least one complete name matched. Answer once.
    case match
    /// The list was empty or every name differed.
    case noMatch
    /// A selector is missing or requires a wider offer.
    case unsupportedSelector
    /// A member was not text or the list exceeded 512 names.
    case invalidList

    /// Evaluates a Discover while its frame is borrowed.
    ///
    /// - Parameters:
    ///   - reader: The binding's reader with the deployment frame bound.
    ///   - objectType: The exact, unescaped UTF-8 name of the offered object.
    /// - Returns: A decision that retains no bytes from the request.
    /// - Throws: `WireDecodeError` for a malformed envelope or wrong field kind.
    @_spi(AxolotyExperimental)
    public static func evaluate(
        _ reader: borrowing WireReader, objectType: StaticString
    ) throws(WireDecodeError) -> Self {
        let request = try DiscoverWireData(from: reader)
        let name = ByteSlice(bytes: objectType.utf8Start, length: objectType.utf8CodeUnitCount)
        return evaluate(reader, request: request) { $0.equals(utf8: name) }
    }

    /// Evaluates the same offer across the host's ordered registrations.
    ///
    /// - Parameters:
    ///   - reader: The reader that decoded the request.
    ///   - request: The decoded Discover.
    ///   - matches: Checks one borrowed name without invoking a handler.
    /// - Returns: The decision after checking every member of the list.
    @_spi(AxolotyRuntimeAdapter)
    public static func evaluate(
        _ reader: borrowing WireReader, request: DiscoverWireData, matches: (WireStringContent) -> Bool
    ) -> Self {
        guard request.objectTypes != nil, request.objectId == nil,
              request.coreTypes == nil, request.externalId == nil else { return .unsupportedSelector }
        return matchTypes(reader, matches: matches)
    }

    /// Checks the list shared by Discover, ID-qualified Discover and Query.
    ///
    /// - Parameters:
    ///   - reader: The reader after the caller checked the other selectors.
    ///   - matches: Tests one encoded name. Any selection is provisional.
    /// - Returns: A late invalid member overrides all earlier hits.
    @_spi(AxolotyRuntimeAdapter)
    public static func matchTypes(_ reader: borrowing WireReader, matches: (WireStringContent) -> Bool) -> Self {
        var found = false
        let valid = reader.visitStringArray("objectTypes", maximumCount: 512) { content in
            // A later name can select an earlier registration.
            if matches(content) { found = true }
        }
        guard valid else { return .invalidList }
        return found ? .match : .noMatch
    }
}
