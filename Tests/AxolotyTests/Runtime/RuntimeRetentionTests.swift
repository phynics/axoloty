// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
@testable import Axoloty
import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire
import Foundation

extension AxolotyRuntimeTests {
    @Test("Invalid handler results do not consume outbound reservations", arguments: [false, true])
    func retentionInvalidHandlerResult(remoteError: Bool) async {
        do {
            var builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: runtimeRetentionTrial())
            _ = try builder.respond(to: .call(operation: "device.read")) { _ in
                remoteError ? .remoteError(code: 1, message: String(repeating: "x", count: 1_025)) : .response([])
            }
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())
            try await runtime.start()
            defer { await runtime.close() }
            var diagnostics = await runtime.diagnostics().makeAsyncIterator()
            try #require(await runtime.receive(.profile(
                route: "coaty/3/test/CLL:device.read/00000000-0000-4000-8000-000000000812/00000000-0000-4000-8000-000000000811",
                payload: Array("{}".utf8), nowMS: 1
            )) == .accepted)
            let diagnostic = try await nextValue(&diagnostics)
            #expect(diagnostic.kind == .handlerFailed)
            let snapshot = await runtime.diagnosticsSnapshot()
            #expect(snapshot.outboundRetention?.peakFrames == 0)
            #expect(snapshot.dispatchSaturation == 0)
        } catch { Issue.record(error) }
    }

    @Test("A full dispatch queue rejects a new declaration before reserving its envelope")
    func retentionPresenceDispatchPressure() async {
        let transport = TestTransport(wireProfile: .axoloty1CBOR)
        do {
            let builder = try RuntimeBuilder(
                sourceID: .zero, namespace: "test", capacities: runtimeRetentionTrial(dispatch: 1),
                presence: RuntimePresenceConfiguration(leaseMS: 1_000)
            )
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await runtime.start()
            defer {
                await transport.releasePublication()
                await runtime.close()
            }
            await transport.blockNextPublication()
            try #require(await runtime.publish(.channel(identifier: "marker", payload: [0xA0])) == .accepted)
            try await waitUntil("dispatch full") { await transport.waitingForPublication() }
            let id = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000000042"))
            let object = try RuntimeWirePayload.cborIdentityObject(RuntimeIdentity(id: id, name: "peer"))
            #expect(await runtime.advertise(objectID: id, object: object, leaseMS: 1_000) == .rejected(.capacityExceeded))
            #expect(await runtime.diagnosticsSnapshot().outboundRetention?.peakFrames == 1)
        } catch { Issue.record(error) }
    }

    @Test("Reject oversized offline work before retention")
    func offlineRetentionAdmission() async {
        do {
            let capacities = try RuntimeCapacities(dispatch: 2, protocolMaximumPayloadBytes: 256)
            let definition = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: capacities).finish()
            let transport = TestTransport()
            let runtime = AxolotyRuntime(definition: definition, transport: transport)
            try await runtime.start()
            await transport.fail(TestTransportFailure())
            try await waitUntil("reconnecting") { await runtime.state() == .reconnecting }
            let large = [UInt8](repeating: 32, count: 257)
            #expect(await runtime.publish(.channel(identifier: "large", payload: large)) == .rejected(.capacityExceeded))
            let small = Array(#"{"privateData":{}}"#.utf8)
            #expect(await runtime.publish(.channel(identifier: "small", payload: small)) == .accepted)
            await runtime.reconnect()
            try await waitUntil("small publication") { await transport.sentCount() == 1 }
            await runtime.close()
        } catch { Issue.record(error) }
    }
}

func runtimeRetentionTrial(
    limit: Int = 4_096, frames: Int = 64, bytes: Int = 128 * 1024 * 1024, dispatch: Int = 64
) throws(AxolotyError) -> RuntimeCapacities {
    do {
        return RuntimeCapacities(
            hosted: try RuntimeHostedLimits(
                maximumPayloadBytes: limit, maximumRetainedFrames: frames, maximumRetainedBytes: bytes
            ),
            base: try RuntimeCapacities(dispatch: dispatch)
        )
    } catch { throw .caught(error) }
}

