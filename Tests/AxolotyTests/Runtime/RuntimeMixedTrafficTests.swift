// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
@testable import Axoloty
import AxolotyProtocol
import AxolotyTestSupport
@_spi(AxolotyRuntimeAdapter) import AxolotyWire
import Foundation

private func mixedTrafficCapacities(limit: Int) throws(AxolotyError) -> RuntimeCapacities {
    if limit == RuntimeHostedLimits.reference {
        do {
            return RuntimeCapacities(hosted: .qualificationReference, base: try RuntimeCapacities())
        } catch { throw .caught(error) }
    }
    return try runtimeRetentionTrial(limit: limit)
}

extension AxolotyRuntimeTests {
    @Test("Mixed hosted traffic at the 8 MiB increment")
    func retentionIntermediateFrames() async {
        await exerciseMixedFrames(limit: 8 * 1024 * 1024, rounds: 4)
    }

    @Test("Mixed hosted traffic at the 64 MiB reference")
    func retentionReferenceFrames() async {
        await exerciseMixedFrames(limit: RuntimeHostedLimits.reference, rounds: 2)
    }

    private func exerciseMixedFrames(limit: Int, rounds: Int) async {
        for profile in WireProfile.allCases {
            do {
                var builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: mixedTrafficCapacities(limit: limit))
                let inbound = try builder.events(matching: .channel(identifier: "probe"))
                var iterator = inbound.makeAsyncIterator()
                let transport = TestTransport(wireProfile: profile)
                let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
                try await runtime.start()
                let route = profile == .coaty3JSON ? retentionRoute
                    : "axoloty/1/test/CHN:probe/00000000-0000-4000-8000-000000000001"
                let empty: [UInt8] = profile == .coaty3JSON ? Array("{}".utf8) : [0xA0]
                let response: [UInt8] = profile == .coaty3JSON
                    ? Array(#"{"result":1}"#.utf8) : [0xA1, 0x66] + Array("result".utf8) + [1]
                reportMemory(profile, size: limit, phase: "start")
                let start = ContinuousClock.now
                let encoded = try channelFrame(profile, count: limit)
                #expect(encoded.count == limit)
                let encoding = start.duration(to: .now)
                do {
                    let over = try channelFrame(profile, count: limit + 1)
                    #expect(await runtime.publish(.channel(identifier: "outbound", payload: over)) == .rejected(.capacityExceeded))
                    #expect(await runtime.receive(.profile(route: route, payload: over, nowMS: 0)) == .rejected(.capacityExceeded))
                }
                var slowestControl = Duration.zero
                for round in 0..<rounds {
                    // A canceled correlation cannot safely identify later work.
                    let correlation = try #require(UUID16(parsing: "00000000-0000-4000-8000-00000000004\(round)"))
                    await transport.blockNextPublication()
                    #expect(await runtime.publish(.channel(identifier: "outbound", payload: encoded)) == .accepted)
                    try await waitUntil("large transport handoff") { await transport.waitingForPublication() }
                    let controlStart = ContinuousClock.now
                    await transport.deliver(.profile(route: route, payload: encoded, nowMS: 1))
                    #expect(await runtime.request(.discover(correlationID: correlation, payload: empty, timeoutMS: nil)) == .accepted)
                    #expect(await runtime.cancel(correlationID: correlation))
                    #expect(await runtime.respond(.returnEvent(correlationID: correlation, payload: response)) == .accepted)
                    slowestControl = max(slowestControl, controlStart.duration(to: .now))
                    let received = try await nextValue(&iterator, timeout: .seconds(60))
                    #expect(received.context.provenance == .transport)
                    #expect(received.value.count == limit)
                    let held = await runtime.diagnosticsSnapshot()
                    #expect(held.outboundRetention?.frames == 3)
                    #expect(held.outboundRetention?.bytes == limit + empty.count + response.count)
                    #expect(held.pendingRequests == 0)
                    if limit == RuntimeHostedLimits.reference {
                        let tooMuch = await runtime.publish(.channel(identifier: "pressure", payload: encoded))
                        #expect(tooMuch == .rejected(.capacityExceeded))
                        #expect(await runtime.diagnosticsSnapshot().outboundRetention?.bytes == held.outboundRetention?.bytes)
                    }
                    await transport.releasePublication()
                    try await waitUntil("mixed traffic drains", timeout: .seconds(60)) {
                        let usage = await runtime.diagnosticsSnapshot()
                        return usage.ingressRetention?.frames == 0 && usage.outboundRetention?.frames == 0
                    }
                    let lengths = await transport.takePublicationSizes()
                    #expect(lengths == [limit, empty.count, response.count])
                    if round == 0 {
                        reportMemory(profile, size: limit, phase: "first")
                        await runtime.reconnect()
                        #expect(await runtime.state() == .running)
                    }
                }
                let usage = await runtime.diagnosticsSnapshot()
                #expect(usage.ingressRetention?.peakBytes == limit)
                #expect(usage.outboundRetention?.peakBytes == limit + empty.count + response.count)
                #expect(usage.ingressSaturation == 0)
                #expect(usage.malformedFrames == 0)
                await transport.blockNextPublication()
                #expect(await runtime.publish(.channel(identifier: "shutdown", payload: encoded)) == .accepted)
                try await waitUntil("shutdown handoff") { await transport.waitingForPublication() }
                let shutdown = Task { await runtime.close() }
                do {
                    try await waitUntil("shutdown to join pending send") { await runtime.state() == .stopping }
                    #expect(await runtime.diagnosticsSnapshot().outboundRetention?.bytes == limit)
                } catch { Issue.record(error) }
                await transport.releasePublication()
                await shutdown.value
                #expect(await runtime.diagnosticsSnapshot().outboundRetention?.bytes == 0)
                #expect(await runtime.diagnosticsSnapshot().ingressRetention?.bytes == 0)
                reportMemory(profile, size: limit, phase: "closed")
                print("mixed \(profile) size=\(limit) rounds=\(rounds) encode=\(encoding) maxControl=\(slowestControl) elapsed=\(start.duration(to: .now))")
            } catch { Issue.record(error) }
        }
    }
}

