// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyObjectModel
import AxolotySensorThingsModel
import AxolotyProtocol
@_spi(AxolotyProtocol) import AxolotyWire

/// The bounded predicate representation accepted by the Thing-driven Sensor
/// registry. The predicate is encoded into the query during configuration and
/// is never borrowed by the runtime module.
public typealias SensorThingsObjectPredicate = ObjectPredicate<64, 16, 16, 2048>

/// The kind of change reported by a Thing-driven Sensor catalogue.
public enum SensorThingsCatalogueChangeKind: Sendable, Equatable {
    /// A Sensor was added to the catalogue.
    case added
    /// A Sensor or its Thing snapshot changed.
    case changed
    /// A Sensor was removed from the catalogue.
    case removed
}

/// One bounded Sensor/Thing pair in a Thing-driven catalogue.
public struct SensorThingsCatalogueEntry: Sendable {
    /// The registered Sensor snapshot.
    public let sensor: SensorThingsObjectSnapshot<Sensor>
    /// The registered parent Thing snapshot.
    public let thing: SensorThingsObjectSnapshot<Thing>

    init(sensor: SensorThingsObjectSnapshot<Sensor>, thing: SensorThingsObjectSnapshot<Thing>) {
        self.sensor = sensor
        self.thing = thing
    }
}

/// A deterministic change to a Thing-driven Sensor catalogue.
public struct SensorThingsCatalogueChange: Sendable {
    /// The operation that changed the catalogue.
    public let kind: SensorThingsCatalogueChangeKind
    /// The Sensor involved in the change, when one remains available.
    public let sensor: SensorThingsObjectSnapshot<Sensor>?
    /// The Thing involved in the change, when one remains available.
    public let thing: SensorThingsObjectSnapshot<Thing>?
    /// The complete sorted catalogue after this change.
    public let total: [SensorThingsCatalogueEntry]

    init(
        kind: SensorThingsCatalogueChangeKind,
        sensor: SensorThingsObjectSnapshot<Sensor>?,
        thing: SensorThingsObjectSnapshot<Thing>?,
        total: [SensorThingsCatalogueEntry]
    ) {
        self.kind = kind
        self.sensor = sensor
        self.thing = thing
        self.total = total
    }
}

/// A Thing-driven observation delivery containing all related context.
public struct ThingSensorObservationDelivery: Sendable {
    /// The observation object received on the Sensor-ID Channel.
    public let observation: SensorThingsObjectSnapshot<Observation>
    /// The registered Sensor that owns the observation.
    public let sensor: SensorThingsObjectSnapshot<Sensor>
    /// The registered parent Thing.
    public let thing: SensorThingsObjectSnapshot<Thing>
    /// The normalized runtime event context.
    public let context: RuntimeEventContext

    init(
        observation: SensorThingsObjectSnapshot<Observation>,
        sensor: SensorThingsObjectSnapshot<Sensor>,
        thing: SensorThingsObjectSnapshot<Thing>,
        context: RuntimeEventContext
    ) {
        self.observation = observation
        self.sensor = sensor
        self.thing = thing
        self.context = context
    }
}

/// The two owned streams produced by a Thing-driven Sensor registry.
public struct ThingSensorObservationStreams: Sendable {
    /// Bounded added, changed, and removed catalogue notifications.
    public let catalogueChanges: AsyncStream<SensorThingsCatalogueChange>
    /// Observation deliveries accepted after relationship validation.
    public let observations: AsyncStream<ThingSensorObservationDelivery>

    /// Alias for ``catalogueChanges`` used by callers that treat the stream
    /// as the current Sensor catalogue.
    public var catalogue: AsyncStream<SensorThingsCatalogueChange> { catalogueChanges }
    /// Alias for ``observations`` used by callers that treat the value as the
    /// registry's observation stream.
    public var observation: AsyncStream<ThingSensorObservationDelivery> { observations }

    init(
        catalogueChanges: AsyncStream<SensorThingsCatalogueChange>,
        observations: AsyncStream<ThingSensorObservationDelivery>
    ) {
        self.catalogueChanges = catalogueChanges
        self.observations = observations
    }
}

struct SensorThingsRegistryRegistration: Sendable {
    fileprivate let coordinator: SensorThingsRegistryCoordinator
    let thingID: ObjectID
    let discoverCorrelationID: UUID16
    let queryCorrelationID: UUID16