let retentionRoute = "coaty/3/test/CHN:probe/00000000-0000-4000-8000-000000000001"
private let controlFrame = Array(#"{"privateData":{}}"#.utf8)

extension AxolotyRuntimeTests {
    @Test("Legacy constructors reject larger frames and small hosted encodings stay small")
    func retentionEncoding() {
        #expect(throws: AxolotyError.self) { try RuntimeCapacities(protocolMaximumPayloadBytes: 2_049) }
        #expect(throws: AxolotyError.self) { try RuntimeHostedLimits(maximumPayloadBytes: Int.max) }
        #expect(throws: AxolotyError.self) { try runtimeRetentionTrial(limit: 4_096, bytes: 4_095) }
        let bytes = [UInt8](repeating: 0, count: 2_049)
        #expect(throws: AxolotyError.self) { try RuntimeTransportLastWill(topic: "will", payload: bytes) }
        #expect(throws: AxolotyError.self) { try RuntimeOutboundMessage(route: "route", payload: bytes) }
        do {
            let event = OwnedWireEvent.channel(try OwnedChannelWireData(
                object: nil, objects: nil, privateData: Array("{}".utf8)
            ))
            let small = try event.encodedBytes(capacity: RuntimeHostedLimits.reference)
            #expect(small == controlFrame)
            #expect(small.capacity < 128)
            #expect(throws: WireEncodeError.bufferOverflow) { try event.encodedBytes(capacity: small.count - 1) }
            #expect(throws: WireEncodeError.bufferOverflow) { try event.encodedBytes(capacity: -1) }
            #expect(try event.encodedBytes(capacity: small.count) == small)
            let metadata = try RuntimeWirePayload.deadvertise(
                uuid: .zero, capacity: RuntimeHostedLimits.reference, profile: .coaty3JSON
            )
            #expect(metadata.capacity < 128)
        } catch { Issue.record(error) }
    }

    @Test("One reservation survives delivery to another subscriber and releases on abandonment")
    func retentionSubscribers() async {
        do {
            var builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: runtimeRetentionTrial(frames: 1))
            let first = try builder.events(matching: .channel(identifier: "probe"))
            var abandoned: RuntimeEventStream? = try builder.events(matching: .family(.channel))
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())
            try await runtime.start()
            var iterator = first.makeAsyncIterator()
            let frame = RuntimeInboundFrame.profile(route: retentionRoute, payload: controlFrame, nowMS: 1)
            #expect(await runtime.receive(frame) == .accepted)
            let delivered = try await nextValue(&iterator)
            #expect(await runtime.diagnosticsSnapshot().ingressRetention?.frames == 0)
            #expect(await runtime.diagnosticsSnapshot().eventRetention?.frames == 1)
            #expect(abandoned != nil)
            abandoned = nil
            #expect(await runtime.diagnosticsSnapshot().eventRetention?.bytes == 0)
            #expect(delivered.value == controlFrame)
            #expect(await runtime.receive(frame) == .accepted)
            await runtime.stop()
            #expect(await runtime.diagnosticsSnapshot().eventRetention?.frames == 0)
            #expect(await iterator.next() == nil)
        } catch { Issue.record(error) }
    }

    @Test("In-flight responses, stream cancellation and shutdown release the final handler hold")
    func retentionHandlerCancellation() async {
        do {
            var builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: runtimeRetentionTrial(frames: 1))
            let entered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
            _ = try builder.respond(to: .call(operation: "device.read")) { _ in
                entered.continuation.yield(())
                try await Task.sleep(for: .seconds(30))
                return .noResponse
            }
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())
            try await runtime.start()
            var invocations = await runtime.events().makeAsyncIterator()
            let frame = RuntimeInboundFrame.profile(
                route: "coaty/3/test/CLL:device.read/00000000-0000-4000-8000-000000000812/00000000-0000-4000-8000-000000000811",
                payload: Array(#"{"parameters":{"operand":7}}"#.utf8), nowMS: 1
            )
            #expect(await runtime.receive(frame) == .accepted)
            var start = entered.stream.makeAsyncIterator()
            try await nextValue(&start)
            guard case .invocation = try await nextValue(&invocations) else {
                Issue.record("missing handler invocation")
                await runtime.close()
                return
            }
            #expect(await runtime.diagnosticsSnapshot().ingressRetention?.frames == 1)
            await runtime.close()
            #expect(await runtime.diagnosticsSnapshot().ingressRetention?.frames == 0)
        } catch { Issue.record(error) }
    }

    @Test("Fail a full callback budget, discard undelivered frames and diagnose an oversized sample separately")
    func retentionIngressFailure() async {
        do {
            var builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: runtimeRetentionTrial(frames: 1))
            // A running handler holds the only reservation.
            _ = try builder.respond(to: .call(operation: "device.read")) { _ in
                try await Task.sleep(for: .seconds(30))
                return .noResponse
            }
            let transport = TestTransport()
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await runtime.start()
            var diagnostics = await runtime.diagnostics().makeAsyncIterator()
            await transport.deliver(.profile(route: retentionRoute, payload: [UInt8](repeating: 0, count: 4097), nowMS: 0))
            while try await nextValue(&diagnostics).kind != .capacityExceeded {}
            #expect(await runtime.diagnosticsSnapshot().ingressRetention?.rejections == 1)
            let oversized = [UInt8](repeating: 0, count: 4097)
            #expect(await runtime.publish(.channel(identifier: "probe", payload: oversized)) == .rejected(.capacityExceeded))
            #expect(await runtime.diagnosticsSnapshot().outboundRetention?.sizeRejections == 1)
            #expect(await runtime.diagnosticsSnapshot().ingressRetention?.sizeRejections == 1)
            #expect(await runtime.state() == .running)
            await transport.deliver(.profile(
                route: "coaty/3/test/CLL:device.read/00000000-0000-4000-8000-000000000812/00000000-0000-4000-8000-000000000811",
                payload: Array(#"{"parameters":{"operand":7}}"#.utf8), nowMS: 1
            ))
            await transport.deliver(.profile(route: retentionRoute, payload: controlFrame, nowMS: 1))
            try await waitUntil("ingress rejection") { await runtime.diagnosticsSnapshot().ingressSaturation == 1 }
            while true {
                guard case .admission(let value)? = try await nextValue(&diagnostics).observation else { continue }
                #expect(value.resource == .ingress)
                #expect(value.capacity == 1)
                break
            }
            await runtime.close()
            #expect(await runtime.diagnosticsSnapshot().ingressRetention?.frames == 0)
        } catch { Issue.record(error) }
    }

    @Test("Byte pressure is atomic, failed one-way effects and offline work reuse reservations")
    func retentionRecovery() async {
        do {
            let size = controlFrame.count
            let limits = try runtimeRetentionTrial(limit: size * 2, frames: 3, bytes: size * 2, dispatch: 1)
            let builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: limits)
            let transport = TestTransport()
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await runtime.start()
            await transport.failNextPublication()
            #expect(await runtime.publish(.channel(identifier: "first", payload: controlFrame)) == .accepted)
            try await waitUntil("send failure") { await runtime.state() == .reconnecting }
            #expect(await runtime.publish(.channel(identifier: "second", payload: controlFrame)) == .accepted)
            #expect(await runtime.diagnosticsSnapshot().outboundRetention?.bytes == size * 2)
            await runtime.reconnect()
            try await waitUntil("both one-way messages drain") {
                await runtime.diagnosticsSnapshot().outboundRetention?.bytes == 0
            }
            #expect(await transport.deliveredMessages().count == 2)
            #expect(await runtime.diagnosticsSnapshot().outboundRetention?.peakFrames == 2)
            await runtime.close()
        } catch { Issue.record(error) }
    }

    @Test("Separate allocation charges, final shared release, and malformed operation rollback")
    func retentionByteSaturation() async {
        do {
            let limit = 2 * controlFrame.count - 1
            let builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: runtimeRetentionTrial(limit: limit, bytes: limit))
            let transport = TestTransport()
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await runtime.start()
            var diagnostics = await runtime.diagnostics().makeAsyncIterator()
            let bad = await runtime.publish(.channel(identifier: "bad", payload: [0xFF]))
            #expect(bad == .rejected(.protocol(.malformedPayload)))
            #expect(await runtime.diagnosticsSnapshot().outboundRetention?.frames == 0)
            await transport.blockNextPublication()
            let operation = RuntimeOneWayOperation.channel(identifier: "probe", payload: controlFrame)
            #expect(await runtime.publish(operation) == .accepted)
            try await waitUntil("held publication") { await transport.waitingForPublication() }
            #expect(await runtime.publish(operation) == .rejected(.capacityExceeded))
            let usage = await runtime.diagnosticsSnapshot().outboundRetention
            #expect(usage?.frames == 1)
            #expect(usage?.bytes == controlFrame.count)
            #expect(usage?.rejections == 1)
            #expect(usage?.byteRejections == 1)
            await transport.releasePublication()
            while true {
                guard case .admission(let value)? = try await nextValue(&diagnostics).observation else { continue }
                #expect(value.resource == .dispatch)
                #expect(value.capacity == limit)
                break
            }
            await runtime.stop()
            #expect(await runtime.diagnosticsSnapshot().outboundRetention?.frames == 0)
        } catch { Issue.record(error) }
    }
}

