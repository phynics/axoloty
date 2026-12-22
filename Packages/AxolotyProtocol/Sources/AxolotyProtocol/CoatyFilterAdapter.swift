// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyObjectModel
import AxolotyWire

#if canImport(_JSONCore)
/// Protocol-owned adaptation of a Coaty `objectFilter` wire value.
///
/// The adapter owns only the bounded predicate program. JSON tokenization and
/// semantic evaluation remain in ``AxolotyObjectModel``; this type supplies
/// the protocol boundary and the query-event optional-filter policy. An absent
/// query filter creates an empty predicate, which matches every object as
/// required by the Coaty filter contract.
public struct CoatyFilterAdapter<let nodeCapacity: Int, let pathCapacity: Int, let literalCapacity: Int, let arenaCapacity: Int>: ~Copyable {
    private let predicate: ObjectPredicate<nodeCapacity, pathCapacity, literalCapacity, arenaCapacity>

    /// Creates an adapter with no filter, matching every object.
    public init() {
        predicate = ObjectPredicate()
    }

    /// Decodes and owns one raw Coaty `objectFilter` value.
    ///
    /// - Parameter objectFilter: A borrowed complete JSON filter value. The
    ///   adapter copies all predicate paths and operands before returning.
    /// - Throws: ``ProtocolError`` with ``ProtocolError/Code/malformedPayload``
    ///   when the filter is not a valid bounded Coaty predicate.
    public init(decoding objectFilter: ByteSlice) throws(ProtocolError) {
        do throws(ObjectError) {
            predicate = try ObjectPredicate(decoding: objectFilter)
        } catch {
            throw ProtocolError(.malformedPayload, detail: UInt16(error.reason.rawValue))
        }
    }

    /// Decodes a borrowed filter under the enclosing frame bound.
    ///
    /// - Parameters:
    ///   - objectFilter: Complete borrowed JSON filter.
    ///   - maximumPayloadBytes: Frame capacity independent of predicate storage.
    /// - Throws: ``ProtocolError`` on malformed input or insufficient capacity.
    @_spi(AxolotyRuntimeAdapter) public init(decoding objectFilter: ByteSlice, maximumPayloadBytes: Int) throws(ProtocolError) {
        do throws(ObjectError) {
            predicate = try ObjectPredicate(decoding: objectFilter, maximumPayloadBytes: maximumPayloadBytes)
        } catch {
            let code: ProtocolError.Code = error.reason == .capacityExceeded ? .capacityExceeded : .malformedPayload
            throw ProtocolError(code, detail: UInt16(error.reason.rawValue))
        }
    }

    /// Creates an adapter from a decoded query event.
    ///
    /// A query without `objectFilter` is the protocol's match-all form.
    /// The query DTO retains only a borrowed view, while this adapter owns its
    /// decoded predicate and therefore does not retain the query buffer.
    public init(query: borrowing QueryWireData) throws(ProtocolError) {
        guard let objectFilter = query.objectFilter else {
            self.init()
            return
        }
        try self.init(decoding: objectFilter)
    }

    /// Creates a bounded adapter for a decoded query.
    ///
    /// - Parameters:
    ///   - query: Query containing an optional JSON filter.
    ///   - maximumPayloadBytes: Frame capacity used to validate the filter.
    /// - Throws: ``ProtocolError`` on malformed input or insufficient capacity.
    @_spi(AxolotyRuntimeAdapter) public init(query: borrowing QueryWireData, maximumPayloadBytes: Int) throws(ProtocolError) {
        guard let objectFilter = query.objectFilter else {
            self.init()
            return
        }
        try self.init(decoding: objectFilter, maximumPayloadBytes: maximumPayloadBytes)
    }

    /// Tests a bounded dynamic object without copying its fields.
    public borrowing func matches<let byteCapacity: Int, let fieldCapacity: Int>(
        object: borrowing BoundedDynamicObject<byteCapacity, fieldCapacity>
    ) -> Bool {
        predicate.matches(object: object)
    }

    /// Encodes the owned filter value for a query event's `objectFilter`
    /// member. Object-type and core-type query selectors remain owned by the
    /// query DTO and are intentionally outside this adapter.
    public borrowing func encode(to writer: inout WireWriter) throws(WireEncodeError) {
        try predicate.encode(to: &writer)
    }
}
#endif
