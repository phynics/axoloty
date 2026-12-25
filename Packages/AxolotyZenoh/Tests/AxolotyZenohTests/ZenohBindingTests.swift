// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Testing
import Foundation

import Axoloty
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire
import AxolotyTransportContractTestSupport
@testable import AxolotyZenoh
@testable import AxolotyZenohCore

@Suite("Zenoh runtime transport")
struct ZenohBindingTests {
    @Test("starts and stops one serialized session")
    func startAndStop() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)

        #expect(binding.capabilities.contains(.recoveryNotifications))
        #expect(!binding.capabilities.contains(.lastWill))
        try await binding.start(
            receive: { _ in },
            lastWill: RuntimeTransportLastWill(topic: "will", payload: [1])
        )
        await binding.stop()

        #expect(session.operations == [.open(
            Array("tcp/127.0.0.1:7447".utf8),
            mode: .client,
            multicastScoutingEnabled: false
        ), .close])
    }

    @Test("forwards the client mode and scouting choice when opening")
    func clientOpenForwardsModeAndScouting() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)

        try await binding.start { _ in }
        await binding.stop()

        #expect(session.operations == [.open(
            Array("tcp/127.0.0.1:7447".utf8),
            mode: .client,
            multicastScoutingEnabled: false
        ), .close])
    }

    @Test("forwards peer mode and scouting discovery when opening")
    func peerOpenForwardsModeAndScouting() async throws {
        let session = RecordingZenohSession()
        let configuration = try ZenohBindingConfiguration(mode: .peer)
        let binding = try makeBinding(configuration: configuration, session: session)

        try await binding.start { _ in }
        await binding.stop()

        #expect(session.operations == [.open(
            [],
            mode: .peer,
            multicastScoutingEnabled: true
        ), .close])
        #expect(session.lastConfiguration?.gossipScoutingEnabled == false)
    }

    @Test("forwards the gossip setting when opening")
    func openForwardsGossip() async throws {
        let session = RecordingZenohSession()
        let configuration = try ZenohBindingConfiguration(mode: .peer, gossipScoutingEnabled: true)
        let binding = try makeBinding(configuration: configuration, session: session)

        try await binding.start { _ in }
        await binding.stop()

        #expect(session.lastConfiguration?.gossipScoutingEnabled == true)
    }

    @Test("peer mode never reports a router-loss failure or recovery")
    func peerModeIgnoresRouterPresence() async throws {
        let session = RecordingZenohSession()
        let now = NanosecondTestClock()
        let configuration = try ZenohBindingConfiguration(mode: .peer)
        let binding = try makeBinding(
            configuration: configuration,
            session: session,
            now: { now.value },
            debounce: 1_000
        )
        let failures = FailureRecorder()
        let recoveries = RecoveryRecorder()
        await binding.setFailureHandler { failures.append($0) }
        await binding.setRecoveryHandler { recoveries.append() }
        try await binding.start { _ in }

        session.connectedRouters = 3
        binding.drainReceiveQueues()
        session.connectedRouters = 0
        binding.drainReceiveQueues()
        now.advance(by: 10_000)
        binding.drainReceiveQueues()

        #expect(failures.snapshot().isEmpty)
        #expect(recoveries.snapshot() == 0)
        #expect(session.pollCount == 0)
        await binding.stop()
    }

    @Test("peer mode still publishes after a simulated peer change")
    func peerModePublishesAfterPresenceChange() async throws {
        let session = RecordingZenohSession()
        let configuration = try ZenohBindingConfiguration(mode: .peer)
        let binding = try makeBinding(configuration: configuration, session: session)
        try await binding.start { _ in }

        session.connectedRouters = 2
        binding.drainReceiveQueues()
        session.connectedRouters = 0
        binding.drainReceiveQueues()

        try await binding.perform(.publish(RuntimeOutboundMessage(route: "axoloty/1/node/ADV/source", payload: [9])))
        #expect(session.operations.last == .publish(Array("axoloty/1/node/ADV/source".utf8), [9]))
        await binding.stop()
    }

    @Test("ZenohBinding satisfies the shared runtime transport contract")
    func sharedTransportContract() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)
        try await runRuntimeTransportContract(using: ZenohContractFixture(binding: binding, session: session))
    }

    @Test("publishes the resolved route and an owned payload copy")
    func publishMapping() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)
        let counters = RuntimeTransportDiagnostics()
        await binding.setDiagnostics(counters)
        try await binding.start { _ in }
        var payload: [UInt8] = [0, 1, 2, 255]
        let message = try RuntimeOutboundMessage(route: "axoloty/1/node/ADV/source", payload: payload)
        payload[0] = 99

        try await binding.perform(.publish(message))

        #expect(session.operations.last == .publish(
            Array("axoloty/1/node/ADV/source".utf8),
            [0, 1, 2, 255]
        ))
        #expect(counters.snapshot().publishedFrames == 1)
        await binding.stop()
    }

    @Test("counts successful opens, reconnects, and active external subscriptions")
    func transportLifecycleCounters() async throws {
        let binding = try makeBinding(session: RecordingZenohSession())
        let counters = RuntimeTransportDiagnostics()
        await binding.setDiagnostics(counters)

        try await binding.start { _ in }
        try await binding.perform(.externalRouteActivated(transition("legacy/value")))
        #expect(counters.snapshot().sessionOpens == 1)
        #expect(counters.snapshot().reconnects == 0)
        #expect(counters.snapshot().activeExternalSubscriptions == 1)
        await binding.stop()
        #expect(counters.snapshot().activeExternalSubscriptions == 0)

        try await binding.start { _ in }
        #expect(counters.snapshot().sessionOpens == 2)
        #expect(counters.snapshot().reconnects == 1)
        await binding.stop()
    }

    @Test("activates and deactivates one exact external route")
    func exactExternalRouteLifecycle() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)
        try await binding.start { _ in }
        let route = "legacy/source/value"

        try await binding.perform(.externalRouteActivated(transition(route)))
        try await binding.perform(.externalRouteActivated(transition(route)))
        try await binding.perform(.externalRouteDeactivated(transition(route)))
        try await binding.perform(.externalRouteDeactivated(transition(route)))
        await #expect(throws: AxolotyError.self) {
            try await binding.perform(.externalRouteActivated(transition("legacy/*/value")))
        }

        #expect(session.operations == [
            .open(Array("tcp/127.0.0.1:7447".utf8), mode: .client, multicastScoutingEnabled: false),
            .subscribe(Array(route.utf8), id: 1),
            .unsubscribe(1),
        ])
        await binding.stop()
    }

    @Test("installs and removes exactly the two bounded profile shapes")
    func profileInterestMapping() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)
        try await binding.start { _ in }

        try await binding.activateProfileInterest(namespace: "node")
        try await binding.deactivateProfileInterest(namespace: "node")
        let operationCount = session.operations.count
        for invalidNamespace in ["", "a/b", "a#b", "a+b", "a*b", String(repeating: "a", count: 65)] {
            await #expect(throws: AxolotyError.self) {
                try await binding.activateProfileInterest(namespace: invalidNamespace)
            }
        }
        #expect(session.operations.count == operationCount)

        #expect(session.operations == [
            .open(Array("tcp/127.0.0.1:7447".utf8), mode: .client, multicastScoutingEnabled: false),
            .subscribe(Array("axoloty/1/node/*/*".utf8), id: 1),
            .subscribe(Array("axoloty/1/node/*/*/*".utf8), id: 2),
            .unsubscribe(1),
            .unsubscribe(2),
        ])
        let subscribedRoutes = session.operations.compactMap { operation -> [UInt8]? in
            guard case let .subscribe(route, _) = operation else { return nil }
            return route
        }
        #expect(!subscribedRoutes.contains(Array("axoloty/1/node/**".utf8)))
        await binding.stop()
    }

    @Test("retains profile handles when rollback removal fails")
    func profileSubscriptionRollbackRetainsHandles() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)
        try await binding.start { _ in }
        session.subscribeFailureOnAttempt = 2
        session.unsubscribeResult = .transportError

        do {
            try await binding.activateProfileInterest(namespace: "node")
            Issue.record("expected profile subscription failure")
        } catch {
            #expect(error.userFriendlyMessage.contains("injected subscribe failure"))
            #expect(error.userFriendlyMessage.contains("rollback failed"))
        }
        session.unsubscribeResult = .success
        try await binding.deactivateProfileInterest(namespace: "node")

        #expect(session.operations == [
            .open(Array("tcp/127.0.0.1:7447".utf8), mode: .client, multicastScoutingEnabled: false),
            .subscribe(Array("axoloty/1/node/*/*".utf8), id: 1),
            .subscribe(Array("axoloty/1/node/*/*/*".utf8), id: 2),
            .unsubscribe(1),
            .unsubscribe(1),
        ])
        await binding.stop()
    }

    @Test("same-namespace profile interest recovers after retained rollback handles are cleared")
    func profileInterestReactivationAfterRollback() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)
        try await binding.start { _ in }
        session.subscribeFailureOnAttempt = 2
        session.unsubscribeResult = .transportError
        await #expect(throws: AxolotyError.self) {
            try await binding.activateProfileInterest(namespace: "node")
        }

        session.unsubscribeResult = .success
        do {
            try await binding.activateProfileInterest(namespace: "node")
            Issue.record("incomplete retained state must require explicit cleanup")
        } catch {
            guard case let .runtime(code, _) = error else {
                Issue.record("expected incomplete-state error, got \(error)")
                return
            }
            #expect(code == .subscriptionFailed)
        }
        try await binding.deactivateProfileInterest(namespace: "node")
        session.subscribeFailureOnAttempt = nil
        try await binding.activateProfileInterest(namespace: "node")
        try await binding.deactivateProfileInterest(namespace: "node")

        #expect(session.operations.suffix(4).elementsEqual([
            .subscribe(Array("axoloty/1/node/*/*".utf8), id: 3),
            .subscribe(Array("axoloty/1/node/*/*/*".utf8), id: 4),
            .unsubscribe(3),
            .unsubscribe(4),
        ]))
        await binding.stop()
        #expect(session.operations.last == .close)
    }

    @Test("profile namespace changes are rejected and stopped deactivation is harmless")
    func profileNamespaceAndStoppedDeactivationContract() async throws {
        let binding = try makeBinding(session: RecordingZenohSession())
        try await binding.deactivateProfileInterest(namespace: "node")
        try await binding.start { _ in }
        try await binding.activateProfileInterest(namespace: "node")

        do {
            try await binding.activateProfileInterest(namespace: "other")
            Issue.record("a live profile namespace cannot be replaced in place")
        } catch {
            guard case .invalidConfiguration = error else {
                Issue.record("expected invalidConfiguration, got \(error)")
                return
            }
        }

        await binding.stop()
        try await binding.deactivateProfileInterest(namespace: "node")
    }

    @Test("classifies routes using the active namespace and binding bounds")
    func routeClassification() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)
        try await binding.start { _ in }

        #expect(classify("other/source", with: binding) == .external)
        let profileRoute = "axoloty/1/node/IOV/00000000-0000-4000-8000-000000000001"
        #expect(classify(profileRoute, with: binding) == .unrelated)
        try await binding.activateProfileInterest(namespace: "node")
        #expect(classify(profileRoute, with: binding) == .coaty)
        #expect(classify("axoloty/1/other/IOV/00000000-0000-4000-8000-000000000001", with: binding) == .unrelated)
        #expect(classify("axoloty/1/node/ADV/00000000-0000-4000-8000-000000000001", with: binding) == .unrelated)
        #expect(classify("coaty/3/node/IOV/00000000-0000-4000-8000-000000000001", with: binding) == .external)
        #expect(binding.wireProfile == .axoloty1CBOR)
        #expect(classify("bad//route", with: binding) == .unrelated)
        #expect(classify("bad/+/route", with: binding) == .unrelated)
        #expect(classify("bad/*/route", with: binding) == .unrelated)

        await binding.stop()
        #expect(classify(profileRoute, with: binding) == .unrelated)
    }

    @Test("classification and activation use one external-route rule", arguments: [
        ("plant/line-7/temperature", true), ("quoted\"key", true), ("control\u{1}", true),
        ("wild/*", false), ("wild/**", false), ("wild/$*", false), ("price/$", false), ("query?", false), ("hash#", false),
        ("mqtt/+", false), ("nul\0", false), ("/leading", false), ("trailing/", false), ("double//slash", false),
        ("axoloty/1/other/IOV/00000000-0000-4000-8000-000000000001", false),
    ])
    func oneExternalRouteRule(route: String, isUsable: Bool) async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)
        try await binding.start { _ in }

        #expect(classify(route, with: binding) == (isUsable ? .external : .unrelated))
        if isUsable {
            try await binding.perform(.externalRouteActivated(transition(route)))
        } else {
            await #expect(throws: AxolotyError.self) {
                try await binding.perform(.externalRouteActivated(transition(route)))
            }
        }
        #expect(session.operations.contains(.subscribe(Array(route.utf8), id: 1)) == isUsable)
        await binding.stop()
    }

    @Test("a route is subscribed again after its unsubscription failed")
    func failedUnsubscriptionDropsTheRoute() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)
        try await binding.start { _ in }
        try await binding.perform(.externalRouteActivated(transition("plant/a")))
        session.unsubscribeResult = .transportError
        await #expect(throws: AxolotyError.self) {
            try await binding.perform(.externalRouteDeactivated(transition("plant/a")))
        }
        try await binding.perform(.externalRouteActivated(transition("plant/a")))
        #expect(session.operations.suffix(3) == [
            .subscribe(Array("plant/a".utf8), id: 1), .unsubscribe(1), .subscribe(Array("plant/a".utf8), id: 2),
        ])
        await binding.stop()
    }

    @Test("audits axoloty/1 namespace key expressions, wildcard isolation, and external route boundaries")
    func topologyAKeyExpressionAndRouteAudit() async throws {
        #expect(ZenohBindingSupport.profileInterestRoutes(namespace: "common") == [
            "axoloty/1/common/*/*",
            "axoloty/1/common/*/*/*",
        ])
        #expect(ZenohBindingSupport.profileInterestRoutes(namespace: "hosted") == [
            "axoloty/1/hosted/*/*",
            "axoloty/1/hosted/*/*/*",
        ])

        for invalid in ["", "a/b", "a#b", "a+b", "a*b", "a\0b", String(repeating: "n", count: 65)] {
            #expect(throws: AxolotyError.self) {
                try ZenohBindingSupport.validateNamespace(invalid)
            }
        }

        let commonKeyexprs = [
            "axoloty/1/common/*/*",
            "axoloty/1/common/*/*/*",
            "axoloty/1/common/DSC/*/*",
            "axoloty/1/common/**",
        ]
        let hostedSamples = [
            "axoloty/1/hosted/ADV:Identity/10000000-0000-4000-8000-000000000002",
            "axoloty/1/hosted/CHN:large/10000000-0000-4000-8000-000000000002",
            "axoloty/1/hosted/DSC/10000000-0000-4000-8000-000000000002/20000000-0000-4000-8000-000000000001",
            "axoloty/1/hosted/RSV/10000000-0000-4000-8000-000000000003/20000000-0000-4000-8000-000000000001",
        ]
        for keyexpr in commonKeyexprs {
            for sample in hostedSamples {
                #expect(!Self.zenohKeyMatches(filter: keyexpr, key: sample))
            }
        }
        #expect(Self.zenohKeyMatches(filter: "axoloty/1/common/DSC/*/*", key: "axoloty/1/common/DSC/10000000-0000-4000-8000-000000000001/20000000-0000-4000-8000-000000000001"))
        #expect(!Self.zenohKeyMatches(filter: "axoloty/1/common/DSC/*/*", key: "axoloty/1/common/CHN:telemetry/10000000-0000-4000-8000-000000000001"))
        #expect(Self.zenohKeyMatches(filter: "axoloty/1/common/**", key: "axoloty/1/common/CHN:telemetry/10000000-0000-4000-8000-000000000001"))

        let routeState = ZenohInboundRouteState(
            activeNamespace: "common",
            externalRoutes: [Array("external/common/sensor".utf8)],
            maximumProfileKeyLength: 256
        )
        #expect(ZenohBindingSupport.inboundFrame(
            routeBytes: Array("axoloty/1/hosted/CHN:large/10000000-0000-4000-8000-000000000002".utf8),
            payload: [0xA0],
            nowMS: 1,
            routeState: routeState
        ) == nil)
        #expect(ZenohBindingSupport.inboundFrame(
            routeBytes: Array("external/hosted/blob".utf8),
            payload: [0xA0],
            nowMS: 1,
            routeState: routeState
        ) == nil)
        #expect(ZenohBindingSupport.inboundFrame(
            routeBytes: Array("external/common/sensor".utf8),
            payload: [0xA0],
            nowMS: 1,
            routeState: routeState
        ) == .externalIo(route: "external/common/sensor", payload: [0xA0], nowMS: 1))
    }

    private static func zenohKeyMatches(filter: String, key: String) -> Bool {
        let f = filter.split(separator: "/", omittingEmptySubsequences: false)
        let k = key.split(separator: "/", omittingEmptySubsequences: false)
        if f.last == "**" {
            guard k.count >= f.count - 1 else { return false }
            return zip(f.dropLast(), k).allSatisfy { $0 == "*" || $0 == $1 }
        }
        guard f.count == k.count else { return false }
        return zip(f, k).allSatisfy { $0 == "*" || $0 == $1 }
    }

    @Test("ignores close failures during an intentional stop")
    func stopDoesNotReportCloseFailure() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)
        let recorder = FailureRecorder()
        await binding.setFailureHandler { recorder.append($0) }
        try await binding.start { _ in }
        session.closeResult = .transportError

        await binding.stop()

        #expect(recorder.snapshot().isEmpty)
    }

    @Test("forwards owned asynchronous transport failures")
    func failureForwarding() async throws {
        let binding = try makeBinding(session: RecordingZenohSession())
        let counters = RuntimeTransportDiagnostics()
        await binding.setDiagnostics(counters)
        let recorder = FailureRecorder()
        await binding.setFailureHandler { recorder.append($0) }
        try await binding.start { _ in }
        let failure = RuntimeTransportFailure(code: .brokerUnavailable, detail: "session lost")

        binding.reportFailure(failure)

        #expect(recorder.snapshot() == [failure])
        #expect(counters.snapshot().sessionFailures == 1)
        await binding.stop()
    }

    @Test("debounces router loss and emits one failure and one recovery per outage")
    func routerLossDebounceAndRecovery() async throws {
        let session = RecordingZenohSession()
        let now = NanosecondTestClock()
        let binding = try makeBinding(session: session, now: { now.value }, debounce: 1_000)
        let failures = FailureRecorder()
        let recoveries = RecoveryRecorder()
        await binding.setFailureHandler { failures.append($0) }
        await binding.setRecoveryHandler { recoveries.append() }
        try await binding.start { _ in }

        binding.drainReceiveQueues()
        now.advance(by: 10_000)
        binding.drainReceiveQueues()
        #expect(failures.snapshot().isEmpty)

        session.connectedRouters = 1
        binding.drainReceiveQueues()
        session.connectedRouters = 0
        binding.drainReceiveQueues()
        now.advance(by: 999)
        binding.drainReceiveQueues()
        #expect(failures.snapshot().isEmpty)

        now.advance(by: 1)
        binding.drainReceiveQueues()
        binding.drainReceiveQueues()
        #expect(failures.snapshot() == [RuntimeTransportFailure(
            code: .brokerUnavailable,
            detail: ZenohBinding.routerLossFailureDetail
        )])

        session.connectedRouters = 1
        binding.drainReceiveQueues()
        binding.drainReceiveQueues()
        #expect(recoveries.snapshot() == 1)
        #expect(failures.snapshot().count == 1)
        await binding.stop()
    }

    @Test("a poll that ends the receive loop does not report a recovery", arguments: [1, 2])
    func fatalPollHidesRecovery(failingSubscription: Int) async throws {
        let session = RecordingZenohSession()
        let now = NanosecondTestClock()
        let binding = try makeBinding(session: session, now: { now.value }, debounce: 1_000)
        let failures = FailureRecorder()
        let recoveries = RecoveryRecorder()
        await binding.setFailureHandler { failures.append($0) }
        await binding.setRecoveryHandler { recoveries.append() }
        func loseRouter() {
            session.connectedRouters = 0
            binding.drainReceiveQueues()
            now.advance(by: 1_000)
            binding.drainReceiveQueues()
        }
        try await binding.start { _ in }
        try await binding.activateProfileInterest(namespace: "node")
        session.connectedRouters = 1
        binding.drainReceiveQueues()
        loseRouter()
        #expect(failures.snapshot().count == 1)

        session.connectedRouters = 1
        session.enqueue(.result(.transportError), for: failingSubscription)
        #expect(!binding.drainReceiveQueues())
        #expect(failures.snapshot().count == 2)
        #expect(recoveries.snapshot() == 0)
        binding.drainReceiveQueues()
        #expect(recoveries.snapshot() == 0)

        // A new session starts without the state of the old one.
        await binding.stop()
        try await binding.start { _ in }
        try await binding.activateProfileInterest(namespace: "node")
        #expect(binding.drainReceiveQueues())
        #expect(recoveries.snapshot() == 0)
        loseRouter()
        session.connectedRouters = 1
        binding.drainReceiveQueues()
        #expect(failures.snapshot().count == 3)
        #expect(recoveries.snapshot() == 1)
        await binding.stop()
    }

    @Test("router presence query failures use the same debounced loss path")
    func routerPresenceQueryFailureIsDebounced() async throws {
        let session = RecordingZenohSession()
        let now = NanosecondTestClock()
        let binding = try makeBinding(session: session, now: { now.value }, debounce: 1_000)
        let failures = FailureRecorder()
        await binding.setFailureHandler { failures.append($0) }
        try await binding.start { _ in }
        session.connectedRouters = 1
        binding.drainReceiveQueues()

        session.connectedRouterQueryFailure = .transportError
        binding.drainReceiveQueues()
        now.advance(by: 999)
        binding.drainReceiveQueues()
        #expect(failures.snapshot().isEmpty)

        now.advance(by: 1)
        binding.drainReceiveQueues()
        #expect(failures.snapshot() == [RuntimeTransportFailure(
            code: .brokerUnavailable,
            detail: ZenohBinding.routerLossFailureDetail
        )])
        await binding.stop()
    }

    @Test("a router return inside the debounce window resets the loss timer")
    func routerPresenceFlapResetsDebounce() async throws {
        let session = RecordingZenohSession()
        let now = NanosecondTestClock()
        let binding = try makeBinding(session: session, now: { now.value }, debounce: 1_000)
        let failures = FailureRecorder()
        await binding.setFailureHandler { failures.append($0) }
        try await binding.start { _ in }
        session.connectedRouters = 1
        binding.drainReceiveQueues()

        session.connectedRouters = 0
        binding.drainReceiveQueues()
        now.advance(by: 999)
        binding.drainReceiveQueues()
        session.connectedRouters = 1
        binding.drainReceiveQueues()
        session.connectedRouters = 0
        binding.drainReceiveQueues()
        now.advance(by: 999)
        binding.drainReceiveQueues()
        #expect(failures.snapshot().isEmpty)

        now.advance(by: 1)
        binding.drainReceiveQueues()
        #expect(failures.snapshot().count == 1)
        await binding.stop()
    }

    @Test("an intentional stop during router absence does not report failure")
    func intentionalStopDuringRouterLossIsSilent() async throws {
        let session = RecordingZenohSession()
        let now = NanosecondTestClock()
        let binding = try makeBinding(session: session, now: { now.value }, debounce: 1_000)
        let failures = FailureRecorder()
        await binding.setFailureHandler { failures.append($0) }
        try await binding.start { _ in }
        session.connectedRouters = 1
        binding.drainReceiveQueues()
        session.connectedRouters = 0
        binding.drainReceiveQueues()
        now.advance(by: 1_000)

        await binding.stop()
        #expect(!binding.drainReceiveQueues())
        #expect(failures.snapshot().isEmpty)
    }

    @Test("maps façade capacity errors through the transport boundary")
    func capacityErrorMapping() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)
        try await binding.start { _ in }
        session.publishResult = .capacityExceeded

        do {
            try await binding.perform(.publish(RuntimeOutboundMessage(route: "key", payload: [])))
            Issue.record("expected Zenoh capacity failure")
        } catch {
            guard case let .runtime(code, _) = error else {
                Issue.record("expected runtime capacity error, got \(error)")
                return
            }
            #expect(code == .capacityExceeded)
        }

        await binding.stop()
    }

    @Test("maps invalid-argument, closed-session, and transport failures")
    func otherFacadeErrorMappings() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session)
        try await binding.start { _ in }

        for (result, expectedCode) in [
            (ZenohResult.notOpen, AxolotyError.RuntimeErrorCode.notStarted),
            (.transportError, .brokerUnavailable),
        ] {
            session.publishResult = result
            do {
                try await binding.perform(.publish(RuntimeOutboundMessage(route: "key", payload: [])))
                Issue.record("expected mapped failure for \(result)")
            } catch {
                guard case let .runtime(code, _) = error else {
                    Issue.record("expected runtime error for \(result), got \(error)")
                    continue
                }
                #expect(code == expectedCode)
            }
        }

        session.publishResult = .invalidArgument
        do {
            try await binding.perform(.publish(RuntimeOutboundMessage(route: "key", payload: [])))
            Issue.record("expected invalid-argument failure")
        } catch {
            guard case .invalidArgument = error else {
                Issue.record("expected invalid-argument error, got \(error)")
                return
            }
        }

        await binding.stop()
    }

    @Test("rejects transport effects before start with a runtime error")
    func rejectsEffectsBeforeStart() async throws {
        let binding = try makeBinding(session: RecordingZenohSession())

        await #expect(throws: AxolotyError.self) {
            try await binding.perform(.publish(RuntimeOutboundMessage(route: "key", payload: [])))
        }
    }

    @Test("maps typed binding configuration failures to AxolotyError")
    func mapsConfigurationFailures() {
        #expect(throws: AxolotyError.self) {
            _ = try ZenohBinding(connectEndpoints: ["invalid endpoint"])
        }
    }

    @Test("blocked session open on one binding does not stall publish, subscription changes, or receive drain on another")
    func blockedOpenDoesNotStallOtherBinding() async throws {
        let blockedSession = BlockingOpenZenohSession()
        let blockedBinding = try makeBinding(session: blockedSession)

        let activeSession = RecordingZenohSession()
        let activeBinding = try makeBinding(session: activeSession)
        let received = ConcurrentFrameRecorder()
        try await activeBinding.start { received.append($0) }
        try await activeBinding.activateProfileInterest(namespace: "node")
        let externalRoute = "legacy/source/value"
        try await activeBinding.perform(.externalRouteActivated(transition(externalRoute)))

        let inboundRoute = "axoloty/1/node/IOV/00000000-0000-4000-8000-000000000001"
        activeSession.enqueue(.frame(PollFrameSource(key: Array(inboundRoute.utf8), payload: [7, 8])), for: 1)

        let concurrentBinding = try makeBinding(session: RecordingZenohSession())

        let startTask = Task.detached {
            try await blockedBinding.start { _ in }
        }
        defer { blockedSession.releaseOpen() }

        #expect(await blockedSession.waitUntilOpenEntered())

        let completedBeforeOpenRelease = await Self.runWithinBound(seconds: 2) {
            try await activeBinding.perform(.publish(RuntimeOutboundMessage(
                route: "axoloty/1/node/ADV/source",
                payload: [1, 2, 3]
            )))
            let drained = activeBinding.drainReceiveQueues()
            try await activeBinding.perform(.externalRouteDeactivated(transition(externalRoute)))
            try await activeBinding.perform(.externalRouteActivated(transition("legacy/other/value")))
            try await activeBinding.deactivateProfileInterest(namespace: "node")
            try await activeBinding.activateProfileInterest(namespace: "node")

            try await concurrentBinding.start { _ in }
            try await concurrentBinding.perform(.publish(RuntimeOutboundMessage(
                route: "axoloty/1/node/ADV/concurrent",
                payload: [4, 5]
            )))
            _ = concurrentBinding.drainReceiveQueues()
            await concurrentBinding.stop()
            return drained
        }

        #expect(completedBeforeOpenRelease == true)
        #expect(received.snapshot() == [.profile(route: inboundRoute, payload: [7, 8], nowMS: 0)])

        blockedSession.releaseOpen()
        try await startTask.value
        await blockedBinding.stop()
        await activeBinding.stop()
    }

    @Test("concurrent start, stop, and reconnect on a single binding stay consistent")
    func concurrentStartStopAndReconnectOnSingleBinding() async throws {
        let session = RecordingZenohSession()
        let binding = try makeBinding(session: session, receivePumpIntervalNanoseconds: 1_000_000)
        let counters = RuntimeTransportDiagnostics()
        await binding.setDiagnostics(counters)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                group.addTask {
                    for iteration in 0..<5 {
                        if (index + iteration).isMultiple(of: 2) {
                            try? await binding.start { _ in }
                            try? await binding.perform(.publish(RuntimeOutboundMessage(
                                route: "axoloty/1/node/ADV/source",
                                payload: [UInt8(index), UInt8(iteration)]
                            )))
                            _ = binding.drainReceiveQueues()
                        } else {
                            await binding.stop()
                        }
                    }
                }
            }
            try await group.waitForAll()
        }

        await binding.stop()
        try await binding.start { _ in }
        try await binding.perform(.publish(RuntimeOutboundMessage(
            route: "axoloty/1/node/ADV/final",
            payload: [9]
        )))
        await binding.stop()

        let snapshot = counters.snapshot()
        #expect(snapshot.sessionOpens >= 1)
        #expect(snapshot.publishedFrames >= 1)
    }

    @Test("declares its payload capacity and rejects mismatches before startup")
    func rejectsPayloadCapacityMismatchesBeforeStartup() async throws {
        let session = RecordingZenohSession()
        let defaultBinding = try makeBinding(session: session)
        #expect(defaultBinding.maximumPayloadBytes == 2_048)

        let hostedLimits = try RuntimeHostedLimits(maximumPayloadBytes: 2_049)
        let hostedCapacities = RuntimeCapacities(hosted: hostedLimits, base: try RuntimeCapacities())
        let hostedRuntime = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: .zero, namespace: "hosted", capacities: hostedCapacities).finish(),
            transport: defaultBinding
        )
        await #expect(throws: AxolotyError.self) { try await hostedRuntime.start() }
        #expect(session.operations.isEmpty)
        await hostedRuntime.close()

        let narrowSession = RecordingZenohSession()
        let narrowBinding = try makeBinding(
            configuration: try ZenohBindingConfiguration(receivePayloadCapacity: 2_047),
            session: narrowSession
        )
        #expect(narrowBinding.maximumPayloadBytes == 2_047)
        let commonRuntime = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: .zero, namespace: "common").finish(),
            transport: narrowBinding
        )
        await #expect(throws: AxolotyError.self) { try await commonRuntime.start() }
        #expect(narrowSession.operations.isEmpty)
        await commonRuntime.close()

        let matchedSession = RecordingZenohSession()
        let eightMiB = 8 * 1024 * 1024
        let matchedBinding = try makeBinding(
            configuration: try ZenohBindingConfiguration(maximumPayloadBytes: eightMiB),
            session: matchedSession
        )
        #expect(matchedBinding.maximumPayloadBytes == eightMiB)
        let matchedCapacities = RuntimeCapacities(
            hosted: try RuntimeHostedLimits(maximumPayloadBytes: eightMiB),
            base: try RuntimeCapacities()
        )
        let matchedRuntime = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: .zero, namespace: "hosted", capacities: matchedCapacities).finish(),
            transport: matchedBinding
        )
        try await matchedRuntime.start()
        #expect(matchedSession.lastOpenedMaximumPayloadBytes == eightMiB)
        await matchedRuntime.close()

        let referenceConfig = try ZenohBindingConfiguration.qualificationReference()
        #expect(referenceConfig.maximumPayloadBytes == 64 * 1024 * 1024)
        #expect(referenceConfig.receivePayloadCapacity == 64 * 1024 * 1024)
    }

    @Test("two real façade peer bindings open, publish, and close concurrently")
    func concurrentFacadeBindingsOpenPublishAndClose() async throws {
        let firstConfig = try ZenohBindingConfiguration(mode: .peer, multicastScoutingEnabled: false)
        let secondConfig = try ZenohBindingConfiguration(mode: .peer, multicastScoutingEnabled: false)
        let first = ZenohBinding(configuration: firstConfig)
        let second = ZenohBinding(configuration: secondConfig)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for (binding, namespace) in [(first, "peer-a"), (second, "peer-b")] {
                group.addTask {
                    try await binding.start { _ in }
                    try await binding.activateProfileInterest(namespace: namespace)
                    try await binding.perform(.publish(RuntimeOutboundMessage(
                        route: "axoloty/1/\(namespace)/ADV/source",
                        payload: [1, 2, 3]
                    )))
                    _ = binding.drainReceiveQueues()
                    try await binding.deactivateProfileInterest(namespace: namespace)
                    await binding.stop()
                }
            }
            try await group.waitForAll()
        }
    }

    private static func runWithinBound(
        seconds: Int,
        operation: @escaping @Sendable () async throws -> Bool
    ) async -> Bool {
        let state = BoundCompletionState()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            let result = (try? await operation()) ?? false
            state.complete(result)
            done.signal()
        }
        guard await done.signalled(within: .seconds(seconds)) else { return false }
        return state.value
    }

    private func makeBinding(
        configuration: ZenohBindingConfiguration? = nil,
        session: any ZenohBindingSession,
        clock: @escaping @Sendable () -> UInt32 = { 0 },
        receivePumpIntervalNanoseconds: UInt64 = 60_000_000_000,
        now: @escaping @Sendable () -> UInt64 = { 0 },
        debounce: UInt64 = ZenohBinding.routerLossDebounceNanoseconds
    ) throws -> ZenohBinding {
        let resolved: ZenohBindingConfiguration
        if let configuration {
            resolved = configuration
        } else {
            resolved = try ZenohBindingConfiguration()
        }
        return ZenohBinding(
            configuration: resolved,
            session: session,
            clock: clock,
            receivePumpIntervalNanoseconds: receivePumpIntervalNanoseconds,
            monotonicNowNanoseconds: now,
            routerLossDebounceNanoseconds: debounce
        )
    }

    private func transition(_ route: String) throws(ProtocolError) -> OwnedExternalRouteTransition {
        try OwnedExternalRouteTransition(sourceID: .zero, actorID: .zero, route: Array(route.utf8))
    }

    private func classify(_ route: String, with binding: ZenohBinding) -> ProtocolRouteClassification {
        let bytes = Array(route.utf8)
        return bytes.withUnsafeBufferPointer { buffer in
            binding.classifyRoute(ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
        }
    }
}

