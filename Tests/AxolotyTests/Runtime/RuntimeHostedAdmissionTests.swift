// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyTestSupport
import AxolotyWire
import Testing

extension AxolotyRuntimeTests {
    @Test("A binding without a hosted capacity cannot start above the common limit")
    func hostedUndeclaredBinding() async {
        do {
            let builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: runtimeRetentionTrial())
            let transport = RestartingBrokerTransport(failedReconnects: 0)
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            defer { await runtime.close() }
            await #expect(throws: AxolotyError.self) { try await runtime.start() }
            #expect(await transport.startAttempts() == 0)
        } catch { Issue.record(error) }
    }

    @Test("An explicit transport ceiling also applies when the runtime uses common limits")
    func hostedNarrowAdapter() async {
        do {
            let definition = try RuntimeBuilder(sourceID: .zero, namespace: "test").finish()
            let small = TestTransport(maximumPayloadBytes: 2_047)
            let runtime = AxolotyRuntime(definition: definition, transport: small)
            defer { await runtime.close() }
            await #expect(throws: AxolotyError.self) { try await runtime.start() }
            #expect(await small.startCount() == 0)
        } catch { Issue.record(error) }
    }
}

extension AxolotyRuntimeTests {
    @Test("Hosted opt-in preserves base limits and rejects undersized adapters before startup")
    func hostedBindingCapacity() async {
        do {
            let base = try RuntimeCapacities(ingress: 3, dispatch: 2, protocolMaximumTopicBytes: 100)
            let limits = try RuntimeHostedLimits(maximumPayloadBytes: 2_049)
            let capacities = RuntimeCapacities(hosted: limits, base: base)
            #expect(base.hosted == nil)
            #expect(base.protocolMaximumPayloadBytes == 2_048)
            #expect(capacities.ingress == 3)
            #expect(capacities.dispatch == 2)
            #expect(capacities.protocolMaximumTopicBytes == 100)
            #expect(capacities.protocolMaximumPayloadBytes == 2_049)
            #expect(capacities.hosted?.maximumRetainedFrames == 320)
            #expect(capacities.hosted?.maximumRetainedBytes == 134_217_728)
            let builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: capacities)
            let small = TestTransport(maximumPayloadBytes: 2_048)
            let rejected = AxolotyRuntime(definition: try builder.finish(), transport: small)
            defer { await rejected.close() }
            await #expect(throws: AxolotyError.self) { try await rejected.start() }
            #expect(await small.startCount() == 0)
            let transport = TestTransport(maximumPayloadBytes: 2_049)
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await runtime.start()
            defer { await runtime.close() }
            let prefix = #"{"privateData":{"text":""#
            let suffix = #""}}"#
            let padding = 2_049 - prefix.utf8.count - suffix.utf8.count
            let payload = Array((prefix + String(repeating: "x", count: padding) + suffix).utf8)
            try #require(payload.count == 2_049)
            let receipt = await runtime.publish(.channel(identifier: "probe", payload: payload))
            try #require(receipt == .accepted)
            try await waitUntil("hosted transport delivery") { await transport.lastSent()?.payload == payload }
            #expect(await runtime.diagnosticsSnapshot().outboundRetention?.peakBytes == 2_049)
            #expect(await runtime.diagnosticsSnapshot().ingressRetention?.frames == 0)
        } catch { Issue.record(error) }
    }

    @Test("Hosted budgets require a positive bounded count and space for one full frame")
    func hostedPolicyBounds() {
        for count in [0, 321, Int.max] {
            #expect(throws: AxolotyError.self) {
                try RuntimeHostedLimits(maximumPayloadBytes: 2_049, maximumRetainedFrames: count)
            }
        }
        for bytes in [2_048, 134_217_729, Int.max] {
            #expect(throws: AxolotyError.self) {
                try RuntimeHostedLimits(maximumPayloadBytes: 2_049, maximumRetainedFrames: 64, maximumRetainedBytes: bytes)
            }
        }
        let increment = 8 * 1024 * 1024
        #expect((try? RuntimeHostedLimits(maximumPayloadBytes: increment))?.maximumPayloadBytes == increment)
        for size in [0, increment + 1, 67_108_864, 67_108_865, Int.max] {
            #expect(throws: AxolotyError.self) { try RuntimeHostedLimits(maximumPayloadBytes: size) }
        }
    }
}

