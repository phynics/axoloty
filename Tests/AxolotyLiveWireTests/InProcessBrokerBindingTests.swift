// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
@testable import AxolotyMQTT
import AxolotyProtocol
import AxolotyTestBroker
import AxolotyTestSupport
@_spi(AxolotyRuntimeAdapter) import AxolotyWire
import Foundation
#if canImport(Glibc)
import Glibc
#endif
import Testing

private actor StartAttempt {
    private(set) var hasEnded = false
    func end() { hasEnded = true }
}

/// Broker-backed coverage for the host MQTT transport boundary that needs no
/// container runtime, no Mosquitto, and no fixed port.
///
/// The in-process ``TestMQTTBroker`` is the default broker. The Mosquitto path
/// stays reachable through the shell runner for conformance, so the two are
/// held to one contract: both must satisfy the same suite.
struct InProcessBrokerBindingTests {
    private static let sourceID = UUID16(parsing: "66666666-6666-4666-8666-666666666666")!
    private static let peerID = UUID16(parsing: "77777777-7777-4777-8777-777777777777")!
    /// The canonical hyphenated form, because `UUID16` has no string accessor
    /// and string interpolation would emit its debug description.
    private static let peerIDString = "77777777-7777-4777-8777-777777777777"
    private static let fixtureID = "88888888-8888-4888-8888-888888888888"
    private static let externalRoute = "axoloty/live/external"

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"))
    func peerWithdrawalKeepsLocalMQTTSubscription() async {
        let broker = TestMQTTBroker()
        do {
            let port = try broker.start()
            defer { broker.stop() }
            let namespace = "release-\(port)"
            let host = AxolotyRuntime(
                definition: try RuntimeBuilder(sourceID: Self.sourceID, namespace: namespace).finish(),
                transport: try makeBinding(port: port)
            )
            try await withTimeout("shared route start") { try await host.start() }
            defer { await host.stop() }
            let source = "66666666-6666-4666-8666-666666666666"
            let peer = Self.peerIDString
            let local = Self.fixtureID
            func advertisement(_ id: String, _ role: String) -> [UInt8] {
                Array("""
                {"object":{"objectId":"\(id)","coreType":"\(role)","objectType":"coaty.\(role)","name":"endpoint"}}
                """.utf8)
            }
            #expect(await host.publish(.advertise(advertisement(source, "IoSource"))) == .accepted)
            #expect(await host.publish(.advertise(advertisement(local, "IoActor"))) == .accepted)
            #expect(await host.receive(.profile(
                route: "coaty/3/\(namespace)/ADV:IoActor/\(peer)", payload: advertisement(peer, "IoActor"), nowMS: 1
            )) == .accepted)
            for actor in [local, peer] {
                let association = """
                {"ioSourceId":"\(source)","ioActorId":"\(actor)","associatingRoute":"\(Self.externalRoute)"}
                """
                #expect(await host.receive(.profile(
                    route: "coaty/3/\(namespace)/ASC:ctx/\(peer)", payload: Array(association.utf8), nowMS: 2
                )) == .accepted)
            }
            try await waitUntil("local route subscribed") {
                broker.subscriptions().contains { $0.filter == Self.externalRoute }
            }
            #expect(await host.conformanceObservation().state.associationSourceIDs.count == 2)
            #expect(await host.receive(.profile(
                route: "coaty/3/\(namespace)/DAD/\(peer)", payload: Array("{\"objectIds\":[\"\(peer)\"]}".utf8), nowMS: 3
            )) == .accepted)
            #expect(await host.conformanceObservation().state.associationSourceIDs == [Self.sourceID])

            // The outbound pump sends this value after any unsubscribe from the withdrawal.
            let value = Array("true".utf8)
            #expect(await host.publish(.ioValue(value)) == .accepted)
            try await waitUntil("surviving actor receives MQTT loopback") {
                await host.conformanceObservation().actions.contains { action in
                    guard case .deliver(let delivery) = action else { return false }
                    return delivery.deliveryKey == .ioActor(UUID16(parsing: local)!) && delivery.payload == value
                }
            }
            #expect(broker.subscriptions().contains { $0.filter == Self.externalRoute })
        } catch {
            Issue.record(error)
        }
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        arguments: ["coaty/3/denied/+/+", "coaty/3/denied/+/+/+"]
    )
    func startFailsWhenTheBrokerRefusesAProfileSubscription(filter: String) async throws {
        var configuration = TestMQTTBroker.Configuration()
        configuration.deniedFilters = [filter]
        let broker = TestMQTTBroker(configuration: configuration)
        let port = try broker.start()
        defer { broker.stop() }
        let runtime = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: Self.sourceID, namespace: "denied").finish(),
            transport: try makeBinding(port: port)
        )

        let error = await #expect(throws: AxolotyError.self) { try await runtime.start() }
        #expect(error?.userFriendlyMessage.contains("subscription to \(filter)") == true)
        #expect(await runtime.state() != .running)
        await runtime.close()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"))
    func withRunningReconnectsAfterABrokerRestart() async throws {
        let firstBroker = TestMQTTBroker()
        let port = try firstBroker.start()
        defer { firstBroker.stop() }
        let secondBroker = TestMQTTBroker(configuration: TestMQTTBroker.Configuration(port: port))
        defer { secondBroker.stop() }
        let runtime = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: Self.sourceID, namespace: "restart").finish(),
            transport: try makeBinding(port: port)
        )
        let policy = RuntimeReconnectPolicy.backoff(initial: .milliseconds(20), maximum: .milliseconds(100))
        let payload = Array(#"{"privateData":{"n":1}}"#.utf8)

        try await runtime.withRunning(reconnect: policy) { runtime in
            try await runtime.observe(.channel(identifier: "probe"), overflow: .latestValue) { events in
                firstBroker.stop()
                try await waitUntil("an attempt fails", timeout: .seconds(15)) {
                    // The loss is the first count, each attempt adds one.
                    await runtime.diagnosticsSnapshot().reconnects >= 3
                }
                try secondBroker.start()
                try await waitUntil("runtime reconnects", timeout: .seconds(15)) {
                    await runtime.state() == .running
                }
                secondBroker.injectPublication(topic: "coaty/3/restart/CHN:probe/\(Self.peerIDString)", payload: payload)
                var iterator = events.makeAsyncIterator()
                #expect(await iterator.next()?.value == payload)
            }
        }
        #expect(await runtime.state() == .closed)
    }