final class RecordingZenohSession: ZenohBindingSession, @unchecked Sendable {
    enum Operation: Equatable {
        case open([UInt8], mode: ZenohBindingMode, multicastScoutingEnabled: Bool)
        case close
        case publish([UInt8], [UInt8])
        case subscribe([UInt8], id: Int)
        case unsubscribe(Int)
        case declareLiveliness(String)
        case watchLiveliness(String)
    }

    private let lock = NSLock()
    private var _operations: [Operation] = []
    private var _livelinessPolls: [ZenohLivelinessPollResult] = []
    private var nextID = 0
    private var queuedPolls: [Int: [PollEntry]] = [:]
    private var _pollCount = 0
    private var _lastConfiguration: ZenohBindingConfiguration?
    private var _mutateQueuedBytesAfterPoll = false
    private var _closeResult: ZenohResult = .success
    private var _publishResult: ZenohResult = .success
    private var _openResult: ZenohResult = .success
    private var _links: ZenohLinkStatus?
    private var _unsubscribeResult: ZenohResult = .success
    private var _subscribeFailureOnAttempt: Int?
    private var _connectedRouters: UInt32 = 0
    private var _lostRouters: UInt32 = 0
    private var _connectedRouterQueryFailure: ZenohResult?
    private var _pollFailureOnRouterReturn: ZenohResult?
    private var _nextPollFailure: ZenohResult?
    private var publicationGate: PublicationGate?