extension AxolotyRuntimeTests {
    @Test("Recovery skips a permanently full object table and still sends the following channel")
    func retentionTerminalReplay() async {
        do {
            let capacities = try RuntimeCapacities(dispatch: 2, protocolMaximumObjects: 1)
            let identity = try RuntimeIdentity(id: .zero, name: "runtime")
            let builder = try RuntimeBuilder(identity: identity, namespace: "test", capacities: capacities)
            let transport = TestTransport()
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await runtime.start()
            await transport.reportFailure()
            try await waitUntil("suspended transport") { await runtime.state() == .reconnecting }
            let object = Array(#"{"object":{"objectId":"66666666-6666-4666-8666-666666666666","coreType":"CoatyObject","objectType":"test.Fixture","name":"full"}}"#.utf8)
            #expect(await runtime.publish(.advertise(object)) == .accepted)
            #expect(await runtime.publish(.channel(identifier: "after", payload: controlFrame)) == .accepted)
            await runtime.reconnect()
            try await waitUntil("eligible tail") { await transport.lastSent()?.payload == controlFrame }
            #expect(await runtime.diagnosticsSnapshot().activeObjects == 1)
            await runtime.stop()
        } catch { Issue.record(error) }
    }

    @Test("Do not replay a request after uncertain transport acceptance")
    func retentionUncertainRequest() async {
        do {
            let transport = TestTransport()
            let builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: runtimeRetentionTrial(frames: 1))
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await runtime.start()
            let correlation = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000000042"))
            await transport.failNextPublication()
            #expect(await runtime.request(.discover(correlationID: correlation, payload: Array("{}".utf8), timeoutMS: nil)) == .accepted)
            try await waitUntil("disconnect releases the request allocation") {
                let snapshot = await runtime.diagnosticsSnapshot()
                return snapshot.lifecycleState == .reconnecting && snapshot.outboundRetention?.frames == 0
            }
            #expect(await runtime.diagnosticsSnapshot().pendingRequests == 0)
            #expect(await runtime.publish(.channel(identifier: "one-way", payload: controlFrame)) == .accepted)
            await runtime.reconnect()
            try await waitUntil("offline channel") { await transport.lastSent()?.payload == controlFrame }
            await runtime.close()
            #expect(await transport.sentCount() == 2)
            #expect(await transport.deliveredMessages().count == 1)
        } catch { Issue.record(error) }
    }

