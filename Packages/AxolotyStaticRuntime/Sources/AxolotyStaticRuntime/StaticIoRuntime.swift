// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyObjectModel
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire

extension StaticRuntime {
    /// Publishes one typed IO value through active associations.
    ///
    /// - Parameters:
    ///   - value: Borrowed application value encoded during this call.
    ///   - source: Registered source handle.
    ///   - nowMS: Wrapping monotonic time in milliseconds.
    /// - Returns: The bounded publication admission result.
    public mutating func publishIoValue<Value: IoEndpointValue>(
        _ value: borrowing Value,
        from source: IoSource<Value>,
        nowMS: UInt32
    ) -> IoPublicationReceipt {
        core.publishIoValue(value, from: source, nowMS: nowMS)
    }

    /// Returns the processor-owned source association projection.
    ///
    /// - Parameter source: Registered source handle.
    /// - Returns: Current complete association state.
    /// - Throws: ``ProtocolError`` when the handle is stale or foreign.
    public borrowing func ioAssociationState<Value: IoEndpointValue>(
        of source: IoSource<Value>
    ) throws(ProtocolError) -> IoAssociationState {
        try core.ioAssociationState(of: source)
    }

    /// Returns the processor-owned actor association projection.
    ///
    /// - Parameter actor: Registered actor handle.
    /// - Returns: Current complete association state.
    /// - Throws: ``ProtocolError`` when the handle is stale or foreign.
    public borrowing func ioAssociationState<Value: IoEndpointValue>(
        of actor: IoActor<Value>
    ) throws(ProtocolError) -> IoAssociationState {
        try core.ioAssociationState(of: actor)
    }

    /// Visits the current source projection when its generation changed.
    ///
    /// - Parameters:
    ///   - source: Registered source handle.
    ///   - generation: Last generation observed by the caller.
    ///   - body: Synchronous visitor for the complete current snapshot.
    /// - Returns: `true` when `body` received a newer snapshot.
    /// - Throws: ``ProtocolError`` when the handle is stale or foreign.
    public borrowing func visitIoAssociationState<Value: IoEndpointValue>(
        of source: IoSource<Value>,
        after generation: UInt32,
        _ body: (borrowing IoAssociationState) -> Void
    ) throws(ProtocolError) -> Bool {
        try core.visitIoAssociationState(of: source, after: generation, body)
    }

    /// Visits the current actor projection when its generation changed.
    ///
    /// - Parameters:
    ///   - actor: Registered actor handle.
    ///   - generation: Last generation observed by the caller.
    ///   - body: Synchronous visitor for the complete current snapshot.
    /// - Returns: `true` when `body` received a newer snapshot.
    /// - Throws: ``ProtocolError`` when the handle is stale or foreign.
    public borrowing func visitIoAssociationState<Value: IoEndpointValue>(
        of actor: IoActor<Value>,
        after generation: UInt32,
        _ body: (borrowing IoAssociationState) -> Void
    ) throws(ProtocolError) -> Bool {
        try core.visitIoAssociationState(of: actor, after: generation, body)
    }

    /// Sends the pending latest value of the first source that is due.
    ///
    /// One call sends at most one value, and only if all actions were drained. To
    /// send all values that are due, drain and call again until the result is 0.
    ///
    /// - Parameter nowMS: Wrapping monotonic time in milliseconds.
    /// - Returns: 1 if a value was accepted for publication, and 0 otherwise.
    @discardableResult
    public mutating func flushIo(nowMS: UInt32) -> Int {
        core.flushIo(nowMS: nowMS)
    }

    /// Registers a typed, fixed-representation IO source.
    ///
    /// - Parameters:
    ///   - metadata: Source metadata consumed by registration.
    ///   - valueType: Concrete value type used for publication.
    ///   - publication: Local publication timing policy.
    /// - Returns: A provenance-bound source handle.
    /// - Throws: ``ProtocolError`` with `.unsupportedCapability` on `axoloty/1`,
    ///   or another protocol error if registration cannot commit atomically.
    public mutating func registerIoSource<Value: IoValue>(
        metadata: consuming Object<IoSourceMetadata>,
        as valueType: Value.Type,
        publication: IoPublicationPolicy = .immediate
    ) throws(ProtocolError) -> IoSource<Value> {
        try core.registerIoSource(metadata: metadata, as: valueType, publication: publication)
    }