    /// Holds the next publication, like a router that does not read.
    final class PublicationGate: @unchecked Sendable {
        fileprivate let entered = DispatchSemaphore(value: 0)
        fileprivate let released = DispatchSemaphore(value: 0)

        func waitUntilEntered() async -> Bool { await entered.signalled(within: .seconds(10)) }
        func release() { released.signal() }
    }

    func holdNextPublication() -> PublicationGate {
        let gate = PublicationGate()
        lock.withLock { publicationGate = gate }
        return gate
    }

    var operations: [Operation] { lock.withLock { _operations } }
    var pollCount: Int { lock.withLock { _pollCount } }
    var lastConfiguration: ZenohBindingConfiguration? { lock.withLock { _lastConfiguration } }
    var lastOpenedMaximumPayloadBytes: Int? { lastConfiguration?.maximumPayloadBytes }
    var mutateQueuedBytesAfterPoll: Bool {
        get { lock.withLock { _mutateQueuedBytesAfterPoll } }
        set { lock.withLock { _mutateQueuedBytesAfterPoll = newValue } }
    }
    var closeResult: ZenohResult {
        get { lock.withLock { _closeResult } }
        set { lock.withLock { _closeResult = newValue } }
    }
    var publishResult: ZenohResult {
        get { lock.withLock { _publishResult } }
        set { lock.withLock { _publishResult = newValue } }
    }
    var openResult: ZenohResult {
        get { lock.withLock { _openResult } }
        set { lock.withLock { _openResult = newValue } }
    }
    /// `nil` leaves the links unknown, so the binding does not act on them.
    var links: ZenohLinkStatus? {
        get { lock.withLock { _links } }
        set { lock.withLock { _links = newValue } }
    }
    func linkStatus() -> ZenohLinkStatus? { links }
    /// The results of the next polls. Later ones find nothing.
    var livelinessPolls: [ZenohLivelinessPollResult] {
        get { lock.withLock { _livelinessPolls } }
        set { lock.withLock { _livelinessPolls = newValue } }
    }
    func declareLiveliness(key: [UInt8]) -> ZenohResult {
        lock.withLock { _operations.append(.declareLiveliness(String(decoding: key, as: UTF8.self))) }
        return .success
    }
    func watchLiveliness(key: [UInt8]) -> ZenohResult {
        lock.withLock { _operations.append(.watchLiveliness(String(decoding: key, as: UTF8.self))) }
        return .success
    }
    func pollLiveliness() -> ZenohLivelinessPollResult {
        lock.withLock { _livelinessPolls.isEmpty ? .result(.queueEmpty) : _livelinessPolls.removeFirst() }
    }
    var unsubscribeResult: ZenohResult {
        get { lock.withLock { _unsubscribeResult } }
        set { lock.withLock { _unsubscribeResult = newValue } }
    }
    var subscribeFailureOnAttempt: Int? {
        get { lock.withLock { _subscribeFailureOnAttempt } }
        set { lock.withLock { _subscribeFailureOnAttempt = newValue } }
    }
    var connectedRouters: UInt32 {
        get { lock.withLock { _connectedRouters } }
        set { lock.withLock { _connectedRouters = newValue } }
    }
    var connectedRouterQueryFailure: ZenohResult? {
        get { lock.withLock { _connectedRouterQueryFailure } }
        set { lock.withLock { _connectedRouterQueryFailure = newValue } }
    }
    /// Fails the first poll after the router count is above zero again. The
    /// binding reads the count and polls in one step, so both events meet there.
    var pollFailureOnRouterReturn: ZenohResult? {
        get { lock.withLock { _pollFailureOnRouterReturn } }
        set { lock.withLock { _pollFailureOnRouterReturn = newValue } }
    }