    @Test("One local presence reservation survives refresh, duplicate declaration and recovery")
    func retentionPresence() async {
        do {
            let builder = try RuntimeBuilder(
                sourceID: .zero, namespace: "test", capacities: runtimeRetentionTrial(limit: 8192, frames: 2),
                presence: RuntimePresenceConfiguration(leaseMS: 1_000)
            )
            let transport = TestTransport(wireProfile: .axoloty1CBOR)
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await runtime.start()
            let objectID = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000000042"))
            let object = try RuntimeWirePayload.cborIdentityObject(RuntimeIdentity(id: objectID, name: "peer"))
            #expect(await runtime.advertise(objectID: objectID, object: object, leaseMS: 1_000) == .accepted)
            try await waitUntil("presence announcement") { await transport.sentCount() > 0 }
            let bytes = try #require(await transport.firstSent()?.payload.count)
            #expect(await runtime.advertise(objectID: objectID, object: object, leaseMS: 1_000) == .accepted)
            await runtime.reconnect()
            let afterReconnect = await transport.sentCount()
            try await waitUntil("refresh") { await transport.sentCount() > afterReconnect }
            let usage = await runtime.diagnosticsSnapshot().outboundRetention
            #expect(usage?.peakFrames == 1)
            #expect(usage?.bytes == bytes)
            let withdrawal = try RuntimeWirePayload.deadvertise(uuid: objectID, profile: .axoloty1CBOR)
            #expect(await runtime.publish(.deadvertise(withdrawal)) == .accepted)
            try await waitUntil("presence withdrawal releases storage") {
                await runtime.diagnosticsSnapshot().outboundRetention?.frames == 0
            }
            await runtime.close()
        } catch { Issue.record(error) }
    }
}