    let observationStream: RuntimeEventStream
    /// Advertise, Deadvertise, Resolve and Retrieve in the order of receipt. In
    /// separate streams, a withdrawn sensor could come back or a new one get lost.
    let objectStream: RuntimeEventStream
    let catalogueContinuation: AsyncStream<SensorThingsCatalogueChange>.Continuation
    let observationContinuation: AsyncStream<ThingSensorObservationDelivery>.Continuation

    init(
        thingID: ObjectID,
        filterBytes: [UInt8]?,
        catalogueContinuation: AsyncStream<SensorThingsCatalogueChange>.Continuation,
        observationContinuation: AsyncStream<ThingSensorObservationDelivery>.Continuation,
        observationStream: RuntimeEventStream,
        objectStream: RuntimeEventStream,
        maximumSensors: Int
    ) {
        self.thingID = thingID
        self.discoverCorrelationID = registryCorrelationID(thingID: thingID, discriminator: 1)
        self.queryCorrelationID = registryCorrelationID(thingID: thingID, discriminator: 2)
        self.observationStream = observationStream
        self.objectStream = objectStream
        self.catalogueContinuation = catalogueContinuation
        self.observationContinuation = observationContinuation
        self.coordinator = SensorThingsRegistryCoordinator(
            thingID: thingID,
            filterBytes: filterBytes,
            maximumSensors: maximumSensors,
            catalogueContinuation: catalogueContinuation,
            observationContinuation: observationContinuation
        )
    }

    func start(runtime: RuntimeModuleContext) async {
        let discover = makeDiscoverRequest(
            correlationID: discoverCorrelationID,
            objectID: thingID,
            objectType: "coaty.sensorThings.Thing"
        )
        let query = makeSensorQuery(
            correlationID: queryCorrelationID,
            thingID: thingID,
            filterBytes: await coordinator.filterBytes()
        )
        let discoverReceipt = await runtime.request(discover)
        await reportRegistryReceipt(discoverReceipt, runtime: runtime, detail: "Thing-driven Sensor registry discovery")
        let queryReceipt = await runtime.request(query)
        await reportRegistryReceipt(queryReceipt, runtime: runtime, detail: "Thing-driven Sensor registry query")
    }

    func run(runtime: RuntimeModuleContext) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await event in self.objectStream { await self.handleObjects(event, runtime: runtime) }
            }
            group.addTask {
                for await event in self.observationStream {
                    await self.coordinator.observation(event, diagnose: runtime.diagnose)
                }
            }
            await group.waitForAll()
        }
    }

    private func handleObjects(_ event: RuntimeEventValue, runtime: RuntimeModuleContext) async {
        switch event.family {
        case .advertise:
            await coordinator.advertise(event, diagnose: runtime.diagnose)
        case .deadvertise:
            await coordinator.deadvertise(event, diagnose: runtime.diagnose)
        case .resolve where event.context.correlationID == discoverCorrelationID:
            await coordinator.resolve(event, diagnose: runtime.diagnose)
        case .retrieve where event.context.correlationID == queryCorrelationID:
            await coordinator.retrieve(event, diagnose: runtime.diagnose)
        default:
            break
        }
    }

    func stop(runtime: RuntimeModuleContext) async {
        _ = await runtime.cancelRequest(discoverCorrelationID)
        _ = await runtime.cancelRequest(queryCorrelationID)
        await coordinator.finish()
        observationStream.finish()
        objectStream.finish()
    }

    func finishStreams() {
        catalogueContinuation.finish()
        observationContinuation.finish()
    }
}