    enum PollEntry {
        case frame(PollFrameSource)
        case result(ZenohResult)
    }

    func open(configuration: ZenohBindingConfiguration) -> ZenohResult {
        lock.withLock {
            _lastConfiguration = configuration
            _operations.append(.open(
                Array((configuration.connectEndpoints.first ?? "").utf8), mode: configuration.mode,
                multicastScoutingEnabled: configuration.multicastScoutingEnabled
            ))
            return _openResult
        }
    }

    func close() -> ZenohResult {
        lock.withLock {
            _operations.append(.close)
            return _closeResult
        }
    }

    func publish(route: [UInt8], payload: [UInt8]) -> ZenohResult {
        let gate = lock.withLock { () -> PublicationGate? in
            defer { publicationGate = nil }
            return publicationGate
        }
        if let gate {
            gate.entered.signal()
            _ = gate.released.wait(timeout: .now() + .seconds(10))
        }
        return lock.withLock {
            _operations.append(.publish(route, payload))
            return _publishResult
        }
    }

    func subscribe(route: [UInt8]) throws(AxolotyError) -> Int {
        lock.lock()
        defer { lock.unlock() }
        nextID += 1
        _operations.append(.subscribe(route, id: nextID))
        if nextID == _subscribeFailureOnAttempt {
            throw AxolotyError.runtime(code: .subscriptionFailed, reason: "injected subscribe failure")
        }
        return nextID
    }

