// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
import AxolotyProtocol
import AxolotyWire
import Foundation
import Testing

/// Exercises Associate and IoValue in both directions against pinned CoatyJS.
@MainActor
struct AxolotyIoAssociateTests {
    private static let sourceID = "33333333-3333-4333-8333-333333333333"
    private static let actorID = "44444444-4444-4444-8444-444444444444"

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WIRE_IO_JS_TO_MODERN_LIVE"] == "1"))
    func receivesAssociateAndIoValueFromCoatyJS() async throws {
        let environment = ProcessInfo.processInfo.environment
        let namespace = environment["WIRE_NAMESPACE"] ?? "wire-compat-v1"
        var builder = try RuntimeBuilder(sourceID: UUID16(parsing: Self.actorID)!, namespace: namespace)
        let associateStream = try builder.events(
            matching: .family(.associate),
            buffering: RuntimeBufferingPolicy.failAfterDrop(capacity: 4)
        )
        let valueStream = try builder.events(
            matching: .family(.ioValue),
            buffering: RuntimeBufferingPolicy.failAfterDrop(capacity: 4)
        )
        let runtime = AxolotyRuntime(
            definition: try builder.finish(),
            transport: try ModernConsumerSupport.binding(environment: environment)
        )
        do {
            try await runtime.start()
            let endpoint = Self.endpoint(id: Self.actorID, role: "IoActor")
            try #require(await runtime.publish(.advertise(endpoint)) == .accepted)
            ModernConsumerSupport.emit("{\"state\":\"ready\",\"scenario\":\"io-associate-js-to-modern\"}")
            let associate = try await ModernConsumerSupport.next(
                from: associateStream,
                timeout: .seconds(30),
                scenario: "io-associate Associate"
            )
            let associateObject = try ModernConsumerSupport.jsonObject(associate.value)
            #expect(associateObject["ioSourceId"] as? String == Self.sourceID)
            #expect(associateObject["ioActorId"] as? String == Self.actorID)
            #expect((associateObject["associatingRoute"] as? String)?.contains("/IOV/") == true)
            #expect(associateObject["isExternalRoute"] == nil)

            let value = try await ModernConsumerSupport.next(
                from: valueStream,
                timeout: .seconds(30),
                scenario: "io-associate IoValue"
            )
            let valuePayload = try ModernConsumerSupport.jsonValue(value.value)
            #expect(valuePayload as? Int == 42)
            ModernConsumerSupport.emit("{\"state\":\"ack\",\"scenario\":\"io-associate-js-to-modern\"}")
            await runtime.stop()
        } catch {
            await runtime.stop()
            throw error
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WIRE_IO_MODERN_TO_JS_LIVE"] == "1"))
    func publishesAssociateAndIoValueForCoatyJS() async throws {
        let environment = ProcessInfo.processInfo.environment
        let namespace = environment["WIRE_NAMESPACE"] ?? "wire-compat-v1"
        let contextName = environment["IO_CONTEXT_NAME"] ?? "wire-compat-io-context-1"
        let builder = try RuntimeBuilder(sourceID: UUID16(parsing: Self.sourceID)!, namespace: namespace)
        let runtime = AxolotyRuntime(
            definition: try builder.finish(),
            transport: try ModernConsumerSupport.binding(environment: environment)
        )
        let route = "coaty/3/\(namespace)/IOV/\(Self.sourceID)"
        let associate = Array("{\"ioSourceId\":\"\(Self.sourceID)\",\"ioActorId\":\"\(Self.actorID)\",\"associatingRoute\":\"\(route)\",\"updateRate\":250}".utf8)
        let disassociate = Array("{\"ioSourceId\":\"\(Self.sourceID)\",\"ioActorId\":\"\(Self.actorID)\"}".utf8)
        do {
            try await runtime.start()
            let endpoint = Self.endpoint(id: Self.sourceID, role: "IoSource")
            try #require(await runtime.publish(.advertise(endpoint)) == .accepted)
            ModernConsumerSupport.emit("{\"state\":\"ready\",\"scenario\":\"io-associate\",\"route\":\"\(route)\"}")
            let associateOperation = RuntimeOneWayOperation.associateInContext(
                contextName: contextName,
                payload: associate
            )
            #expect(await runtime.publish(associateOperation) == .accepted)
            // CoatyJS installs the generated IOV route asynchronously after
            // consuming Associate. Re-publish the idempotent association at
            // bounded phase boundaries so the peer has an observable chance
            // to finish route setup before the first IoValue is sent.
            for _ in 0..<2 {
                try await Task.sleep(for: .milliseconds(500))
                // The protocol processor may report an idempotent duplicate
                // association as ignored after the first publication; the
                // peer still receives the original association and the retry
                // is only a bounded propagation aid.
                _ = await runtime.publish(associateOperation)
            }
            try await Task.sleep(for: .milliseconds(500))
            #expect(await runtime.publish(RuntimeOneWayOperation.ioValue(Array("42".utf8))) == .accepted)
            ModernConsumerSupport.emit("{\"state\":\"published-iovalue\",\"scenario\":\"io-associate\",\"route\":\"\(route)\"}")
            ModernConsumerSupport.emit(
                "{\"state\":\"awaiting-peer-ack\",\"phase\":\"peer-ack\",\"scenario\":\"io-associate\",\"route\":\"\(route)\",\"sourceId\":\"\(Self.sourceID)\",\"actorId\":\"\(Self.actorID)\"}"
            )
            try await ModernConsumerSupport.awaitPeerAcknowledgement(
                environment: environment,
                scenario: "io-associate",
                context: "route=\(route) sourceId=\(Self.sourceID) actorId=\(Self.actorID)",
                timeout: .seconds(60)
            )
            let disassociateOperation = RuntimeOneWayOperation.associateInContext(
                contextName: contextName,
                payload: disassociate
            )
            #expect(await runtime.publish(disassociateOperation) == .accepted)
            await runtime.stop()
        } catch {
            await runtime.stop()
            throw error
        }
    }

    // Associate only retains routes for announced local IO endpoints. Match
    // the value type used by the pinned CoatyJS source and actor.
    private static func endpoint(id: String, role: String) -> [UInt8] {
        Array("""
        {"object":{"objectId":"\(id)","coreType":"\(role)","objectType":"coaty.\(role)",
        "name":"axoloty-\(role)","valueType":"com.coaty.test.WireIoValue"}}
        """.utf8)
    }
}