private actor SensorThingsRegistryCoordinator {
    private let thingID: ObjectID
    private let filter: [UInt8]?
    /// The catalogue decides what changes; this actor decodes and publishes.
    private var catalogue: SensorThingsCatalogue
    private let catalogueContinuation: AsyncStream<SensorThingsCatalogueChange>.Continuation
    private let observationContinuation: AsyncStream<ThingSensorObservationDelivery>.Continuation

    init(
        thingID: ObjectID,
        filterBytes: [UInt8]?,
        maximumSensors: Int,
        catalogueContinuation: AsyncStream<SensorThingsCatalogueChange>.Continuation,
        observationContinuation: AsyncStream<ThingSensorObservationDelivery>.Continuation
    ) {
        self.thingID = thingID
        self.filter = filterBytes
        self.catalogue = SensorThingsCatalogue(thingID: thingID, maximumSensors: maximumSensors)
        self.catalogueContinuation = catalogueContinuation
        self.observationContinuation = observationContinuation
    }

    func filterBytes() -> [UInt8]? { filter }

    func advertise(
        _ event: RuntimeEventValue,
        diagnose: @escaping @Sendable (RuntimeDiagnostic) async -> Void
    ) async {
        guard let objectBytes = wrappedObject(event.value, field: "object") else {
            await diagnose(registryMalformed("Advertise payload"))
            return
        }
        await apply(objectBytes: objectBytes, diagnose: diagnose)
    }

    func resolve(
        _ event: RuntimeEventValue,
        diagnose: @escaping @Sendable (RuntimeDiagnostic) async -> Void
    ) async {
        guard let fields = decodeResponse(event.value) else {
            await diagnose(registryMalformed("Resolve payload"))
            return
        }
        await apply(objectBytes: fields.object, diagnose: diagnose)
        for related in fields.related {
            await apply(objectBytes: related, diagnose: diagnose)
        }
    }

    func retrieve(
        _ event: RuntimeEventValue,
        diagnose: @escaping @Sendable (RuntimeDiagnostic) async -> Void
    ) async {
        guard let objects = decodeRetrieve(event.value) else {
            await diagnose(registryMalformed("Retrieve payload"))
            return
        }
        for object in objects {
            await apply(objectBytes: object, diagnose: diagnose)
        }
    }

    func deadvertise(
        _ event: RuntimeEventValue,
        diagnose: @escaping @Sendable (RuntimeDiagnostic) async -> Void
    ) async {
        guard let ids = withdrawnObjectIDs(event.value) else {
            await diagnose(registryMalformed("Deadvertise payload"))
            return
        }
        for id in ids {
            await publish(catalogue.remove(id), diagnose: diagnose)
        }
    }

    func observation(
        _ event: RuntimeEventValue,
        diagnose: @escaping @Sendable (RuntimeDiagnostic) async -> Void
    ) async {
        guard let channel = event.context.channelIdentifier,
              let sensorUUID = UUID16(parsing: channel),
              let pair = catalogue.deliverableSensor(ObjectID(uuid: sensorUUID)),
              let objectBytes = wrappedObject(event.value, field: "object") else { return }
        let observation: SensorThingsObjectSnapshot<Observation>
        do throws(ObjectError) {
            observation = try decodeSnapshot(Observation.self, bytes: objectBytes)
        } catch {
            await diagnose(registryRefusal("Observation Channel payload", error))
            return
        }
        guard observation.envelope.parentObjectID == pair.0.envelope.objectID else { return }
        observationContinuation.yield(ThingSensorObservationDelivery(
            observation: observation,
            sensor: pair.0,
            thing: pair.1,
            context: event.context
        ))
    }

    func finish() {
        catalogueContinuation.finish()
        observationContinuation.finish()
    }

    private func apply(
        objectBytes: [UInt8],
        diagnose: @escaping @Sendable (RuntimeDiagnostic) async -> Void
    ) async {
        guard let type = objectType(bytes: objectBytes) else {
            await diagnose(registryMalformed("SensorThings metadata"))
            return
        }
        let outcome: SensorThingsCatalogue.Outcome
        do throws(ObjectError) {
            switch type {
            case "coaty.sensorThings.Thing":
                outcome = catalogue.apply(thing: try decodeSnapshot(Thing.self, bytes: objectBytes))
            case "coaty.sensorThings.Sensor":
                let decoded = try decodeSnapshot(Sensor.self, bytes: objectBytes)
                guard matchesFilter(sensorBytes: objectBytes) else { return }
                outcome = catalogue.apply(sensor: decoded)
            default:
                return
            }
        } catch {
            await diagnose(registryRefusal(type == "coaty.sensorThings.Thing" ? "Thing object" : "Sensor object", error))
            return
        }
        await publish(outcome, diagnose: diagnose)
    }

    /// Turns a catalogue outcome into diagnostics and published changes.
    private func publish(
        _ outcome: SensorThingsCatalogue.Outcome,
        diagnose: @escaping @Sendable (RuntimeDiagnostic) async -> Void
    ) async {
        if outcome.isCapacityExceeded {
            await diagnose(RuntimeDiagnostic(
                kind: .capacityExceeded,
                detail: "Thing-driven Sensor registry reached its sensor limit"
            ))
            return
        }
        for transition in outcome.transitions {
            await emit(transition, diagnose: diagnose)
        }
    }

    private func emit(
        _ transition: SensorThingsCatalogue.Transition,
        diagnose: @escaping @Sendable (RuntimeDiagnostic) async -> Void
    ) async {
        let result = catalogueContinuation.yield(SensorThingsCatalogueChange(
            kind: transition.kind,
            sensor: transition.sensor,
            thing: transition.thing,
            total: transition.total
        ))
        if case .dropped = result {
            await diagnose(RuntimeDiagnostic(
                kind: .capacityExceeded,
                detail: "Thing-driven Sensor catalogue stream is full"
            ))
        }
    }

    private func matchesFilter(sensorBytes: [UInt8]) -> Bool {
        guard let filter else { return true }
        var result = false
        filter.withUnsafeBufferPointer { filterBuffer in
            guard let filterBase = filterBuffer.baseAddress else { return }
            sensorBytes.withUnsafeBufferPointer { sensorBuffer in
                guard let sensorBase = sensorBuffer.baseAddress,
                      let object = try? BoundedDynamicObject<2048, 24>(
                        decoding: sensorBase,
                        length: sensorBuffer.count
                      ) else { return }
                do {
                    let adapter = try CoatyFilterAdapter<64, 16, 16, 2048>(
                        decoding: ByteSlice(bytes: filterBase, length: filterBuffer.count)
                    )
                    result = adapter.matches(object: object)
                } catch {
                    return
                }
            }
        }
        return result
    }

}