#if os(macOS)
    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        arguments: ["127.0.0.1", "::1"]
    )
    func refusedLoopbackConnectionFailsPromptly(host: String) async throws {
        // A bound, non-listening socket can time out on Darwin. Close the
        // ephemeral listener to get a real TCP refusal.
        let broker = TestMQTTBroker(configuration: .init(host: host))
        let port = try broker.start()
        broker.stop()
        let binding = try MQTTBinding(configuration: MQTTBindingConfiguration(host: host, port: UInt16(port)))
        let start = ContinuousClock.now
        do {
            try await binding.start(receive: { _ in }, lastWill: nil)
            await binding.stop()
            Issue.record("Unexpected connection to a stopped broker")
        } catch {
            let elapsed = start.duration(to: .now)
            #expect(elapsed < .seconds(2))
            guard case let .network(cause, _) = error else {
                Issue.record("Expected connection refused, got \(error)")
                return
            }
            #expect(String(describing: cause).contains("Connection refused"))
        }
    }
#endif

#if canImport(Glibc)
    @Test(.enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"))
    func connectionTimeoutBoundsTheExitDuringAHangingConnect() async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let runtime = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: Self.sourceID, namespace: "hang").finish(),
            transport: try makeBinding(port: port, timeoutMS: 500)
        )
        let policy = RuntimeReconnectPolicy.backoff(initial: .milliseconds(20), maximum: .milliseconds(20))
        let (listener, exit) = try await runtime.withRunning(reconnect: policy) { runtime in
            broker.stop()
            let listener = try UnresponsiveListener(port: port)
            let attempts = await runtime.diagnosticsSnapshot().reconnects
            try await waitUntil("a connect hangs", timeout: .seconds(15)) {
                await runtime.diagnosticsSnapshot().reconnects > attempts
            }
            return (listener, ContinuousClock.now)
        }
        // The MQTT library alone would wait 10 seconds for the connect.
        #expect(exit.duration(to: .now) < .seconds(5))
        listener.close()
        #expect(await runtime.state() == .closed)
    }
