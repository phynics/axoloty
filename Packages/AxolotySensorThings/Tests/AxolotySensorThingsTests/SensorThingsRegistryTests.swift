// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyProtocol
import AxolotyTestSupport
import Testing
@testable import Axoloty
import AxolotyObjectModel
import AxolotyWire
@testable import AxolotySensorThings
import AxolotySensorThingsModel

private let registryThingID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
private let registrySensorID = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
private let registrySecondSensorID = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee"
private let registryObservationID = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"

@Test("Thing-driven registry requests exact Thing discovery and parent-filtered Sensor query")
func registryStartsCombinedWorkflow() async throws {
    let thingID = try fixtureID(registryThingID)
    var builder = try RuntimeBuilder(sourceID: .zero, namespace: "registry-tests")
    _ = try builder.sensorThings { configuration in
        try configuration.observations(
            forSensorsOf: thingID,
            buffering: .dropOldest(capacity: 4)
        )
    }
    let transport = SensorThingsRecordingTransport()
    let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
    try await runtime.start()
    try await waitForPublicationCount(transport, capability: .discover, count: 1)
    try await waitForPublicationCount(transport, capability: .query, count: 1)
    let publications = await transport.allPublications()
    #expect(publications.contains { routeEventType($0.route) == ProtocolCapability.discover.wireEventType.wireCode.description })
    #expect(publications.contains { routeEventType($0.route) == ProtocolCapability.query.wireEventType.wireCode.description })
    let queryPayload = publications.first(where: { routeEventType($0.route) == ProtocolCapability.query.wireEventType.wireCode.description })?.payload ?? []
    let queryText = String(decoding: queryPayload, as: UTF8.self)
    #expect(queryText.contains("coaty.sensorThings.Sensor"))
    #expect(queryText.contains("parentObjectId"))
    #expect(queryText.contains(registryThingID))
    await runtime.stop()
}

@Test("Thing-driven registry opens delivery only after Thing and Sensor relationships agree")
func registryTracksRelationshipsAndSensorChannel() async throws {
    let thingID = try fixtureID(registryThingID)
    let sensorID = try fixtureID(registrySensorID)
    var builder = try RuntimeBuilder(sourceID: .zero, namespace: "registry-tests")
    let streams = try builder.sensorThings { configuration in
        try configuration.observations(
            forSensorsOf: thingID,
            buffering: .dropOldest(capacity: 4)
        )
    }
    let runtime = AxolotyRuntime(definition: try builder.finish(), transport: SensorThingsRecordingTransport())
    try await runtime.start()

    let sender = "dddddddd-dddd-4ddd-8ddd-dddddddddddd"
    try #require(await runtime.receive(.profile(
        route: "coaty/3/registry-tests/ADV:CoatyObject/\(sender)",
        payload: advertisePayload(try fixtureThing(id: registryThingID)),
        nowMS: 1
    )) == .accepted)
    try #require(await runtime.receive(.profile(
        route: "coaty/3/registry-tests/ADV:CoatyObject/\(sender)",
        payload: advertisePayload(try fixtureSensor(id: registrySensorID, parentID: registryThingID)),
        nowMS: 2
    )) == .accepted)

    #expect(await runtime.receive(.profile(
        route: "coaty/3/registry-tests/ADV::coaty.sensorThings.Sensor/\(sender)",
        payload: advertisePayload(try fixtureSensor(id: registrySensorID, parentID: registryThingID)),
        nowMS: 2
    )) == .ignored)

    var catalogue = streams.catalogueChanges.makeAsyncIterator()
    let change = try #require(await catalogue.next())
    #expect(change.kind == .added)
    #expect(change.total.count == 1)

    var observations = streams.observations.makeAsyncIterator()
    let observation = try fixtureObservation(id: registryObservationID, parentID: registrySensorID)
    try #require(await runtime.receive(.profile(
        route: "coaty/3/registry-tests/CHN:\(registrySensorID)/\(sender)",
        payload: channelPayload(observation),
        nowMS: 3
    )) == .accepted)
    let delivery = try #require(await observations.next())
    let observationID = try fixtureID(registryObservationID)
    #expect(delivery.observation.envelope.objectID == observationID)
    #expect(delivery.sensor.envelope.objectID == sensorID)
    #expect(delivery.thing.envelope.objectID == thingID)
    #expect(delivery.context.channelIdentifier == registrySensorID)
    await runtime.stop()
}