func sensorThingsBufferingPolicy(
    _ policy: RuntimeBufferingPolicy,
    capacity: Int
) -> AsyncStream<ThingSensorObservationDelivery>.Continuation.BufferingPolicy {
    switch policy {
    case let .failAfterDrop(value), let .dropNewest(value): return .bufferingOldest(min(value, capacity))
    case let .fail(value), let .dropOldest(value): return .bufferingNewest(min(value, capacity))
    case .coalesceLatest: return .bufferingNewest(1)
    }
}

private func registryMalformed(_ subject: String) -> RuntimeDiagnostic {
    RuntimeDiagnostic(kind: .malformedPayload, detail: "Thing-driven Sensor registry ignored malformed \(subject)")
}

/// A diagnostic that tells an object above the limits from a malformed one.
private func registryRefusal(_ subject: String, _ error: ObjectError) -> RuntimeDiagnostic {
    switch error.reason {
    case .capacityExceeded, .fieldIndexOverflow:
        RuntimeDiagnostic(
            kind: .capacityExceeded,
            detail: "Thing-driven Sensor registry ignored a \(subject) above 24 fields or 2,048 bytes"
        )
    default:
        registryMalformed(subject)
    }
}

private func reportRegistryReceipt(
    _ receipt: RuntimeReceipt,
    runtime: RuntimeModuleContext,
    detail: String
) async {
    guard case let .rejected(reason) = receipt else { return }
    await runtime.diagnose(RuntimeDiagnostic(kind: .handlerFailed, detail: detail + " rejected: " + String(describing: reason)))
}

private func makeDiscoverRequest(correlationID: UUID16, objectID: ObjectID, objectType: StaticString) -> RuntimeRequest {
    .discover(
        correlationID: correlationID,
        payload: encodeDiscover(objectID: objectID, objectType: objectType),
        timeoutMS: 5_000
    )
}

private func makeSensorQuery(correlationID: UUID16, thingID: ObjectID, filterBytes: [UInt8]?) -> RuntimeRequest {
    .query(
        correlationID: correlationID,
        payload: encodeQuery(objectType: "coaty.sensorThings.Sensor", thingID: thingID, filterBytes: filterBytes),
        timeoutMS: 5_000
    )
}

