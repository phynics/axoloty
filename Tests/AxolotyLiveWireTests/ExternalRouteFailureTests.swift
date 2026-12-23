// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
@testable import AxolotyMQTT
import AxolotyTestBroker
import AxolotyTestSupport
import AxolotyWire
import Foundation
import Testing

private let namespace = "routes"
private let actorID = "88888888-8888-4888-8888-888888888888"
private let peerID = "77777777-7777-4777-8777-777777777777"

extension InProcessBrokerBindingTests {
    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1)),
        arguments: [#"quoted\"route"#, #"back\\slash"#, #"control\u0001route"#, "$share/group", "plant/denied", "plant/full"]
    )
    func anUnusableExternalRouteKeepsTheSession(route: String) async throws {
        var configuration = TestMQTTBroker.Configuration()
        configuration.deniedFilters = ["plant/denied"]
        let broker = TestMQTTBroker(configuration: configuration)
        let port = try broker.start()
        defer { broker.stop() }
        // One slot, so an active route fills the table.
        let runtime = try makeRuntime(port: port, maximumExternalRoutes: 1)
        try await runtime.start()
        try await advertiseActor(on: runtime, broker: broker)
        if route == "plant/full" {
            associate(source: 1, route: "plant/first", broker: broker)
            try await waitUntil("first route subscribed") { broker.hasSubscription("plant/first") }
        }

        associate(source: 2, route: route, broker: broker)
        // The runtime handles this marker after the Associate.
        try await runtime.observe(.channel(identifier: "marker"), overflow: .latestValue) { events in
            broker.injectPublication(
                topic: "coaty/3/\(namespace)/CHN:marker/\(peerID)", payload: Array(#"{"privateData":{"n":1}}"#.utf8)
            )
            var iterator = events.makeAsyncIterator()
            _ = await iterator.next()
        }
        #expect(await runtime.publish(
            .channel(identifier: "later", payload: Array(#"{"privateData":{"n":2}}"#.utf8))
        ) == .accepted)
        try await waitUntil("later publication reaches the broker") {
            broker.publishedFrames().contains { $0.topic.contains("/CHN:later/") }
        }
        #expect(await runtime.state() == .running)
        #expect(await runtime.diagnosticsSnapshot().reconnects == 0)
        #expect(broker.connections().count == 1)

        if route == "plant/full" {
            associate(source: 1, route: nil, broker: broker)
            try await waitUntil("first route released") { !broker.hasSubscription("plant/first") }
            // The peer repeats its Associate, and the table has a free slot now.
            associate(source: 2, route: route, broker: broker)
            try await waitUntil("the refused route is subscribed") { broker.hasSubscription(route) }
        }
        associate(source: 2, route: "plant/second", broker: broker)
        try await waitUntil("a usable route is subscribed") { broker.hasSubscription("plant/second") }
        await runtime.close()
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1))
    )
    func aLostConnectionIsFoundWithoutAPublication() async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let runtime = try makeRuntime(port: port, maximumExternalRoutes: 1)
        try await runtime.start()
        try await advertiseActor(on: runtime, broker: broker)
        let connection = try #require(broker.connections().first)

        associate(source: 1, route: "plant/first", broker: broker)
        try broker.injectDisconnect(connectionID: connection.id)
        try await waitUntil("the connection loss") { await runtime.state() == .reconnecting }

        await runtime.reconnect()
        #expect(await runtime.state() == .running)
        try await advertiseActor(on: runtime, broker: broker)
        associate(source: 1, route: "plant/second", broker: broker)
        try await waitUntil("route subscribed on the new connection") { broker.hasSubscription("plant/second") }
        // The runtime counts the route after the SUBACK, which the broker sends
        // after it has recorded the subscription.
        try await waitUntil("the runtime to count the route") {
            await runtime.diagnosticsSnapshot().activeExternalSubscriptions == 1
        }
        await runtime.close()
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1)),
        arguments: [true, false]
    )
    func anUnansweredRouteIsALostConnectionOnlyWithoutAPingAnswer(answersPings: Bool) async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let runtime = try makeRuntime(port: port, maximumExternalRoutes: 1, operationTimeoutMS: 200)
        try await runtime.start()
        try await advertiseActor(on: runtime, broker: broker)

        broker.setAnswers(subscriptions: false, pings: answersPings)
        associate(source: 1, route: "plant/first", broker: broker)
        if answersPings {
            for await diagnostic in await runtime.diagnostics() where diagnostic.detail.contains("plant/first") { break }
            #expect(await runtime.publish(
                .channel(identifier: "later", payload: Array(#"{"privateData":{"n":1}}"#.utf8))
            ) == .accepted)
            try await waitUntil("later publication reaches the broker") {
                broker.publishedFrames().contains { $0.topic.contains("/CHN:later/") }
            }
            #expect(await runtime.state() == .running)

            broker.setAnswers(subscriptions: true, pings: true)
            associate(source: 1, route: "plant/first", broker: broker)
            try await waitUntil("the repeated route is subscribed") { broker.hasSubscription("plant/first") }
        } else {
            try await waitUntil("the connection loss") { await runtime.state() == .reconnecting }
        }
        await runtime.close()
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1))
    )
    func aRouteWithAnUnansweredReleaseIsSubscribedAgain() async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let runtime = try makeRuntime(port: port, maximumExternalRoutes: 1, operationTimeoutMS: 200)
        try await runtime.start()
        try await advertiseActor(on: runtime, broker: broker)
        associate(source: 1, route: "plant/first", broker: broker)
        try await waitUntil("the route is subscribed") { broker.hasSubscription("plant/first") }

        broker.setAnswers(subscriptions: false, pings: true)
        associate(source: 1, route: nil, broker: broker)
        for await diagnostic in await runtime.diagnostics() where diagnostic.detail.contains("plant/first") { break }
        #expect(!broker.hasSubscription("plant/first"))

        broker.setAnswers(subscriptions: true, pings: true)
        associate(source: 1, route: "plant/first", broker: broker)
        try await waitUntil("the route is subscribed again") { broker.hasSubscription("plant/first") }
        #expect(await runtime.state() == .running)
        #expect(await runtime.diagnosticsSnapshot().reconnects == 0)
        await runtime.close()
    }

    private func makeRuntime(
        port: Int, maximumExternalRoutes: Int, operationTimeoutMS: UInt32 = 10_000
    ) throws -> AxolotyRuntime {
        AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: .zero, namespace: namespace).finish(),
            transport: try MQTTBinding(configuration: MQTTBindingConfiguration(
                host: "127.0.0.1", port: UInt16(port), operationTimeoutMS: operationTimeoutMS,
                maximumExternalRoutes: maximumExternalRoutes
            ))
        )
    }

    private func advertiseActor(on runtime: AxolotyRuntime, broker: TestMQTTBroker) async throws {
        broker.clearInspection()
        let actor = """
        {"object":{"objectId":"\(actorID)","coreType":"IoActor","objectType":"coaty.IoActor","name":"actor"}}
        """
        #expect(await runtime.publish(.advertise(Array(actor.utf8))) == .accepted)
        try await waitUntil("actor advertised") { broker.publishedFrames().contains { $0.topic.contains("/ADV") } }
    }

    /// Sends one peer Associate. `route` is JSON string content; `nil` ends the association.
    private func associate(source: Int, route: String?, broker: TestMQTTBroker) {
        let field = route.map { #","associatingRoute":"\#($0)""# } ?? ""
        let payload = #"{"ioSourceId":"66666666-6666-4666-8666-66666666666\#(source)","ioActorId":"\#(actorID)"\#(field)}"#
        broker.injectPublication(topic: "coaty/3/\(namespace)/ASC:ctx/\(peerID)", payload: Array(payload.utf8))
    }
}

private extension TestMQTTBroker {
    func hasSubscription(_ filter: String) -> Bool { subscriptions().contains { $0.filter == filter } }
}