    func unsubscribe(_ subscription: Int) -> ZenohResult {
        lock.withLock {
            _operations.append(.unsubscribe(subscription))
            return _unsubscribeResult
        }
    }

    /// Reads recorded operations under the session's lock.
    func withOperations<Result>(_ body: ([Operation]) -> Result) -> Result {
        lock.withLock { body(_operations) }
    }

    func enqueue(_ entry: PollEntry, for subscription: Int) {
        lock.withLock {
            queuedPolls[subscription, default: []].append(entry)
        }
    }

    func enqueuePublication(route: String, payload: [UInt8]) {
        lock.withLock {
            let key = Array(route.utf8)
            for operation in _operations {
                guard case let .subscribe(filterBytes, id) = operation else { continue }
                let filter = String(decoding: filterBytes, as: UTF8.self)
                guard Self.matches(filter: filter, route: route) else { continue }
                queuedPolls[id, default: []].append(.frame(PollFrameSource(key: key, payload: payload)))
            }
        }
    }

    private static func matches(filter: String, route: String) -> Bool {
        let filterLevels = filter.split(separator: "/")
        let routeLevels = route.split(separator: "/")
        guard filterLevels.count == routeLevels.count else { return false }
        return zip(filterLevels, routeLevels).allSatisfy { filter, route in
            filter == "*" || filter == route
        }
    }