private func encodeDiscover(objectID: ObjectID, objectType: StaticString) -> [UInt8] {
    guard let fields = try? OwnedDiscoverWireData(
        externalId: nil,
        objectId: Array(CoatyRoute.uuidString(objectID.uuid).utf8),
        objectTypes: jsonArray(objectType),
        coreTypes: nil
    ) else { return [] }
    return (try? OwnedWireEvent.discover(fields).encodedBytes()) ?? []
}

private func encodeQuery(objectType: StaticString, thingID: ObjectID, filterBytes: [UInt8]?) -> [UInt8] {
    let objectFilter = parentFilter(thingID: thingID, extra: filterBytes)
    guard let fields = try? OwnedQueryWireData(
        objectTypes: jsonArray(objectType),
        coreTypes: nil,
        objectFilter: objectFilter,
        objectJoinConditions: nil
    ) else { return [] }
    return (try? OwnedWireEvent.query(fields).encodedBytes()) ?? []
}

private func parentFilter(thingID: ObjectID, extra: [UInt8]?) -> [UInt8] {
    let parent = Array("[\"parentObjectId\",[7,\"\(CoatyRoute.uuidString(thingID.uuid))\"]]".utf8)
    guard let extra,
          let condition = extra.withUnsafeBufferPointer({ buffer -> [UInt8]? in
              guard let base = buffer.baseAddress else { return nil }
              return WireReader(bytes: base, length: buffer.count).readField("conditions").map { $0.ownedBytes() }
          }) else {
        return Array("{\"conditions\":\(String(decoding: parent, as: UTF8.self))}".utf8)
    }
    return Array("{\"conditions\":{\"and\":[\(String(decoding: parent, as: UTF8.self)),\(String(decoding: condition, as: UTF8.self))]}}".utf8)
}

private func jsonArray(_ value: StaticString) -> [UInt8] {
    Array("[\"\(String(decoding: UnsafeBufferPointer(start: value.utf8Start, count: value.utf8CodeUnitCount), as: UTF8.self))\"]".utf8)
}

private func wrappedObject(_ payload: [UInt8], field: StaticString) -> [UInt8]? {
    withAdmittedPayload(payload) { $0.readField(field)?.ownedBytes() }
}

private func objectType(bytes: [UInt8]) -> String? {
    // An object of any size has a type, so the walk uses no index of fields.
    bytes.withUnsafeBufferPointer { buffer in
        guard let base = buffer.baseAddress else { return nil }
        return WireCodec(profile: .coaty3JSON, maximumPayloadBytes: buffer.count)
            .nestedObject(validating: ByteSlice(bytes: base, length: buffer.count))?
            .readString("objectType")?.asString()
    }
}

private func decodeSnapshot<Schema: SensorThingsTopLevelSchema>(
    _ type: Schema.Type,
    bytes: [UInt8]
) throws(ObjectError) -> SensorThingsObjectSnapshot<Schema> {
    let result: Result<SensorThingsObjectSnapshot<Schema>, ObjectError> = bytes.withUnsafeBufferPointer { buffer in
        guard let base = buffer.baseAddress else { return .failure(ObjectError(.invalidObject)) }
        do throws(ObjectError) {
            let object = try Object<Schema>(decoding: ByteSlice(bytes: base, length: buffer.count))
            return .success(try SensorThingsObjectSnapshot(object: object))
        } catch {
            return .failure(error)
        }
    }
    return try result.get()
}

private func decodeResponse(_ payload: [UInt8]) -> (object: [UInt8], related: [[UInt8]])? {
    withAdmittedPayload(payload) { reader in
        guard let response = try? ResolveWireData(from: reader) else { return nil }
        guard let relatedObjects = response.relatedObjects else { return (response.object.ownedBytes(), []) }
        return admittedArrayElements(relatedObjects).map { (response.object.ownedBytes(), $0) }
    }
}

private func decodeRetrieve(_ payload: [UInt8]) -> [[UInt8]]? {
    withAdmittedPayload(payload) { reader in
        guard let response = try? RetrieveWireData(from: reader) else { return nil }
        return admittedArrayElements(response.objects)
    }
}

private func registryCorrelationID(thingID: ObjectID, discriminator: UInt8) -> UUID16 {
    let b = thingID.uuid.bytes
    return UUID16(bytes: (
        b.0, b.1, b.2, b.3, b.4, b.5, b.6, b.7,
        b.8, b.9, b.10, b.11, b.12, b.13, b.14, b.15 ^ discriminator
    ))
}