@Test("Thing deadvertisement emits deterministic shrinking catalogue snapshots")
func registryThingDeadvertisementRemovesSensorsAtomically() async throws {
    let thingID = try fixtureID(registryThingID)
    var builder = try RuntimeBuilder(sourceID: .zero, namespace: "registry-tests")
    let streams = try builder.sensorThings { configuration in
        try configuration.observations(forSensorsOf: thingID, buffering: .dropOldest(capacity: 8))
    }
    let runtime = AxolotyRuntime(definition: try builder.finish(), transport: SensorThingsRecordingTransport())
    try await runtime.start()

    var catalogue = streams.catalogueChanges.makeAsyncIterator()
    let sender = "dddddddd-dddd-4ddd-8ddd-dddddddddddd"
    try #require(await runtime.receive(.profile(
        route: "coaty/3/registry-tests/ADV:CoatyObject/\(sender)",
        payload: advertisePayload(try fixtureThing(id: registryThingID)),
        nowMS: 1
    )) == .accepted)
    try #require(await runtime.receive(.profile(
        route: "coaty/3/registry-tests/ADV:CoatyObject/\(sender)",
        payload: advertisePayload(try fixtureSensor(id: registrySensorID, parentID: registryThingID)),
        nowMS: 2
    )) == .accepted)
    try #require(await runtime.receive(.profile(
        route: "coaty/3/registry-tests/ADV:CoatyObject/\(sender)",
        payload: advertisePayload(try fixtureSensor(id: registrySecondSensorID, parentID: registryThingID)),
        nowMS: 3
    )) == .accepted)

    let first = try #require(await catalogue.next())
    let second = try #require(await catalogue.next())
    #expect(first.total.count == 1)
    #expect(second.total.count == 2)

    try #require(await runtime.receive(.profile(
        route: "coaty/3/registry-tests/DAD/\(sender)",
        payload: Array("{\"objectIds\":[\"\(registryThingID)\"]}".utf8),
        nowMS: 4
    )) == .accepted)
    let removedFirst = try #require(await catalogue.next())
    let removedSecond = try #require(await catalogue.next())
    #expect(removedFirst.kind == .removed)
    #expect(removedSecond.kind == .removed)
    #expect(removedFirst.total.count == 1)
    #expect(removedSecond.total.isEmpty)
    await runtime.stop()
}

@Test("The registry keeps a sensor that is withdrawn and advertised again at once")
func registryAppliesEventsInOrder() async throws {
    let thingID = try fixtureID(registryThingID)
    var builder = try RuntimeBuilder(sourceID: .zero, namespace: "registry-tests")
    let streams = try builder.sensorThings { configuration in
        try configuration.observations(forSensorsOf: thingID, buffering: .dropOldest(capacity: 8))
    }
    let runtime = AxolotyRuntime(definition: try builder.finish(), transport: SensorThingsRecordingTransport())
    try await runtime.start()
    var catalogue = streams.catalogueChanges.makeAsyncIterator()
    let sender = "dddddddd-dddd-4ddd-8ddd-dddddddddddd"
    let advertiseRoute = "coaty/3/registry-tests/ADV:CoatyObject/\(sender)"
    let sensor = advertisePayload(try fixtureSensor(id: registrySensorID, parentID: registryThingID))
    let withdrawal = Array(#"{"objectIds":["\#(registrySensorID)"]}"#.utf8)

    #expect(await runtime.receive(.profile(
        route: advertiseRoute, payload: advertisePayload(try fixtureThing(id: registryThingID)), nowMS: 1
    )) == .accepted)
    #expect(await runtime.receive(.profile(route: advertiseRoute, payload: sensor, nowMS: 2)) == .accepted)
    #expect(try await nextValue(&catalogue).kind == .added)

    for round in 1...50 {
        #expect(await runtime.receive(.profile(
            route: "coaty/3/registry-tests/DAD/\(sender)", payload: withdrawal, nowMS: 3
        )) == .accepted)
        #expect(await runtime.receive(.profile(route: advertiseRoute, payload: sensor, nowMS: 3)) == .accepted)
        try #require(try await nextValue(&catalogue).kind == .removed, "round \(round)")
        try #require(try await nextValue(&catalogue).kind == .added, "round \(round)")
    }
    await runtime.stop()
}

