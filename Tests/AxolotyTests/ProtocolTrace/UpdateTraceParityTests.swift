// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyObjectModel
import AxolotyProtocol
import AxolotyStaticRuntime
import AxolotyTestSupport
import AxolotyWire
import Foundation
import Testing
@testable import Axoloty

extension ProtocolTraceTests {
    @Test("Both CoatyJS Update copies reach responders and retain their wire IDs")
    func capturedUpdateCopies() async {
        do {
            let records = try WireCaptureFixture.records(named: "coatyjs-2.4.0/coatyjs-update-complete")
            let copies = records.filter { $0.sequence == 3 || $0.sequence == 4 }
            try #require(copies.count == 2)
            #expect(copies[0].payload.bytes == copies[1].payload.bytes)
            var builder = try RuntimeBuilder(sourceID: .zero, namespace: "wire-compat-v1")
            try builder.respond(to: RuntimeResponderSelector.update, maximumConcurrentInvocations: 2) { _ in
                .response(Array("{}".utf8))
            }
            let transport = TestTransport()
            let host = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await host.start()
            defer { await host.stop() }
            var runtime = try StaticRuntime<4, 512>(registryID: ObjectID(uuid: .zero))
            var expected: Set<String> = []
            var delivered: Set<UUID16> = []
            for copy in copies {
                let expectedCount = copy.sequence - 2
                let route = copy.mqtt.topic
                let payload = Array(try #require(Data(base64Encoded: copy.payload.bytes)))
                expected.insert(String(try #require(route.split(separator: "/").last)))
                #expect(await host.receive(.profile(route: route, payload: payload, nowMS: 1)) == .accepted)
                #expect(receiveRequest(&runtime, route, payload, at: 1) == .accepted)
                runtime.drain { action in
                    guard case .deliver(let value) = action, let correlation = value.routingKey.correlationID else {
                        Issue.record("Missing Update delivery")
                        return
                    }
                    #expect(value.routingKey.capability == .update)
                    #expect(value.payload.ownedBytes() == payload)
                    delivered.insert(correlation)
                }
                try await waitUntil("Complete for Update \(copy.sequence)") {
                    await transport.sentCount() == expectedCount
                }
                let observed = await host.conformanceObservation()
                #expect(observed.actions.count == 2)
                guard case .deliver(let delivery) = observed.actions.first,
                      case .publish(let reply) = observed.actions.last else {
                    Issue.record("Expected an Update and a Complete")
                    return
                }
                #expect(delivery.payload == payload)
                #expect(reply.routingKey.capability == .complete)
                #expect(reply.routingKey.correlationID == delivery.routingKey.correlationID)
            }
            #expect(expected.count == 2)
            #expect(delivered == Set(expected.compactMap { UUID16(parsing: $0) }))
            let messages = await transport.deliveredMessages()
            #expect(Set(messages.compactMap { $0.route.split(separator: "/").last.map(String.init) }) == expected)
        } catch {
            Issue.record(error)
        }
    }

    @Test("Local request loopback is silent and leaves peer responses open", arguments: [false, true])
    func requestLoopback(isUpdate: Bool) async {
        do {
            var builder = try RuntimeBuilder(sourceID: .zero, namespace: "ledger")
            let local = try builder.events(matching: .family(isUpdate ? .update : .call), buffering: .fail(capacity: 4))
            let responses = try builder.events(
                matching: .correlatedResponse(capability: isUpdate ? .complete : .returnEvent, correlationID: .zero),
                buffering: .fail(capacity: 4)
            )
            let selector: RuntimeResponderSelector = isUpdate ? .update : .call(operation: "read")
            try builder.respond(to: selector) { _ in
                Issue.record("Broker loopback reached a request handler")
                return .noResponse
            }
            let transport = TestTransport()
            let host = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await host.start()
            defer { await host.close() }
            let payload = Array((isUpdate
                ? #"{"object":{"coreType":"CoatyObject","objectType":"com.example.Thing"}}"#
                : "{}").utf8)
            let request: RuntimeRequest = isUpdate
                ? .update(correlationID: .zero, payload: payload, timeoutMS: 100)
                : .call(correlationID: .zero, operation: "read", payload: payload, timeoutMS: 100)
            #expect(await host.request(request, nowMS: 10) == .accepted)
            var runtime = try StaticRuntime<4, 512>(registryID: ObjectID(uuid: .zero))
            let sent = payload.withUnsafeBufferPointer { buffer in
                let bytes = ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
                let name: StaticString = "read"
                let operation: ProtocolLocalOperation = isUpdate
                    ? .update(sourceID: .zero, correlationID: .zero, payload: bytes, requestTimeoutMS: 100)
                    : .call(sourceID: .zero, correlationID: .zero, payload: bytes, requestTimeoutMS: 100,
                            operationName: ByteSlice(bytes: name.utf8Start, length: name.utf8CodeUnitCount))
                return runtime.send(operation, nowMS: 10)
            }
            #expect(sent == .accepted)
            var actions: [OwnedProtocolAction] = []
            runtime.drain { actions.append($0.owned()) }
            let before = await host.conformanceObservation()
            #expect(actions == before.actions)
            let count = isUpdate ? 2 : 1
            #expect(actions.count == count)
            #expect(runtime.state.pendingCorrelations == count)
            #expect(Set(before.state.pendingCorrelationIDs).count == count)
            try await waitUntil("all request publications") { await transport.sentCount() == count }
            let messages = await transport.deliveredMessages()
            #expect(messages.first?.route.contains(isUpdate ? "/UPD:CoatyObject/" : "/CLL:read/") == true)
            if isUpdate { #expect(messages.last?.route.contains("/UPD::com.example.Thing/") == true) }
            var responseIDs: [UUID16] = []
            for message in messages {
                #expect(message.payload == payload)
                #expect(await host.receive(.profile(route: message.route, payload: payload, nowMS: 11)) == .ignored)
                #expect(receiveRequest(&runtime, message.route, payload, at: 11) == .ignored)
                #expect(runtime.actionCount == 0)
                let id = String(try #require(message.route.split(separator: "/").last))
                let reply = isUpdate ? "CPL" : "RTN"
                let body = Array((isUpdate ? "{}" : #"{"result":42}"#).utf8)
                for peer in ["11111111-1111-4111-8111-111111111111", "22222222-2222-4222-8222-222222222222"] {
                    let route = "coaty/3/ledger/\(reply)/\(peer)/\(id)"
                    #expect(await host.receive(.profile(route: route, payload: body, nowMS: 109)) == .accepted)
                    #expect(receiveRequest(&runtime, route, body, at: 109) == .accepted)
                    actions.removeAll()
                    runtime.drain { actions.append($0.owned()) }
                    let observation = await host.conformanceObservation()
                    #expect(actions == observation.actions)
                    #expect(actions.count == 1)
                    responseIDs.append(try #require(UUID16(parsing: id)))
                    #expect(await host.receive(.profile(route: route, payload: body, nowMS: 110))
                        == .rejected(.protocol(.deadlineExpired)))
                    #expect(receiveRequest(&runtime, route, body, at: 110) == .rejected(.deadlineExpired))
                    #expect(runtime.actionCount == 0)
                }
            }
            #expect(await host.expire(nowMS: 110))
            let expired = runtime.expire(nowMS: 110)
            #expect(expired)
            #expect(runtime.state.pendingCorrelations == 0)
            let snapshot = await host.diagnosticsSnapshot()
            #expect(snapshot.pendingRequests == 0)
            #expect(snapshot.expiredRequests == 1)
            #expect(snapshot.responsesReceived == UInt64(responseIDs.count))
            await host.close()
            var events: [RuntimeEventValue] = []
            for await event in local { events.append(event) }
            #expect(events.count == 1)
            #expect(events.first?.context.provenance == .local)
            var received: [UUID16?] = []
            for await response in responses { received.append(response.context.correlationID) }
            #expect(received == responseIDs.map(Optional.some))
        } catch {
            Issue.record(error)
        }
    }

    @Test("Configured host source suppresses requests even without an advertised identity")
    func requestSourceBeforePublication() async {
        do {
            let host = AxolotyRuntime(
                definition: try RuntimeBuilder(sourceID: .zero, namespace: "ledger").finish(),
                transport: TestTransport()
            )
            try await host.start()
            defer { await host.stop() }
            let local = "00000000-0000-0000-0000-000000000000"
            let peer = "22222222-2222-4222-8222-222222222222"
            for event in ["DSC", "QRY", "UPD:CoatyObject", "CLL:read"] {
                let payload = Array((event.hasPrefix("UPD") ? #"{"object":{"coreType":"CoatyObject"}}"# : "{}").utf8)
                let echo = "coaty/3/ledger/\(event)/\(local)/\(peer)"
                let inbound = "coaty/3/ledger/\(event)/\(peer)/\(peer)"
                let before = await host.conformanceObservation().state
                #expect(await host.receive(.profile(route: echo, payload: payload, nowMS: 1)) == .ignored)
                let after = await host.conformanceObservation()
                #expect(after.state == before)
                #expect(after.actions.isEmpty)
                #expect(await host.receive(.profile(route: inbound, payload: payload, nowMS: 2)) == .accepted)
            }
        } catch {
            Issue.record(error)
        }
    }

    @Test("A dual Update reserves host capacity atomically", arguments: [true, false])
    func updateAdmission(dispatchLimited: Bool) async {
        do {
            let capacities = try RuntimeCapacities(
                dispatch: dispatchLimited ? 1 : 2,
                protocolMaximumPendingCorrelations: dispatchLimited ? 2 : 1
            )
            let transport = TestTransport()
            let host = AxolotyRuntime(
                definition: try RuntimeBuilder(sourceID: .zero, namespace: "ledger", capacities: capacities).finish(),
                transport: transport
            )
            try await host.start()
            defer { await host.stop() }
            let payload = Array(#"{"object":{"coreType":"CoatyObject","objectType":"example.Thing"}}"#.utf8)
            let receipt = await host.request(.update(correlationID: .zero, payload: payload, timeoutMS: 10))
            #expect(receipt == .rejected(.capacityExceeded))
            let after = await host.conformanceObservation()
            #expect(after.state.pendingCorrelationIDs.isEmpty)
            #expect(after.actions.isEmpty)
            #expect(await transport.sentCount() == 0)
            let canonical = Array(#"{"object":{"coreType":"CoatyObject","objectType":"coaty.CoatyObject"}}"#.utf8)
            #expect(await host.request(.update(correlationID: .zero, payload: canonical, timeoutMS: 10)) == .accepted)
        } catch {
            Issue.record(error)
        }
    }

    @Test("A dual Update cancels as one request and reclaims both slots")
    func updateCancellation() async {
        do {
            let host = AxolotyRuntime(
                definition: try RuntimeBuilder(
                    sourceID: .zero, namespace: "ledger",
                    capacities: RuntimeCapacities(protocolMaximumPendingCorrelations: 2)
                ).finish(),
                transport: TestTransport()
            )
            try await host.start()
            defer { await host.stop() }
            let payload = Array(#"{"object":{"coreType":"CoatyObject","objectType":"example.Thing"}}"#.utf8)
            #expect(await host.request(.update(correlationID: .zero, payload: payload, timeoutMS: 100), nowMS: 1)
                == .accepted)
            let ids = await host.conformanceObservation().state.pendingCorrelationIDs
            let alternate = try #require(ids.first { $0 != .zero })
            #expect(await host.cancel(correlationID: alternate))
            #expect(await host.cancel(correlationID: .zero) == false)
            #expect(await host.diagnosticsSnapshot().cancelledRequests == 1)
            let peer = "11111111-1111-4111-8111-111111111111"
            for id in ["00000000-0000-0000-0000-000000000000", "80000000-0000-0000-0000-000000000000"] {
                let route = "coaty/3/ledger/CPL/\(peer)/\(id)"
                let receipt = await host.receive(.profile(route: route, payload: Array("{}".utf8), nowMS: 2))
                #expect(receipt == .rejected(.protocol(.duplicate)))
            }
            let next = try #require(UUID16(parsing: peer))
            #expect(await host.request(.update(correlationID: next, payload: payload, timeoutMS: 100)) == .accepted)
            #expect(await host.diagnosticsSnapshot().pendingRequests == 2)
            await host.stop()
            #expect(await host.diagnosticsSnapshot().pendingRequests == 0)
            #expect(await host.diagnosticsSnapshot().cancelledRequests == 2)
        } catch {
            Issue.record(error)
        }
    }

    private func receiveRequest(
        _ runtime: inout StaticRuntime<4, 512>, _ route: String, _ payload: [UInt8], at nowMS: UInt32
    ) -> ProtocolProcessOutcome {
        Array(route.utf8).withUnsafeBufferPointer { topic in
            payload.withUnsafeBufferPointer { body in
                runtime.receive(
                    topic: ByteSlice(bytes: topic.baseAddress!, length: topic.count),
                    payload: ByteSlice(bytes: body.baseAddress!, length: body.count), nowMS: nowMS
                )
            }
        }
    }
}