extension AxolotyRuntimeTests {
    @Test("The count ceiling is independent of bytes and excess Array capacity is never retained")
    func retentionCount() {
        do {
            let budget = RuntimeFrameBudget(try RuntimeHostedLimits(maximumPayloadBytes: 8 * 1024 * 1024))
            var input = controlFrame
            input.reserveCapacity(1024 * 1024)
            let operation = RuntimeOperation.channel(sourceID: .zero, identifier: "probe", payload: input)
            var held = (0..<320).compactMap { _ in try? operation.retained(in: budget) }
            #expect(held.count == 320)
            #expect(held.allSatisfy { $0.value.payload.capacity < 128 })
            #expect(throws: RuntimeRetentionRejection.self) { try operation.retained(in: budget) }
            #expect(budget.snapshot.countRejections == 1)
            #expect(budget.snapshot.frames == 320)
            #expect(budget.snapshot.bytes == 320 * controlFrame.count)
            held.removeAll()
            #expect(budget.snapshot.bytes == 0)
            #expect(throws: RuntimeRetentionRejection.self) { try budget.reserve(.max) }
            #expect(throws: RuntimeRetentionRejection.self) { try budget.reserve(-1) }
            #expect(budget.snapshot.sizeRejections == 2)
            #expect(budget.snapshot.frames == 0)
        } catch { Issue.record(error) }
    }

    @Test("Retention shares a payload without excess capacity and copies one with it", arguments: [false, true])
    func retentionSharesPayload(hasExcessCapacity: Bool) {
        do {
            let budget = RuntimeFrameBudget(try RuntimeHostedLimits(maximumPayloadBytes: 1_048_576))
            // The allocator rounds this size up, so the capacity is larger than the count.
            var input = [UInt8](repeating: 0x20, count: 1_048_576)
            if hasExcessCapacity { input.reserveCapacity(2 * input.count) }
            let outbound = try RuntimeOperation.channel(sourceID: .zero, identifier: "probe", payload: input)
                .retained(in: budget)
            let ingress = try RuntimeIngress(
                .profile(route: retentionRoute, payload: input, nowMS: 1),
                budget: budget, maximumRouteBytes: 256
            )
            guard case .frame(let inbound) = ingress, case .profile(_, let received, _) = inbound.value else {
                Issue.record("expected a retained profile frame")
                return
            }
            for payload in [outbound.value.payload, received] {
                let isShared = payload.withUnsafeBufferPointer { retained in
                    input.withUnsafeBufferPointer { $0.baseAddress == retained.baseAddress }
                }
                #expect(isShared == !hasExcessCapacity)
                #expect(payload == input)
                #expect(payload.capacity - payload.count <= payload.count / 32)
            }
            #expect(budget.snapshot.frames == 2)
            #expect(budget.snapshot.bytes == 2 * input.count)
        } catch { Issue.record(error) }
    }