    /// Registers a source whose dynamic representation is fixed by the caller.
    ///
    /// - Parameters:
    ///   - metadata: Source metadata consumed by registration.
    ///   - representation: Representation accepted by this endpoint.
    ///   - publication: Local publication timing policy.
    /// - Returns: A provenance-bound dynamic source handle.
    /// - Throws: ``ProtocolError`` with `.unsupportedCapability` on `axoloty/1`,
    ///   or another protocol error if registration cannot commit atomically.
    public mutating func registerDynamicIoSource(
        metadata: consuming Object<IoSourceMetadata>,
        representation: IoValueRepresentation,
        publication: IoPublicationPolicy = .immediate
    ) throws(ProtocolError) -> IoSource<DynamicIoValue> {
        try core.registerDynamicIoSource(
            metadata: metadata,
            representation: representation,
            publication: publication
        )
    }

    /// Registers a macro-generated synchronous IO actor.
    ///
    /// - Parameters:
    ///   - metadata: Actor metadata consumed by registration.
    ///   - handler: Generated handler entry and numeric context.
    ///   - recommendedUpdateRateMS: Optional association recommendation.
    /// - Returns: A provenance-bound actor handle.
    /// - Throws: ``ProtocolError`` with `.unsupportedCapability` on `axoloty/1`,
    ///   or another protocol error if registration cannot commit atomically.
    public mutating func registerIoActor<Handler: StaticIoActorHandler>(
        metadata: consuming Object<IoActorMetadata>,
        handler: StaticIoHandler<Handler>,
        recommendedUpdateRateMS: UInt32? = nil
    ) throws(ProtocolError) -> IoActor<Handler.Value> {
        try core.registerIoActor(
            metadata: metadata,
            handler: handler,
            recommendedUpdateRateMS: recommendedUpdateRateMS
        )
    }

    /// Registers a dynamic actor with a fixed accepted representation.
    ///
    /// - Parameters:
    ///   - metadata: Actor metadata consumed by registration.
    ///   - representation: Representation accepted by this endpoint.
    ///   - handler: Generated dynamic handler entry and numeric context.
    ///   - recommendedUpdateRateMS: Optional association recommendation.
    /// - Returns: A provenance-bound dynamic actor handle.
    /// - Throws: ``ProtocolError`` with `.unsupportedCapability` on `axoloty/1`,
    ///   or another protocol error if registration cannot commit atomically.
    public mutating func registerDynamicIoActor<Handler: StaticIoActorHandler>(
        metadata: consuming Object<IoActorMetadata>,
        representation: IoValueRepresentation,
        handler: StaticIoHandler<Handler>,
        recommendedUpdateRateMS: UInt32? = nil
    ) throws(ProtocolError) -> IoActor<DynamicIoValue> where Handler.Value == DynamicIoValue {
        try core.registerDynamicIoActor(
            metadata: metadata,
            representation: representation,
            handler: handler,
            recommendedUpdateRateMS: recommendedUpdateRateMS
        )
    }

    /// Replays a retained source Advertise operation through the ordinary path.
    ///
    /// - Parameter source: Previously registered source handle.
    /// - Throws: ``ProtocolError`` when the handle or replay is invalid.
    public mutating func replayIoAdvertisement<Value: IoEndpointValue>(
        for source: IoSource<Value>
    ) throws(ProtocolError) {
        try core.replayIoAdvertisement(for: source)
    }

    /// Replays a retained actor Advertise operation through the ordinary path.
    ///
    /// - Parameter actor: Previously registered actor handle.
    /// - Throws: ``ProtocolError`` when the handle or replay is invalid.
    public mutating func replayIoAdvertisement<Value: IoEndpointValue>(
        for actor: IoActor<Value>
    ) throws(ProtocolError) {
        try core.replayIoAdvertisement(for: actor)
    }
}