#endif

    /// Documents what `observe` delivers for a runtime's own publications.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"))
    func ownChannelPublicationIsAlsoEchoedByTheBroker() async {
        let broker = TestMQTTBroker()
        do {
            let port = try broker.start()
            defer { broker.stop() }
            let namespace = "echo-\(port)"
            let observer = AxolotyRuntime(
                definition: try RuntimeBuilder(sourceID: Self.sourceID, namespace: namespace).finish(),
                transport: try makeBinding(port: port)
            )
            let peer = AxolotyRuntime(
                definition: try RuntimeBuilder(sourceID: Self.peerID, namespace: namespace).finish(),
                transport: try makeBinding(port: port)
            )
            let advertisement = Array("""
            {"object":{"objectId":"\(Self.fixtureID)","coreType":"CoatyObject","objectType":"com.example.Echo","name":"e"}}
            """.utf8)
            try await withTimeout("echo start") {
                try await observer.start()
                try await peer.start()
            }
            defer {
                Task {
                    await observer.close()
                    await peer.close()
                }
            }
            try await observer.observe(.channel(identifier: "echo"), overflow: .lossSensitive(capacity: 8)) { channel in
                try await observer.observe(
                    .advertise(objectType: "com.example.Echo"), overflow: .lossSensitive(capacity: 8)
                ) { advertisements in
                    #expect(await observer.publish(.advertise(advertisement)) == .accepted)
                    #expect(await observer.publish(.channel(identifier: "echo", payload: advertisement)) == .accepted)
                    // The broker keeps the observer's order, so wait for its echo first.
                    var channelEvents = channel.makeAsyncIterator()
                    let local = await channelEvents.next()
                    let echo = await channelEvents.next()
                    #expect(local?.context.provenance == .local)
                    #expect(echo?.context.provenance == .transport)
                    #expect(echo?.context.sourceID == Self.sourceID)

                    #expect(await peer.publish(.channel(identifier: "echo", payload: advertisement)) == .accepted)
                    let other = Array(String(decoding: advertisement, as: UTF8.self)
                        .replacingOccurrences(of: Self.fixtureID, with: Self.peerIDString).utf8)
                    #expect(await peer.publish(.advertise(other)) == .accepted)
                    let sentinel = await channelEvents.next()
                    #expect(sentinel?.context.sourceID == Self.peerID)

                    // The Advertise echo came before the peer's, and was rejected.
                    var advertised = advertisements.makeAsyncIterator()
                    let own = await advertised.next()
                    let second = await advertised.next()
                    #expect(own?.context.provenance == .local)
                    #expect(second?.context.sourceID == Self.peerID)
                }
            }
        } catch {
            Issue.record(error)
        }
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1))
    )
    func brokerDropEndsARequestAndKeepsATypedObservation() async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let namespace = "drop-\(port)"
        let observer = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: Self.sourceID, namespace: namespace).finish(),
            transport: try makeBinding(port: port)
        )
        let peer = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: Self.peerID, namespace: namespace).finish(),
            transport: try makeBinding(port: port)
        )
        let objects = try RuntimeObjectContract(objectType: "com.example.Drop", object: .encoded)
        let unanswered = try RuntimeCallContract(operation: "unanswered", parameters: .encoded, output: .encoded)
        func object(id: String) -> [UInt8] {
            Array("""
            {"objectId":"\(id)","coreType":"CoatyObject","objectType":"com.example.Drop","name":"d"}
            """.utf8)
        }
        func advertise(_ object: [UInt8]) async -> RuntimeReceipt {
            await peer.publish(.advertise(Array("{\"object\":".utf8) + object + Array("}".utf8)))
        }

        do {
            try await observer.start()
            let connection = try #require(broker.connections().first?.id)
            try await peer.start()
            try await observer.observe(objects, overflow: .lossSensitive(capacity: 8)) { stream in
                var events = stream.makeAsyncIterator()
                let before = object(id: Self.fixtureID)
                #expect(await advertise(before) == .accepted)
                #expect(try await events.next()?.get() == before)

                let request = Task {
                    try await observer.first(unanswered.request(Array("{}".utf8)), deadline: .now + .seconds(50))
                }
                try await waitUntil("the Call is in flight") {
                    broker.publishedFrames().contains { $0.topic.contains("/CLL:unanswered/") }
                }
                try broker.injectDisconnect(connectionID: connection)
                await #expect(throws: RuntimeRequestError.disconnected) { try await request.value }
                try await waitUntil("the loss is reported") { await observer.state() == .reconnecting }

                await observer.reconnect()
                #expect(await observer.state() == .running)
                let after = object(id: Self.peerIDString)
                #expect(await advertise(after) == .accepted)
                #expect(try await events.next()?.get() == after)
            }
        } catch {
            Issue.record(error)
        }
        await observer.close()
        await peer.close()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"))
    func bindingLifecycleAgainstInProcessBroker() async throws {
        let timeout = Duration.seconds(15)
        let firstBroker = TestMQTTBroker()
        let port = try firstBroker.start()
        var broker: TestMQTTBroker? = firstBroker
        defer { broker?.stop() }
        let namespace = "axoloty-inprocess-\(port)"
        let subjectInbox = FrameInbox()
        let peerInbox = FrameInbox()
        let subject = try makeBinding(port: port)
        let peer = try makeBinding(port: port)

        do {
            try await withTimeout("subject MQTTBinding start", timeout: timeout) {
                try await subject.start(
                    receive: { frame in Task { await subjectInbox.append(frame) } },
                    lastWill: nil
                )
            }
            try await withTimeout("peer MQTTBinding start", timeout: timeout) {
                try await peer.start(
                    receive: { frame in Task { await peerInbox.append(frame) } },
                    lastWill: nil
                )
            }
            try await withTimeout("subject profile subscriptions", timeout: timeout) {
                try await subject.activateProfileInterest(namespace: namespace)
            }
            try await withTimeout("peer profile subscriptions", timeout: timeout) {
                try await peer.activateProfileInterest(namespace: namespace)
            }

            let profileRoute = "coaty/3/\(namespace)/ADV:Identity/\(Self.peerIDString)"
            let profilePayload = Array("{\"object\":{\"coreType\":\"Identity\",\"objectType\":\"coaty.Identity\",\"objectId\":\"\(Self.fixtureID)\"}}".utf8)
            try await peer.perform(.publish(RuntimeOutboundMessage(route: profileRoute, payload: profilePayload)))
            try await waitUntil("profile receive", timeout: timeout) {
                await subjectInbox.contains { frame in
                    if case let .profile(route, payload, _) = frame {
                        return route == profileRoute && payload == profilePayload
                    }
                    return false
                }
            }

            let unrelatedRoute = "other/\(namespace)/not-coaty"
            let beforeUnrelated = await subjectInbox.count
            try await peer.perform(.publish(RuntimeOutboundMessage(
                route: unrelatedRoute,
                payload: Array("unrelated".utf8)
            )))
            try await Task.sleep(for: .milliseconds(250))
            #expect(await subjectInbox.count == beforeUnrelated, "unrelated MQTT routes must be filtered")

            let external = try OwnedExternalRouteTransition(
                sourceID: Self.sourceID,
                actorID: Self.peerID,
                route: Array(Self.externalRoute.utf8)
            )
            try await subject.perform(.externalRouteActivated(external))
            let externalPayload = Array("{\"value\":42}".utf8)
            try await peer.perform(.publish(RuntimeOutboundMessage(
                route: Self.externalRoute,
                payload: externalPayload
            )))
            try await waitUntil("external route receive", timeout: timeout) {
                await subjectInbox.contains { frame in
                    if case let .externalIo(route, payload, _) = frame {
                        return route == Self.externalRoute && payload == externalPayload
                    }
                    return false
                }
            }

            let beforeDeactivation = await subjectInbox.count
            try await subject.perform(.externalRouteDeactivated(external))
            try await peer.perform(.publish(RuntimeOutboundMessage(
                route: Self.externalRoute,
                payload: Array("{\"value\":43}".utf8)
            )))
            try await Task.sleep(for: .milliseconds(250))
            #expect(await subjectInbox.count == beforeDeactivation, "a deactivated external route must be filtered")

            // Replace the broker on the same port to force a reconnect with no
            // container restart and no shell marker file.
            try await withTimeout("peer MQTTBinding stop for restart", timeout: timeout) { await peer.stop() }
            try await withTimeout("subject MQTTBinding stop for restart", timeout: timeout) { await subject.stop() }
            broker?.stop()
            let replacement = TestMQTTBroker(configuration: TestMQTTBroker.Configuration(port: port))
            broker = replacement
            try replacement.start()
            try await withTimeout("peer MQTTBinding restart", timeout: timeout) {
                try await peer.start(
                    receive: { frame in Task { await peerInbox.append(frame) } },
                    lastWill: nil
                )
                try await peer.activateProfileInterest(namespace: namespace)
            }
            try await withTimeout("subject MQTTBinding restart", timeout: timeout) {
                try await subject.start(
                    receive: { frame in Task { await subjectInbox.append(frame) } },
                    lastWill: nil
                )
                try await subject.activateProfileInterest(namespace: namespace)
            }
            let resumedRoute = "coaty/3/\(namespace)/ADV:Identity/\(Self.peerIDString)"
            try await peer.perform(.publish(RuntimeOutboundMessage(route: resumedRoute, payload: profilePayload)))
            try await waitUntil("post-restart profile receive", timeout: timeout) {
                await subjectInbox.contains { frame in
                    if case let .profile(route, payload, _) = frame {
                        return route == resumedRoute && payload == profilePayload
                    }
                    return false
                }
            }

            try await withTimeout("peer MQTTBinding stop", timeout: timeout) { await peer.stop() }
            try await withTimeout("subject MQTTBinding stop", timeout: timeout) { await subject.stop() }
        } catch {
            try? await withTimeout("peer MQTTBinding failure stop", timeout: timeout) { await peer.stop() }
            try? await withTimeout("subject MQTTBinding failure stop", timeout: timeout) { await subject.stop() }
            throw error
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"))
    func willIsDeliveredThroughInProcessBroker() async throws {
        let timeout = Duration.seconds(15)
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let willRoute = "axoloty/live/will"
        let willPayload = Array("gone".utf8)
        let observerInbox = FrameInbox()
        let observer = try makeBinding(port: port)
        let doomed = try makeBinding(port: port)
        defer {
            Task {
                await observer.stop()
                await doomed.stop()
            }
        }

        try await withTimeout("observer MQTTBinding start", timeout: timeout) {
            try await observer.start(
                receive: { frame in Task { await observerInbox.append(frame) } },
                lastWill: nil
            )
        }
        let established = Set(broker.connections().map(\.id))
        try await withTimeout("MQTTBinding start with a last will", timeout: timeout) {
            try await doomed.start(
                receive: { _ in },
                lastWill: try RuntimeTransportLastWill(topic: willRoute, payload: willPayload)
            )
        }
        let doomedID = try #require(broker.connections().map(\.id).first { !established.contains($0) })

        let transition = try OwnedExternalRouteTransition(
            sourceID: Self.sourceID,
            actorID: Self.peerID,
            route: Array(willRoute.utf8)
        )
        try await observer.perform(.externalRouteActivated(transition))
        try await waitUntil("will subscription", timeout: timeout) {
            broker.subscriptions().contains { $0.filter == willRoute }
        }

        try broker.injectDisconnect(connectionID: doomedID)
        try await waitUntil("will delivery", timeout: timeout) {
            await observerInbox.contains { frame in
                if case let .externalIo(route, payload, _) = frame {
                    return route == willRoute && payload == willPayload
                }
                return false
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"))
    func stopClosesInFlightConnect() async throws {
        let timeout = Duration.seconds(15)
        let broker = TestMQTTBroker(configuration: TestMQTTBroker.Configuration(connackDelayMS: 400))
        let port = try broker.start()
        defer { broker.stop() }
        let binding = try makeBinding(port: port)

        let start = Task { () -> Bool in
            do {
                try await binding.start(receive: { _ in }, lastWill: nil)
                return false
            } catch {
                return true
            }
        }
        try await waitUntil("broker accepted the TCP connection", timeout: timeout) {
            broker.connections().contains { $0.active }
        }
        let connectionID = try #require(broker.connections().first { $0.active }?.id)

        try await withTimeout("binding stop during connect", timeout: timeout) {
            await binding.stop()
        }

        // The delayed CONNACK completes the connect after stop began. The
        // client must have closed that connection before stop returned; the
        // broker observes the close on its event loop.
        try await waitUntil("connection closed after stop", timeout: timeout) {
            broker.connections().contains { $0.id == connectionID && $0.active } == false
        }
        #expect(await start.value)
    }

    /// A stop during a connect does not wait for a broker that does not answer.
    ///
    /// The stop comes at any step of the connect, also before MQTTNIO has a
    /// connection to close. The broker answers only after the test.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"))
    func stopDoesNotWaitForConnack() async throws {
        let broker = TestMQTTBroker(configuration: TestMQTTBroker.Configuration(connackDelayMS: 60_000))
        let port = try broker.start()
        defer { broker.stop() }
        for step in 0..<20 {
            let binding = try makeBinding(port: port, timeoutMS: 20_000)
            let attempt = StartAttempt()
            let start = Task {
                try? await binding.start(receive: { _ in }, lastWill: nil)
                await attempt.end()
            }
            try await withTimeout("stop \(step) during connect", timeout: .seconds(5)) {
                try await Task.sleep(for: .microseconds(100 * step))
                // A stop that comes before the start has no effect on it.
                repeat { await binding.stop() } while await !attempt.hasEnded
            }
            await start.value
        }
        try await waitUntil("every connection closed", timeout: .seconds(5)) {
            !broker.connections().contains { $0.active }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"))
    func hostedEightMiBQualificationAndSmallControlProgress() async throws {
        try await runBrokerPayloadQualification(
            limit: 8 * 1024 * 1024,
            hostedLimits: try RuntimeHostedLimits(maximumPayloadBytes: 8 * 1024 * 1024),
            rounds: 2,
            usePublicConfigInit: true
        )
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"))
    func hostedSixtyFourMiBInternalQualification() async throws {
        try await runBrokerPayloadQualification(
            limit: RuntimeHostedLimits.reference,
            hostedLimits: RuntimeHostedLimits.qualificationReference,
            rounds: 1,
            usePublicConfigInit: false
        )
    }

    private func runBrokerPayloadQualification(
        limit: Int,
        hostedLimits: RuntimeHostedLimits,
        rounds: Int,
        usePublicConfigInit: Bool
    ) async throws {
        let timeout = Duration.seconds(60)
        let broker = TestMQTTBroker(configuration: TestMQTTBroker.Configuration(excludesPublisherFromDelivery: true))
        let port = try broker.start()
        defer { broker.stop() }
        let rawNamespace = "qual-\(limit)-\(port)-"
        let namespace = rawNamespace + String(repeating: "n", count: 64 - rawNamespace.utf8.count)
        let channelID = String(repeating: "c", count: 128)
        let expectedRoute = "coaty/3/\(namespace)/CHN:\(channelID)/\(Self.peerIDString)"
        #expect(expectedRoute.utf8.count == 242)
        let maxTopic256Fixed = "coaty/3/\(namespace)/ADV::/\(Self.peerIDString)".utf8.count
        let route256 = "coaty/3/\(namespace)/ADV::" + String(repeating: "t", count: WireBufferConfig.maxTopicLength - maxTopic256Fixed) + "/\(Self.peerIDString)"
        #expect(route256.utf8.count == WireBufferConfig.maxTopicLength)

        let senderID = Self.peerID
        let receiverID = Self.sourceID
        let baseConfig = try MQTTBindingConfiguration(
            host: "127.0.0.1",
            port: UInt16(port),
            connectionTimeoutMS: 10_000,
            operationTimeoutMS: 10_000
        )
        let receiverConfig = usePublicConfigInit
            ? try MQTTBindingConfiguration(maximumPayloadBytes: limit, base: baseConfig)
            : try MQTTBindingConfiguration(qualificationMaximumPayloadBytes: limit, base: baseConfig)
        let senderConfig = usePublicConfigInit
            ? try MQTTBindingConfiguration(maximumPayloadBytes: limit, base: baseConfig)
            : try MQTTBindingConfiguration(qualificationMaximumPayloadBytes: limit, base: baseConfig)
        let oversizedPeerConfig = try MQTTBindingConfiguration(
            qualificationMaximumPayloadBytes: limit + 1,
            base: baseConfig
        )

        let capacities = RuntimeCapacities(hosted: hostedLimits, base: try RuntimeCapacities())
        var receiverBuilder = try RuntimeBuilder(sourceID: receiverID, namespace: namespace, capacities: capacities)
        let channelStream = try receiverBuilder.events(matching: .channel(identifier: channelID))
        var channelIterator = channelStream.makeAsyncIterator()
        _ = try receiverBuilder.respond(to: .discover) { _ in
            .response(Array(#"{"object":{"objectId":"88888888-8888-4888-8888-888888888888","coreType":"CoatyObject","objectType":"coaty.CoatyObject","name":"probe"}}"#.utf8))
        }
        let receiver = AxolotyRuntime(
            definition: try receiverBuilder.finish(),
            transport: try MQTTBinding(configuration: receiverConfig)
        )

        var senderBuilder = try RuntimeBuilder(sourceID: senderID, namespace: namespace, capacities: capacities)
        let resolveStream = try senderBuilder.events(matching: .family(.resolve))
        var resolveIterator = resolveStream.makeAsyncIterator()
        let sender = AxolotyRuntime(
            definition: try senderBuilder.finish(),
            transport: try MQTTBinding(configuration: senderConfig)
        )

        try await withTimeout("receiver start", timeout: timeout) { try await receiver.start() }
        try await withTimeout("sender start", timeout: timeout) { try await sender.start() }

        let directSenderBinding = try MQTTBinding(configuration: senderConfig)
        let probeBinding = try MQTTBinding(configuration: receiverConfig)
        let oversizedPeer = try MQTTBinding(configuration: oversizedPeerConfig)
        do {
            let validFrame = try Self.encodedCoatyJSONChannelFrame(count: limit)
            let overFrame = try Self.encodedCoatyJSONChannelFrame(count: limit + 1)
            #expect(validFrame.count == limit)
            #expect(overFrame.count == limit + 1)

            // Measure library-owned outbound ByteBuffer copy and inbound Array copy separately.
            let copyMetrics = RuntimeMQTTClient.measureBufferCopies(payload: validFrame)

            // Reject one byte over on outbound runtime publish and direct MQTTBinding.perform.
            let overReceipt = await sender.publish(.channel(identifier: channelID, payload: overFrame))
            #expect(overReceipt == .rejected(.capacityExceeded))
            try await directSenderBinding.start(receive: { _ in }, lastWill: nil)
            let overOutbound = try RuntimeOutboundMessage(
                route: route256,
                payload: overFrame,
                maximumPayloadBytes: limit + 1
            )
            do {
                try await directSenderBinding.perform(.publish(overOutbound))
                Issue.record("expected MQTTBinding.perform to reject \(limit + 1)-byte payload")
            } catch {
                guard case AxolotyError.invalidArgument(argument: "payload", reason: _) = error else {
                    Issue.record("expected invalidArgument for payload, got \(error)")
                    return
                }
            }

            // Measure raw mqtt-nio ingress assembly + Array copy over TCP via a direct binding pair.
            let probeCounters = RuntimeTransportDiagnostics()
            let probeInbox = FrameInbox()
            await probeBinding.setDiagnostics(probeCounters)
            try await probeBinding.start(
                receive: { frame in Task { await probeInbox.append(frame) } },
                lastWill: nil
            )
            try await probeBinding.activateProfileInterest(namespace: namespace)
            let directExternalRoute = "axoloty/direct/" + String(repeating: "d", count: WireBufferConfig.maxTopicLength - "axoloty/direct/".utf8.count)
            #expect(directExternalRoute.utf8.count == WireBufferConfig.maxTopicLength)
            try await probeBinding.perform(.externalRouteActivated(
                try OwnedExternalRouteTransition(
                    sourceID: Self.sourceID,
                    actorID: Self.peerID,
                    route: Array(directExternalRoute.utf8)
                )
            ))

            let directStart = ContinuousClock.now
            let exactOutbound = try RuntimeOutboundMessage(
                route: directExternalRoute,
                payload: validFrame,
                maximumPayloadBytes: limit
            )
            try await directSenderBinding.perform(.publish(exactOutbound))
            try await waitUntil("direct probe received exact frame", timeout: timeout) {
                await probeInbox.count == 1
            }
            let directBindingTransfer = directStart.duration(to: .now)
            let directIngressAssemblyEstimate = max(
                Duration.zero,
                directBindingTransfer - copyMetrics.outboundByteBufferCopy - copyMetrics.inboundArrayCopy
            )
            broker.clearInspection()

            // Drive end-to-end exact-limit transfers concurrently with small MQTT control ops.
            var maxControlLatency = Duration.zero
            var maxTransportTransfer = Duration.zero
            for round in 0..<rounds {
                let transferStart = ContinuousClock.now
                let acceptReceipt = await sender.publish(.channel(identifier: channelID, payload: validFrame))
                #expect(acceptReceipt == .accepted)

                let controlStart = ContinuousClock.now
                let controlRoute = "axoloty/qual/control/\(limit)/\(round)"
                let controlTransition = try OwnedExternalRouteTransition(
                    sourceID: Self.sourceID,
                    actorID: Self.peerID,
                    route: Array(controlRoute.utf8)
                )
                try await probeBinding.perform(.externalRouteActivated(controlTransition))
                try await probeBinding.perform(.externalRouteDeactivated(controlTransition))

                let correlation = try #require(UUID16(parsing: "00000000-0000-4000-8000-00000000010\(round)"))
                let reqReceipt = await sender.request(.discover(correlationID: correlation, payload: Array("{}".utf8), timeoutMS: 10_000))
                #expect(reqReceipt == .accepted)
                let resolve: RuntimeEventValue
                do {
                    resolve = try await nextValue(&resolveIterator, timeout: timeout)
                } catch {
                    let sSnap = await sender.diagnosticsSnapshot()
                    let rSnap = await receiver.diagnosticsSnapshot()
                    let topics = broker.publishedFrames().map(\.topic)
                    print("DEBUG timeout round=\(round) sender=\(sSnap) receiver=\(rSnap) topics=\(topics)")
                    throw error
                }
                #expect(resolve.context.correlationID == correlation)
                #expect(await sender.cancel(correlationID: correlation))
                maxControlLatency = max(maxControlLatency, controlStart.duration(to: .now))

                let delivered = try await nextValue(&channelIterator, timeout: timeout)
                maxTransportTransfer = max(maxTransportTransfer, transferStart.duration(to: .now))
                #expect(delivered.value.count == limit)
                try await waitUntil("probe received exact frame", timeout: timeout) {
                    await probeInbox.count >= round + 2
                }
                try await waitUntil("hosted retention pools drain", timeout: timeout) {
                    let s = await sender.diagnosticsSnapshot()
                    let r = await receiver.diagnosticsSnapshot()
                    return s.outboundRetention?.frames == 0 && r.ingressRetention?.frames == 0
                }
                broker.clearInspection()
            }

            // Send one byte over from a larger peer over real TCP to prove mqtt-nio
            // assembles the packet before RuntimeMQTTClient drops it prior to Array copy.
            try await oversizedPeer.start(receive: { _ in }, lastWill: nil)
            try await oversizedPeer.perform(.publish(overOutbound))

            try await waitUntil("receiver and probe count oversized inbound payload", timeout: timeout) {
                await receiver.diagnosticsSnapshot().oversizedSamples == 1 &&
                    probeCounters.snapshot().oversizedSamples == 1
            }
            #expect(await receiver.state() == .running)
            #expect(await receiver.diagnosticsSnapshot().ingressRetention?.frames == 0)
            #expect(await receiver.diagnosticsSnapshot().ingressRetention?.sizeRejections == 0)
            #expect(probeCounters.snapshot().oversizedSamples == 1)

            let senderSnapshot = await sender.diagnosticsSnapshot()
            let receiverSnapshot = await receiver.diagnosticsSnapshot()
            #expect((senderSnapshot.outboundRetention?.peakBytes ?? 0) >= limit)
            #expect((receiverSnapshot.ingressRetention?.peakBytes ?? 0) >= limit)
            #expect(senderSnapshot.outboundRetention?.bytes == 0)
            #expect(receiverSnapshot.ingressRetention?.bytes == 0)

            let rssSummary = Self.linuxMemorySummary()
            print(
                "mqtt-qual limit=\(limit) topicBytes=\(route256.utf8.count) channelRouteBytes=\(expectedRoute.utf8.count) " +
                "outboundByteBufferCopy=\(copyMetrics.outboundByteBufferCopy) " +
                "inboundArrayCopy=\(copyMetrics.inboundArrayCopy) " +
                "directBindingTransfer=\(directBindingTransfer) " +
                "directAssemblyAndWire=\(directIngressAssemblyEstimate) " +
                "runtimeLoopbackMax=\(maxTransportTransfer) " +
                "smallControlMax=\(maxControlLatency) \(rssSummary)"
            )
            await oversizedPeer.stop()
            await probeBinding.stop()
            await directSenderBinding.stop()
            await sender.close()
            await receiver.close()
        } catch {
            await oversizedPeer.stop()
            await probeBinding.stop()
            await directSenderBinding.stop()
            await sender.close()
            await receiver.close()
            throw error
        }
    }

    private static func encodedCoatyJSONChannelFrame(count: Int) throws -> [UInt8] {
        let codec = WireCodec(profile: .coaty3JSON, maximumPayloadBytes: count)
        let prefix = Array(#"{"blob":""#.utf8)
        let suffix = Array(#""}"#.utf8)
        let overhead = Array(#"{"privateData":}"#.utf8).count
        var field = [UInt8](repeating: 0x61, count: count - overhead)
        field.replaceSubrange(0..<prefix.count, with: prefix)
        field.replaceSubrange((field.count - suffix.count)..<field.count, with: suffix)
        let data = try OwnedChannelWireData(codec: codec, object: nil, objects: nil, privateData: field)
        return try OwnedWireEvent.channel(data).encodedBytes(capacity: count)
    }

    private static func linuxMemorySummary() -> String {
        #if os(Linux)
        guard let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8) else { return "" }
        return status.split(separator: "\n")
            .filter { $0.hasPrefix("VmRSS:") || $0.hasPrefix("VmHWM:") }
            .joined(separator: " ")
        #else
        return ""
        #endif
    }

    private func makeBinding(port: Int, timeoutMS: UInt32 = 10_000) throws -> MQTTBinding {
        try MQTTBinding(configuration: MQTTBindingConfiguration(
            host: "127.0.0.1",
            port: UInt16(port),
            connectionTimeoutMS: timeoutMS,
            operationTimeoutMS: timeoutMS
        ))
    }
}

#if canImport(Glibc)
/// A listener with a full accept queue, so a new connect gets no answer.
private struct UnresponsiveListener {
    private let descriptors: [Int32]

    init(port: Int) throws {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        // The first socket listens. The others fill its queue and are never accepted.
        descriptors = (0..<4).map { _ in socket(AF_INET, Int32(SOCK_STREAM.rawValue | SOCK_NONBLOCK.rawValue), 0) }
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isListening = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                var reuse: Int32 = 1
                setsockopt(descriptors[0], SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
                guard bind(descriptors[0], address, size) == 0, listen(descriptors[0], 0) == 0 else { return false }
                for client in descriptors.dropFirst() { _ = connect(client, address, size) }
                return true
            }
        }
        guard isListening else {
            let code = errno
            close()
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    func close() {
        for descriptor in descriptors { Glibc.close(descriptor) }
    }
}
#endif

private actor FrameInbox {
    private var frames: [RuntimeInboundFrame] = []

    func append(_ frame: RuntimeInboundFrame) {
        frames.append(frame)
    }

    var count: Int { frames.count }

    func contains(_ predicate: @Sendable (RuntimeInboundFrame) -> Bool) -> Bool {
        frames.contains(where: predicate)
    }
}