    @Test("Coalescing a local event releases its old hold, and the application can keep the replacement")
    func retentionCoalescedEvents() async {
        do {
            var builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: runtimeRetentionTrial(frames: 2))
            let events = try builder.events(matching: .family(.channel), buffering: .coalesceLatest)
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())
            try await runtime.start()
            let replacement = Array(#"{"privateData":{"replacement":true}}"#.utf8)
            #expect(await runtime.publish(.channel(identifier: "a", payload: controlFrame)) == .accepted)
            #expect(await runtime.publish(.channel(identifier: "b", payload: replacement)) == .accepted)
            try await waitUntil("one undelivered event remains") {
                let usage = await runtime.diagnosticsSnapshot()
                return usage.eventRetention?.bytes == replacement.count && usage.outboundRetention?.frames == 0
            }
            var iterator = events.makeAsyncIterator()
            let delivered = try await nextValue(&iterator)
            #expect(await runtime.diagnosticsSnapshot().eventRetention?.frames == 0)
            #expect(delivered.value == replacement)
            await runtime.close()
        } catch { Issue.record(error) }
    }
}

extension AxolotyRuntimeTests {
    @Test("Cancelling a waiting general reader finishes the shared stream while selectors remain live")
    func retentionSharedCancellation() async {
        do {
            var builder = try RuntimeBuilder(sourceID: .zero, namespace: "test", capacities: runtimeRetentionTrial())
            let probe = try builder.events(matching: .channel(identifier: "probe"))
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())
            try await runtime.start()
            defer { await runtime.close() }
            let peer = await runtime.events()
            let started = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
            let reader = Task {
                var iterator = await runtime.events().makeAsyncIterator()
                started.continuation.yield(())
                return await iterator.next()
            }
            var signal = started.stream.makeAsyncIterator()
            try await nextValue(&signal)
            reader.cancel()
            #expect(await reader.value == nil)
            let later = await runtime.events()
            #expect(await runtime.publish(.channel(identifier: "probe", payload: controlFrame)) == .accepted)
            for stream in [peer, later] {
                let value = try await withTimeout("shared stream cancellation") {
                    var iterator = stream.makeAsyncIterator()
                    return await iterator.next()
                }
                #expect(value == nil)
            }
            var selector = probe.makeAsyncIterator()
            #expect(try await nextValue(&selector).value == controlFrame)
            #expect(await runtime.state() == .running)
        } catch { Issue.record(error) }
    }

    @Test("All 64 publication targets share the admitted reference frame")
    func retentionTargetProjection() {
        do {
            let key = try ProtocolRoutingKey(capability: .ioValue, sourceID: .zero)
            let payload = [UInt8](repeating: 0x61, count: RuntimeHostedLimits.reference)
            let routes = try (0..<64).map { index in
                try Array("external/\(index)".utf8).withUnsafeBufferPointer { bytes in
                    try #require(BorrowedProtocolRouteSnapshot(slice: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)))
                }
            }
            let start = ContinuousClock.now
            let publications = payload.withUnsafeBufferPointer { buffer in
                let bytes = ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
                return routes.compactMap { route -> OwnedProtocolPublication? in
                    let action = BorrowedProtocolAction.publish(BorrowedProtocolPublication(
                        routingKey: key, target: .associationRoute(route: route, kind: .external), payload: bytes
                    ))
                    guard case .publish(let publication) = action.owned(sharing: payload) else { return nil }
                    return publication
                }
            }
            print("projection routes=\(publications.count) size=\(payload.count) elapsed=\(start.duration(to: .now))")
            #expect(publications.count == routes.count)
            for (index, publication) in publications.enumerated() {
                #expect(publication.target == .associationRoute(route: routes[index].owned(), kind: .external))
                let shared = payload.withUnsafeBufferPointer { original in
                    publication.payload.withUnsafeBufferPointer { $0.baseAddress == original.baseAddress }
                }
                #expect(shared)
            }
        } catch { Issue.record(error) }
    }
}