    func poll(_ subscription: Int, into storage: inout ZenohFrameStorage) -> ZenohPollResult {
        lock.withLock {
            _pollCount += 1
            if let failure = _nextPollFailure {
                _nextPollFailure = nil
                return .result(failure)
            }
            guard var entries = queuedPolls[subscription], !entries.isEmpty else { return .result(.queueEmpty) }
            let entry = entries.removeFirst()
            queuedPolls[subscription] = entries
            switch entry {
            case let .frame(source):
                let key = source.key
                let payload = source.payload
                storage.storeMockFrame(key: key, payload: payload)
                if _mutateQueuedBytesAfterPoll {
                    source.key = Array(repeating: 0, count: key.count)
                    source.payload = Array(repeating: 0, count: payload.count)
                }
                return .frame(ZenohFrame(keyLength: key.count, payloadLength: payload.count))
            case let .result(result):
                return .result(result)
            }
        }
    }

    var lostRouters: UInt32 {
        get { lock.withLock { _lostRouters } }
        set { lock.withLock { _lostRouters = newValue } }
    }

    func lostRouterCount() -> UInt32 { lostRouters }

    func connectedRouterCount() -> ZenohRouterCountResult {
        lock.withLock {
            if let _connectedRouterQueryFailure { return .failure(_connectedRouterQueryFailure) }
            if _connectedRouters > 0, let failure = _pollFailureOnRouterReturn {
                _pollFailureOnRouterReturn = nil
                _nextPollFailure = failure
            }
            return .count(_connectedRouters)
        }
    }
}