@Test("The registry reads discovery payloads above 2,048 bytes")
func registryReadsLargePayloads() async throws {
    let thingID = try fixtureID(registryThingID)
    var builder = try RuntimeBuilder(
        sourceID: .zero,
        namespace: "registry-tests",
        capacities: RuntimeCapacities(hosted: RuntimeHostedLimits(maximumPayloadBytes: 16_384), base: RuntimeCapacities())
    )
    let streams = try builder.sensorThings { configuration in
        try configuration.observations(forSensorsOf: thingID, buffering: .dropOldest(capacity: 8))
    }
    let transport = SensorThingsRecordingTransport()
    let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
    try await runtime.start()
    try await waitForPublicationCount(transport, capability: .query, count: 1)
    let queryRoute = try #require(await transport.allPublications().map(\.route).first { routeEventType($0) == "QRY" })
    let correlation = try #require(queryRoute.split(separator: "/").last)
    var catalogue = streams.catalogueChanges.makeAsyncIterator()
    let sender = "dddddddd-dddd-4ddd-8ddd-dddddddddddd"
    let padding = Array(#","privateData":{"padding":"\#(String(repeating: "x", count: 3_000))"}}"#.utf8)

    #expect(await runtime.receive(.profile(
        route: "coaty/3/registry-tests/ADV:CoatyObject/\(sender)",
        payload: advertisePayload(try fixtureThing(id: registryThingID)).dropLast() + padding,
        nowMS: 1
    )) == .accepted)

    let sensorIDs = (0..<6).map { "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb\($0)" }
    let sensors = try sensorIDs.map { String(decoding: fixtureBytes(try fixtureSensor(id: $0, parentID: registryThingID)), as: UTF8.self) }
    let retrieve = Array(#"{"objects":[\#(sensors.joined(separator: ","))]}"#.utf8)
    #expect(retrieve.count > 2_048)
    #expect(await runtime.receive(.profile(
        route: "coaty/3/registry-tests/RTV/\(sender)/\(correlation)", payload: retrieve, nowMS: monotonicNowMS()
    )) == .accepted)
    var added: Set<ObjectID> = []
    var total = 0
    for _ in sensorIDs {
        let change = try await nextValue(&catalogue)
        #expect(change.kind == .added)
        #expect(change.total.count == total + 1)
        total = change.total.count
        added.insert(try #require(change.sensor).envelope.objectID)
    }
    #expect(try added == Set(sensorIDs.map(fixtureID)))
    #expect(total == sensorIDs.count)

    let unknownIDs = (0..<60).map { "eeeeeeee-eeee-4eee-8eee-eeeeeeeeee\($0 + 10)" }
    let deadvertise = #"{"objectIds":["\#((unknownIDs + [sensorIDs[0]]).joined(separator: "\",\""))"]}"#
    #expect(deadvertise.utf8.count > 2_048)
    #expect(await runtime.receive(.profile(
        route: "coaty/3/registry-tests/DAD/\(sender)", payload: Array(deadvertise.utf8), nowMS: 3
    )) == .accepted)
    #expect(try await nextValue(&catalogue).kind == .removed)
    await runtime.stop()
}

@Test("The registry reports a Sensor above 24 fields and ignores other large objects")
func registryReportsWideSensors() async throws {
    let thingID = try fixtureID(registryThingID)
    var builder = try RuntimeBuilder(sourceID: .zero, namespace: "registry-tests")
    _ = try builder.sensorThings { configuration in
        try configuration.observations(forSensorsOf: thingID, buffering: .dropOldest(capacity: 4))
    }
    let runtime = AxolotyRuntime(definition: try builder.finish(), transport: SensorThingsRecordingTransport())
    let diagnostics = await runtime.diagnostics()
    try await runtime.start()
    let sender = "dddddddd-dddd-4ddd-8ddd-dddddddddddd"
    let extra = Array((0..<25).map { ",\"p\($0)\":0" }.joined().utf8)
    let other = Array("""
    {"objectId":"\(registryObservationID)","coreType":"CoatyObject","objectType":"com.example.Wide","name":"w"
    """.utf8)
    let sensor = fixtureBytes(try fixtureSensor(id: registrySensorID, parentID: registryThingID)).dropLast()
    for (index, object) in [other, Array(sensor)].enumerated() {
        var payload = Array(#"{"object":"#.utf8)
        payload += object
        payload += extra
        payload += Array("}}".utf8)
        #expect(await runtime.receive(.profile(
            route: "coaty/3/registry-tests/ADV:CoatyObject/\(sender)",
            payload: payload,
            nowMS: UInt32(index + 1)
        )) == .accepted)
    }
    // The first refusal is for the Sensor, so the other object raised none.
    var iterator = diagnostics.makeAsyncIterator()
    var diagnostic = try await nextValue(&iterator)
    while diagnostic.kind != .capacityExceeded, diagnostic.kind != .malformedPayload {
        diagnostic = try await nextValue(&iterator)
    }
    #expect(diagnostic.kind == .capacityExceeded)
    #expect(diagnostic.detail.contains("Sensor object"))
    await runtime.stop()
}

private func advertisePayload<Schema: ObjectSchema>(_ object: consuming Object<Schema>) -> [UInt8] {
    let bytes = fixtureBytes(object)
    return Array("{\"object\":".utf8) + bytes + Array("}".utf8)
}