extension AxolotyRuntimeTests {
    @Test("Presence counts an oversized object or envelope exactly once", arguments: [false, true])
    func retentionPresenceSize(objectFits: Bool) async {
        do {
            let id = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000000042"))
            let object = try RuntimeWirePayload.cborIdentityObject(RuntimeIdentity(id: id, name: "peer"))
            let builder = try RuntimeBuilder(
                sourceID: .zero, namespace: "test",
                capacities: runtimeRetentionTrial(limit: object.count - (objectFits ? 0 : 1)),
                presence: RuntimePresenceConfiguration(leaseMS: 1_000)
            )
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport(wireProfile: .axoloty1CBOR))
            try await runtime.start()
            defer { await runtime.close() }
            #expect(await runtime.advertise(objectID: id, object: [0xA0], leaseMS: 1_000) == .rejected(.malformedPayload))
            #expect(await runtime.advertise(objectID: id, object: object, leaseMS: 1_000) == .rejected(.capacityExceeded))
            let usage = try #require(await runtime.diagnosticsSnapshot().outboundRetention)
            #expect(usage.sizeRejections == 1)
            #expect(usage.rejections == 1)
            #expect(usage.peakFrames == 0)
        } catch { Issue.record(error) }
    }

    @Test("Presence counts the limit that protected withdrawal capacity", arguments: [false, true])
    func retentionPresenceHeadroom(countLimited: Bool) async {
        do {
            let first = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000000042"))
            let second = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000000043"))
            let object = try RuntimeWirePayload.cborIdentityObject(RuntimeIdentity(id: first, name: "peer"))
            let other = try RuntimeWirePayload.cborIdentityObject(RuntimeIdentity(id: second, name: "peer"))
            let length = try RuntimeWirePayload.advertiseEnvelope(
                object: object, leaseMS: 1_000, ownerEpoch: 1, profile: .axoloty1CBOR
            ).count
            // The byte-limited case misses the 128-byte withdrawal reserve by one.
            let budget = 2 * length + (countLimited ? 128 : 127)
            let builder = try RuntimeBuilder(
                sourceID: .zero, namespace: "test",
                capacities: runtimeRetentionTrial(limit: budget, frames: countLimited ? 2 : 3, bytes: budget),
                presence: RuntimePresenceConfiguration(leaseMS: 1_000)
            )
            let runtime = AxolotyRuntime(
                definition: try builder.finish(), transport: TestTransport(wireProfile: .axoloty1CBOR),
                presence: RuntimePresenceEnvironment(ownerEpoch: 1)
            )
            try await runtime.start()
            defer { await runtime.close() }
            try #require(await runtime.advertise(objectID: first, object: object, leaseMS: 1_000) == .accepted)
            #expect(await runtime.advertise(objectID: first, object: object, leaseMS: 1_000) == .accepted)
            #expect(await runtime.advertise(objectID: second, object: other, leaseMS: 1_000) == .rejected(.capacityExceeded))
            let usage = try #require(await runtime.diagnosticsSnapshot().outboundRetention)
            #expect(usage.countRejections == (countLimited ? 1 : 0))
            #expect(usage.byteRejections == (countLimited ? 0 : 1))
            #expect(usage.rejections == 1)
            #expect(usage.peakFrames == 1)
            #expect(usage.bytes == length)
        } catch { Issue.record(error) }
    }
}