private struct ZenohContractFixture: RuntimeTransportContractFixture, @unchecked Sendable {
    let binding: ZenohBinding
    let session: RecordingZenohSession

    var transport: any AxolotyRuntimeTransport { binding }

    func start(receive: @escaping @Sendable (RuntimeInboundFrame) -> Void) async throws {
        try await binding.start(receive: receive)
    }

    func profileSubscriptions() async -> [String] {
        session.operations.compactMap { operation in
            guard case let .subscribe(route, _) = operation else { return nil }
            let value = String(decoding: route, as: UTF8.self)
            return value.hasPrefix("axoloty/1/contract-node/") ? value : nil
        }
    }

    func profileUnsubscriptions() async -> [String] {
        let routesByID = Dictionary(uniqueKeysWithValues: session.operations.compactMap { operation -> (Int, String)? in
            guard case let .subscribe(route, id) = operation else { return nil }
            return (id, String(decoding: route, as: UTF8.self))
        })
        return session.operations.compactMap { operation in
            guard case let .unsubscribe(id) = operation else { return nil }
            let route = routesByID[id]
            return route?.hasPrefix("axoloty/1/contract-node/") == true ? route : nil
        }
    }

    func externalSubscriptions() async -> [String] {
        session.operations.compactMap { operation in
            guard case let .subscribe(route, _) = operation else { return nil }
            let value = String(decoding: route, as: UTF8.self)
            return value == "contract/external/value" ? value : nil
        }
    }