extension AxolotyRuntimeTests {
    @Test("Hosted handler responses reserve once before handoff", arguments: [0, 1])
    func hostedHandlerDelivery(excess: Int) async {
        let transport = TestTransport()
        do {
            let policy = try RuntimeHostedLimits(maximumPayloadBytes: 4_096, maximumRetainedFrames: 1)
            var builder = try RuntimeBuilder(
                sourceID: .zero, namespace: "test", capacities: RuntimeCapacities(hosted: policy, base: RuntimeCapacities())
            )
            let prefix = #"{"result":""#
            let suffix = #""}"#
            let padding = 4_096 + excess - prefix.utf8.count - suffix.utf8.count
            let reply = Array((prefix + String(repeating: "x", count: padding) + suffix).utf8)
            _ = try builder.respond(to: .call(operation: "device.read")) { _ in .response(reply) }
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await runtime.start()
            defer {
                await transport.releasePublication()
                await runtime.close()
            }
            await transport.blockNextPublication()
            await transport.deliver(.profile(
                route: "coaty/3/test/CLL:device.read/00000000-0000-4000-8000-000000000812/00000000-0000-4000-8000-000000000811",
                payload: Array("{}".utf8), nowMS: 1
            ))
            if excess == 0 {
                try await waitUntil("handler send") { await transport.waitingForPublication() }
                #expect(await runtime.diagnosticsSnapshot().outboundRetention?.bytes == reply.count)
                #expect(await transport.lastSent()?.payload == reply)
                await transport.releasePublication()
            } else {
                try await waitUntil("oversized handler result") {
                    await runtime.diagnosticsSnapshot().outboundRetention?.sizeRejections == 1
                }
                #expect(await transport.sentCount() == 0)
            }
            try await waitUntil("release both directions") {
                let snapshot = await runtime.diagnosticsSnapshot()
                return snapshot.ingressRetention?.frames == 0 && snapshot.outboundRetention?.frames == 0
            }
            #expect(await runtime.diagnosticsSnapshot().outboundRetention?.peakFrames == 1 - excess)
            #expect(await runtime.diagnosticsSnapshot().dispatchSaturation == 0)
        } catch { Issue.record(error) }
    }

    @Test("Hosted overflow releases discarded event payloads", arguments: [
        RuntimeBufferingPolicy.dropNewest(capacity: 1), .fail(capacity: 1), .failAfterDrop(capacity: 1)
    ])
    func hostedStreamOverflow(policy: RuntimeBufferingPolicy) async {
        do {
            var builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: runtimeRetentionTrial(frames: 2))
            let stream = try builder.events(matching: .family(.channel), buffering: policy)
            let transport = TestTransport()
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await runtime.start()
            defer { await runtime.close() }
            let first = Array(#"{"privateData":{}}"#.utf8)
            let second = Array(#"{"privateData":{"second":true}}"#.utf8)
            for bytes in [first, second] {
                await transport.deliver(.profile(route: retentionRoute, payload: bytes, nowMS: 1))
            }
            try await waitUntil("event queue overflow") { await runtime.diagnosticsSnapshot().dispatchSaturation == 1 }
            if case .dropNewest = policy {
                var iterator = stream.makeAsyncIterator()
                let value = try await nextValue(&iterator)
                #expect(value.value == first)
                #expect(await runtime.state() == .running)
            } else {
                try await waitUntil("strict overflow teardown") { await runtime.state() != .running }
                await runtime.close()
                withExtendedLifetime(stream) {}
            }
            try await waitUntil("discarded frames released") { await runtime.diagnosticsSnapshot().ingressRetention?.frames == 0 }
        } catch { Issue.record(error) }
    }
}