private func channelFrame(_ profile: WireProfile, count: Int) throws(AxolotyError) -> [UInt8] {
    let codec = WireCodec(profile: profile, maximumPayloadBytes: count)
    let prefix: [UInt8]
    let suffix: [UInt8]
    if profile == .coaty3JSON {
        prefix = Array(#"{"blob":""#.utf8)
        suffix = Array(#""}"#.utf8)
    } else {
        // map(1), "blob", bstr(32-bit length). The enclosing one-field
        // "privateData" map occupies thirteen additional bytes.
        let content = count - 13 - 11
        prefix = [0xA1, 0x64] + Array("blob".utf8) + [0x5A] +
            [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: content >> $0) }
        suffix = []
    }
    let overhead = profile == .coaty3JSON ? Array(#"{"privateData":}"#.utf8).count : 13
    var field = [UInt8](repeating: 0x61, count: count - overhead)
    field.replaceSubrange(0..<prefix.count, with: prefix)
    field.replaceSubrange((field.count - suffix.count)..<field.count, with: suffix)
    do {
        let data = try OwnedChannelWireData(codec: codec, object: nil, objects: nil, privateData: field)
        return try OwnedWireEvent.channel(data).encodedBytes(capacity: count)
    } catch { throw .caught(error) }
}

private func reportMemory(_ profile: WireProfile, size: Int, phase: String) {
    #if os(Linux)
    guard let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8) else { return }
    let memory = status.split(separator: "\n").filter { $0.hasPrefix("VmRSS:") || $0.hasPrefix("VmHWM:") }
    print("mixed \(profile) size=\(size) \(phase) \(memory.joined(separator: " "))")
    #endif
}

// Run each size in a separate process so VmHWM has a useful starting point.
// The ordinary suite runs the shorter boundary and blocked-send cases above.
extension AxolotyRuntimeTests {
    @Test("Sixteen 8 MiB sends exhaust the byte pool and a small reply succeeds after drain",
          .enabled(if: sustainedTrafficEnabled))
    func hostedIncrementPressure() async {
        do {
            let limit = 8 * 1024 * 1024
            let capacities = try runtimeRetentionTrial(limit: limit)
            let definition = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: capacities).finish()
            let transport = TestTransport(maximumPayloadBytes: limit)
            let runtime = AxolotyRuntime(definition: definition, transport: transport)
            try await runtime.start()
            defer {
                await transport.releasePublication()
                await runtime.close()
            }
            let payload = try channelFrame(.coaty3JSON, count: limit)
            let reply = Array(#"{"result":1}"#.utf8)
            let id = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000000001"))
            await transport.blockNextPublication()
            for _ in 0..<16 {
                try #require(await runtime.publish(.channel(identifier: "bulk", payload: payload)) == .accepted)
            }
            try await waitUntil("first bulk send held") { await transport.waitingForPublication() }
            #expect(await runtime.respond(.returnEvent(correlationID: id, payload: reply)) == .rejected(.capacityExceeded))
            let full = try #require(await runtime.diagnosticsSnapshot().outboundRetention)
            #expect(full.frames == 16)
            #expect(full.bytes == 128 * 1024 * 1024)
            #expect(full.byteRejections == 1)
            #expect(full.rejections == 1)
            await transport.releasePublication()
            try await waitUntil("bulk sends drained") { await runtime.diagnosticsSnapshot().outboundRetention?.frames == 0 }
            try #require(await runtime.respond(.returnEvent(correlationID: id, payload: reply)) == .accepted)
            try await waitUntil("reply delivered") { await transport.lastReturnAt != nil }
            #expect(await transport.takePublicationSizes() == Array(repeating: limit, count: 16) + [reply.count])
            await runtime.close()
            #expect(await runtime.diagnosticsSnapshot().outboundRetention?.bytes == 0)
        } catch { Issue.record(error) }
    }

    @Test("Sustained hosted traffic at 8 MiB", .enabled(if: sustainedTrafficEnabled))
    func hostedSustainedIncrement() async {
        await exerciseSustainedTraffic(limit: 8 * 1024 * 1024)
    }

    @Test("Sustained hosted traffic at 64 MiB", .enabled(if: sustainedTrafficEnabled))
    func hostedSustainedReference() async {
        await exerciseSustainedTraffic(limit: RuntimeHostedLimits.reference)
    }

    private func exerciseSustainedTraffic(limit: Int) async {
        for profile in WireProfile.allCases {
            do {
                let capacities = try mixedTrafficCapacities(limit: limit)
                let cbor = profile == .axoloty1CBOR
                var builder = cbor
                    ? try RuntimeBuilder(
                        identity: RuntimeIdentity(id: .zero, name: "load"), namespace: "test",
                        capacities: capacities, presence: RuntimePresenceConfiguration(leaseMS: 1_000)
                    )
                    : try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: capacities)
                var values = try builder.events(matching: .channel(identifier: "probe")).makeAsyncIterator()
                let transport = TestTransport(wireProfile: profile, maximumPayloadBytes: limit)
                let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
                try await runtime.start()
                defer { await runtime.close() }
                let route = cbor ? "axoloty/1/test/CHN:probe/00000000-0000-4000-8000-000000000001" : retentionRoute
                let empty: [UInt8] = cbor ? [0xA0] : Array("{}".utf8)
                let reply: [UInt8] = cbor ? [0xA1, 0x66] + Array("result".utf8) + [1] : Array(#"{"result":1}"#.utf8)
                var latencies: [Duration] = []
                reportMemory(profile, size: limit, phase: "before")
                var encoded = try channelFrame(profile, count: limit)
                let start = ContinuousClock.now
                var reconnected = false
                // One minute per profile, with a fixed upper bound on timing samples.
                for index in 0..<65_536 {
                    let suffix = String(format: "%012d", index + 1)
                    let id = try #require(UUID16(parsing: "00000000-0000-4000-8000-\(suffix)"))
                    // Build the next full frame while this one passes through both directions.
                    async let next = channelFrame(profile, count: limit)
                    try #require(await runtime.publish(.channel(identifier: "outbound", payload: encoded)) == .accepted)
                    let began = ContinuousClock.now
                    await transport.deliver(.profile(route: route, payload: encoded, nowMS: UInt32(index)))
                    try #require(await runtime.request(.discover(correlationID: id, payload: empty, timeoutMS: nil)) == .accepted)
                    try #require(await runtime.cancel(correlationID: id))
                    try #require(await runtime.respond(.returnEvent(correlationID: id, payload: reply)) == .accepted)
                    let value = try await nextValue(&values, timeout: .seconds(60))
                    try #require(value.value.count == limit)
                    try await waitUntil("response handoff and release", timeout: .seconds(60), pollInterval: .milliseconds(1)) {
                        let snapshot = await runtime.diagnosticsSnapshot()
                        return snapshot.ingressRetention?.frames == 0 && snapshot.outboundRetention?.frames == 0
                    }
                    let delivered = try #require(await transport.lastReturnAt)
                    try #require(delivered >= began)
                    latencies.append(began.duration(to: delivered))
                    let sizes = await transport.takePublicationSizes()
                    #expect(sizes.count(where: { $0 == limit }) == 1)
                    encoded = try await next
                    if !reconnected, start.duration(to: .now) >= .seconds(30) {
                        reconnected = true
                        reportMemory(profile, size: limit, phase: "midpoint")
                        await runtime.reconnect()
                        try #require(await runtime.state() == .running)
                    }
                    if start.duration(to: .now) >= .seconds(60) { break }
                }
                let rounds = latencies.count
                let elapsed = start.duration(to: .now)
                #expect(elapsed >= .seconds(60))
                #expect(reconnected)
                let advertisements = await transport.advertisementCount
                if cbor { #expect(advertisements > 2) }
                await runtime.close()
                let snapshot = await runtime.diagnosticsSnapshot()
                #expect(snapshot.pendingRequests == 0)
                #expect(snapshot.ingressRetention?.bytes == 0)
                #expect(snapshot.outboundRetention?.bytes == 0)
                #expect(snapshot.ingressRetention?.rejections == 0)
                #expect(snapshot.outboundRetention?.rejections == 0)
                #expect(snapshot.ingressSaturation == 0)
                #expect(snapshot.dispatchSaturation == 0)
                #expect(snapshot.transportFailures == 0)
                latencies.sort()
                reportMemory(profile, size: limit, phase: "after")
                print("sustained \(profile) size=\(limit) rounds=\(rounds) elapsed=\(elapsed) " +
                      "median=\(latencies[(rounds - 1) / 2]) p95=\(latencies[(95 * rounds - 1) / 100]) " +
                      "max=\(latencies[rounds - 1]) advertisements=\(advertisements)")
            } catch { Issue.record(error) }
        }
    }
}

private let sustainedTrafficEnabled = ProcessInfo.processInfo.environment["AXOLOTY_HOSTED_STRESS"] == "1"