    func externalUnsubscriptions() async -> [String] {
        let routesByID = Dictionary(uniqueKeysWithValues: session.operations.compactMap { operation -> (Int, String)? in
            guard case let .subscribe(route, id) = operation else { return nil }
            return (id, String(decoding: route, as: UTF8.self))
        })
        return session.operations.compactMap { operation in
            guard case let .unsubscribe(id) = operation,
                  routesByID[id] == "contract/external/value" else { return nil }
            return "contract/external/value"
        }
    }

    func publications() async -> [RuntimeOutboundMessage] {
        session.operations.compactMap { operation in
            guard case let .publish(route, payload) = operation else { return nil }
            return try? RuntimeOutboundMessage(route: String(decoding: route, as: UTF8.self), payload: payload)
        }
    }

    func inject(route: String, payload: inout [UInt8]) async {
        guard let subscriptionID = session.operations.compactMap({ operation -> Int? in
            guard case let .subscribe(bytes, id) = operation,
                  String(decoding: bytes, as: UTF8.self) == route ||
                  (route.hasPrefix("axoloty/1/contract-node/") && String(decoding: bytes, as: UTF8.self).hasPrefix("axoloty/1/contract-node/")) else {
                return nil
            }
            return id
        }).first else { return }
        session.enqueue(.frame(PollFrameSource(key: Array(route.utf8), payload: payload)), for: subscriptionID)
        session.mutateQueuedBytesAfterPoll = true
        payload = Array(repeating: 0, count: payload.count)
    }

    func drainInbound() async { binding.drainReceiveQueues() }

    func reportFailure() async {
        binding.reportFailure(RuntimeTransportFailure(code: .brokerUnavailable, detail: "contract failure"))
    }

    func startCount() async -> Int {
        session.operations.filter { if case .open = $0 { return true }; return false }.count
    }
}

final class PollFrameSource {
    var key: [UInt8]
    var payload: [UInt8]

    init(key: [UInt8], payload: [UInt8]) {
        self.key = key
        self.payload = payload
    }
}

final class FailureRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var failures: [RuntimeTransportFailure] = []

    func append(_ failure: RuntimeTransportFailure) {
        lock.withLock { failures.append(failure) }
    }

    func snapshot() -> [RuntimeTransportFailure] {
        lock.withLock { failures }
    }
}

final class RecoveryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func append() { lock.withLock { count += 1 } }
    func snapshot() -> Int { lock.withLock { count } }
}

final class NanosecondTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt64 = 0

    var value: UInt64 { lock.withLock { current } }
    func advance(by amount: UInt64) { lock.withLock { current &+= amount } }
}

private final class BlockingOpenZenohSession: ZenohBindingSession, @unchecked Sendable {
    private let openEntered = DispatchSemaphore(value: 0)
    private let openRelease = DispatchSemaphore(value: 0)

    func waitUntilOpenEntered(timeout: DispatchTimeInterval = .seconds(5)) async -> Bool {
        await openEntered.signalled(within: timeout)
    }

    func releaseOpen() {
        openRelease.signal()
    }

    func open(configuration _: ZenohBindingConfiguration) -> ZenohResult {
        openEntered.signal()
        _ = openRelease.wait(timeout: .now() + .seconds(10))
        return .success
    }

    func close() -> ZenohResult { .success }
    func publish(route: [UInt8], payload: [UInt8]) -> ZenohResult { .success }
    func subscribe(route: [UInt8]) throws(AxolotyError) -> Int { 1 }
    func unsubscribe(_ subscription: Int) -> ZenohResult { .success }
    func poll(_ subscription: Int, into storage: inout ZenohFrameStorage) -> ZenohPollResult { .result(.queueEmpty) }
    func connectedRouterCount() -> ZenohRouterCountResult { .count(0) }
}

private final class ConcurrentFrameRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [RuntimeInboundFrame] = []

    func append(_ frame: RuntimeInboundFrame) {
        lock.withLock { frames.append(frame) }
    }

    func snapshot() -> [RuntimeInboundFrame] {
        lock.withLock { frames }
    }
}

private final class BoundCompletionState: @unchecked Sendable {
    private let lock = NSLock()
    private var result = false

    var value: Bool { lock.withLock { result } }

    func complete(_ value: Bool) {
        lock.withLock { result = value }
    }
}
#endif
