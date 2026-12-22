// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
@testable import AxolotyMQTT
import AxolotyProtocol
import AxolotyTestSupport
@_spi(AxolotyRuntimeAdapter) import AxolotyWire
import Foundation
import Testing

/// Broker-backed coverage for the host MQTT transport boundary.
///
/// The test uses two real bindings. The second binding publishes frames so the
/// receive assertions cannot pass from local queue admission alone. The shell
/// runner restarts Mosquitto between the two binding sessions and retains both
/// the application log and an independent MQTT capture.
struct MQTTBindingNetworkTests {
    private static let sourceID = UUID16(parsing: "66666666-6666-4666-8666-666666666666")!
    private static let peerID = UUID16(parsing: "77777777-7777-4777-8777-777777777777")!
    /// The canonical hyphenated form. `UUID16` has no string accessor, so
    /// string interpolation would emit its debug description and build a topic
    /// with spaces, which the runtime rejects as a profile route.
    private static let peerIDString = "77777777-7777-4777-8777-777777777777"
    private static let fixtureID = "88888888-8888-4888-8888-888888888888"
    private static let externalRoute = "axoloty/live/external"

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] == "1"))
    func bindingNetworkLifecycle() async throws {
        let environment = ProcessInfo.processInfo.environment
        let namespace = environment["WIRE_NAMESPACE"] ?? "axoloty-mqtt-binding"
        let timeout = Duration.seconds(30)
        let subjectInbox = FrameInbox()
        let peerInbox = FrameInbox()
        let subject = try makeBinding(environment: environment)
        let peer = try makeBinding(environment: environment)

        do {
            report("starting")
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
            report("started", "namespace=\(namespace)")

            let profileRoute = "coaty/3/\(namespace)/ADV:Identity/\(Self.peerIDString)"
            let profilePayload = Array("{\"object\":{\"coreType\":\"Identity\",\"objectType\":\"coaty.Identity\",\"objectId\":\"\(Self.fixtureID)\"}}".utf8)
            try await peer.perform(.publish(RuntimeOutboundMessage(route: profileRoute, payload: profilePayload)))
            try await waitFor("profile receive", timeout: timeout) {
                await subjectInbox.contains { frame in
                    if case let .profile(route, payload, _) = frame {
                        return route == profileRoute && payload == profilePayload
                    }
                    return false
                }
            }
            report("profile-received", "route=\(profileRoute)")

            let unrelatedRoute = "other/\(namespace)/not-coaty"
            let beforeUnrelated = await subjectInbox.count
            try await peer.perform(.publish(RuntimeOutboundMessage(
                route: unrelatedRoute,
                payload: Array("unrelated".utf8)
            )))
            try await Task.sleep(for: .milliseconds(250))
            #expect(await subjectInbox.count == beforeUnrelated, "unrelated MQTT routes must be filtered")
            report("receive-filtered", "route=\(unrelatedRoute)")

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
            try await waitFor("external route receive", timeout: timeout) {
                await subjectInbox.contains { frame in
                    if case let .externalIo(route, payload, _) = frame {
                        return route == Self.externalRoute && payload == externalPayload
                    }
                    return false
                }
            }
            report("external-route-received", "route=\(Self.externalRoute)")

            let beforeDeactivation = await subjectInbox.count
            try await subject.perform(.externalRouteDeactivated(external))
            try await peer.perform(.publish(RuntimeOutboundMessage(
                route: Self.externalRoute,
                payload: Array("{\"value\":43}".utf8)
            )))
            try await Task.sleep(for: .milliseconds(250))
            #expect(await subjectInbox.count == beforeDeactivation, "deactivated external route must be filtered")
            report("external-route-deactivated", "route=\(Self.externalRoute)")

            try await qualifyEightMiBOverMosquitto(environment: environment, namespace: namespace, timeout: timeout)
            report("hosted-8mib-qualified")

            if let ready = environment["WIRE_MQTT_BINDING_READY"] {
                try mark(ready)
                report("awaiting-broker-restart")
                try await waitForFile("broker restart marker", path: environment["WIRE_MQTT_BINDING_RESTARTED"], timeout: timeout)
                try? await withTimeout("subject MQTTBinding stop for restart", timeout: timeout) { await subject.stop() }
                try await withTimeout("subject MQTTBinding restart", timeout: timeout) {
                    try await subject.start(
                        receive: { frame in Task { await subjectInbox.append(frame) } },
                        lastWill: nil
                    )
                    try await subject.activateProfileInterest(namespace: namespace)
                }
                if let resubscribeReady = environment["WIRE_MQTT_BINDING_RESUBSCRIBE_READY"] {
                    try mark(resubscribeReady)
                }
                report("reconnected")
                try await waitFor("post-restart profile receive", timeout: timeout) {
                    await subjectInbox.contains { frame in
                        if case let .profile(route, payload, _) = frame {
                            return route.hasPrefix("coaty/3/\(namespace)/") &&
                                String(decoding: payload, as: UTF8.self).contains("wire-fixture")
                        }
                        return false
                    }
                }
                report("post-restart-received")
            }

            try await withTimeout("peer MQTTBinding stop", timeout: timeout) { await peer.stop() }
            try await withTimeout("subject MQTTBinding stop", timeout: timeout) { await subject.stop() }
            report("stopped")
        } catch {
            try? await withTimeout("peer MQTTBinding failure stop", timeout: timeout) { await peer.stop() }
            try? await withTimeout("subject MQTTBinding failure stop", timeout: timeout) { await subject.stop() }
            report("failed", "error=\(error)")
            throw error
        }
    }

    private func makeBinding(environment: [String: String]) throws -> MQTTBinding {
        let host = environment["WIRE_BROKER_HOST"] ?? "127.0.0.1"
        let port = UInt16(environment["WIRE_BROKER_PORT"] ?? "1883") ?? 1883
        let operationTimeout = UInt32(environment["WIRE_MQTT_OPERATION_TIMEOUT_MS"] ?? "10000") ?? 1000
        return try MQTTBinding(configuration: MQTTBindingConfiguration(
            host: host,
            port: port,
            connectionTimeoutMS: 10_000,
            operationTimeoutMS: operationTimeout
        ))
    }

    private func qualifyEightMiBOverMosquitto(
        environment: [String: String],
        namespace: String,
        timeout: Duration
    ) async throws {
        let eightMiB = 8 * 1024 * 1024
        let host = environment["WIRE_BROKER_HOST"] ?? "127.0.0.1"
        let port = UInt16(environment["WIRE_BROKER_PORT"] ?? "1883") ?? 1883
        let operationTimeout = UInt32(environment["WIRE_MQTT_OPERATION_TIMEOUT_MS"] ?? "10000") ?? 1000
        let baseConfig = try MQTTBindingConfiguration(
            host: host,
            port: port,
            connectionTimeoutMS: 10_000,
            operationTimeoutMS: operationTimeout
        )
        let hostedConfig = try MQTTBindingConfiguration(maximumPayloadBytes: eightMiB, base: baseConfig)
        let oversizedConfig = try MQTTBindingConfiguration(
            qualificationMaximumPayloadBytes: eightMiB + 1,
            base: baseConfig
        )
        let subjectHosted = try MQTTBinding(configuration: hostedConfig)
        let peerHosted = try MQTTBinding(configuration: hostedConfig)
        let oversizedPeer = try MQTTBinding(configuration: oversizedConfig)
        let hostedCounters = RuntimeTransportDiagnostics()
        let hostedInbox = FrameInbox()
        await subjectHosted.setDiagnostics(hostedCounters)
        do {
            try await withTimeout("hosted MQTTBinding start", timeout: timeout) {
                try await subjectHosted.start(
                    receive: { frame in Task { await hostedInbox.append(frame) } },
                    lastWill: nil
                )
                try await peerHosted.start(receive: { _ in }, lastWill: nil)
                try await oversizedPeer.start(receive: { _ in }, lastWill: nil)
                try await subjectHosted.activateProfileInterest(namespace: namespace)
            }

            let fixed = "coaty/3/\(namespace)/CHN:/\(Self.peerIDString)".utf8.count
            let channelID = String(repeating: "m", count: WireBufferConfig.maxTopicLength - fixed)
            let route256 = "coaty/3/\(namespace)/CHN:\(channelID)/\(Self.peerIDString)"
            #expect(route256.utf8.count == WireBufferConfig.maxTopicLength)

            let codec = WireCodec(profile: .coaty3JSON, maximumPayloadBytes: eightMiB)
            let prefix = Array(#"{"blob":""#.utf8)
            let suffix = Array(#""}"#.utf8)
            let overhead = Array(#"{"privateData":}"#.utf8).count
            var field = [UInt8](repeating: 0x61, count: eightMiB - overhead)
            field.replaceSubrange(0..<prefix.count, with: prefix)
            field.replaceSubrange((field.count - suffix.count)..<field.count, with: suffix)
            let exactFrame = try OwnedWireEvent.channel(
                try OwnedChannelWireData(codec: codec, object: nil, objects: nil, privateData: field)
            ).encodedBytes(capacity: eightMiB)
            #expect(exactFrame.count == eightMiB)

            let overCodec = WireCodec(profile: .coaty3JSON, maximumPayloadBytes: eightMiB + 1)
            var overField = [UInt8](repeating: 0x61, count: eightMiB + 1 - overhead)
            overField.replaceSubrange(0..<prefix.count, with: prefix)
            overField.replaceSubrange((overField.count - suffix.count)..<overField.count, with: suffix)
            let overFrame = try OwnedWireEvent.channel(
                try OwnedChannelWireData(codec: overCodec, object: nil, objects: nil, privateData: overField)
            ).encodedBytes(capacity: eightMiB + 1)
            #expect(overFrame.count == eightMiB + 1)

            try await peerHosted.perform(.publish(
                try RuntimeOutboundMessage(route: route256, payload: exactFrame, maximumPayloadBytes: eightMiB)
            ))
            let controlTransition = try OwnedExternalRouteTransition(
                sourceID: Self.sourceID,
                actorID: Self.peerID,
                route: Array("axoloty/live/control-8mib".utf8)
            )
            try await subjectHosted.perform(.externalRouteActivated(controlTransition))
            try await subjectHosted.perform(.externalRouteDeactivated(controlTransition))

            try await waitFor("8 MiB Mosquitto receive", timeout: timeout) {
                await hostedInbox.contains { frame in
                    if case let .profile(route, payload, _) = frame {
                        return route == route256 && payload.count == eightMiB
                    }
                    return false
                }
            }

            let overMessage = try RuntimeOutboundMessage(
                route: route256,
                payload: overFrame,
                maximumPayloadBytes: eightMiB + 1
            )
            do {
                try await peerHosted.perform(.publish(overMessage))
                Issue.record("expected peerHosted to reject 8 MiB + 1 publish")
            } catch {
                guard case AxolotyError.invalidArgument(argument: "payload", reason: _) = error else {
                    Issue.record("expected invalidArgument for payload, got \(error)")
                    return
                }
            }

            let countBeforeOver = await hostedInbox.count
            try await oversizedPeer.perform(.publish(overMessage))
            try await waitFor("Mosquitto 8 MiB + 1 inbound rejection", timeout: timeout) {
                hostedCounters.snapshot().oversizedSamples == 1
            }
            #expect(await hostedInbox.count == countBeforeOver)
            await oversizedPeer.stop()
            await peerHosted.stop()
            await subjectHosted.stop()
        } catch {
            await oversizedPeer.stop()
            await peerHosted.stop()
            await subjectHosted.stop()
            throw error
        }
    }

    private func waitFor(
        _ label: String,
        timeout: Duration,
        condition: @escaping @Sendable () async -> Bool
    ) async throws {
        try await waitUntil(label, timeout: timeout) { await condition() }
    }

    private func waitForFile(
        _ label: String,
        path: String?,
        timeout: Duration
    ) async throws {
        guard let path, !path.isEmpty else {
            throw AxolotyError.invalidArgument(argument: "marker", reason: "missing \(label) path")
        }
        try await waitFor(label, timeout: timeout) {
            FileManager.default.fileExists(atPath: path)
        }
    }

    private func mark(_ path: String) throws {
        try Data("ready\n".utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private func report(_ state: String, _ detail: String = "") {
        let suffix = detail.isEmpty ? "" : ",\"detail\":\"\(detail.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\""
        FileHandle.standardError.write(Data("{\"state\":\"\(state)\"\(suffix)}\n".utf8))
    }
}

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
