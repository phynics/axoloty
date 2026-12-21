// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyTestBroker
import AxolotyWire
import Foundation
@testable import HostRuntimeExample
import Testing

struct SensorExampleTests {
    @Test func roundTripWithTwoProviders() async {
        let broker = TestMQTTBroker()
        do {
            let port = try broker.start()
            defer { broker.stop() }
            try await SensorExample.run(port: UInt16(port))
            let frames = broker.publishedFrames()
            #expect(!frames.isEmpty)
            #expect(frames.allSatisfy { $0.payload.count <= WireBufferConfig.maxPayloadSize })
        } catch {
            Issue.record("MQTT example failed with \(error)")
        }
    }

    @Test func selectionRequiresDistinctTransportSourcesAndMatchingCorrelation() async {
        let inside = UUID16(bytes: UUID().uuid)
        let outside = UUID16(bytes: UUID().uuid)
        let id = UUID16(bytes: UUID().uuid)
        let events = AsyncStream<RuntimeEventValue>.makeStream(bufferingPolicy: .bufferingOldest(6))
        func send(_ source: UUID16, _ value: UInt8, _ correlation: UUID16, _ provenance: RuntimeEventProvenance) {
            events.continuation.yield(RuntimeEventValue(
                family: .resolve,
                context: RuntimeEventContext(
                    sourceID: source, correlationID: correlation, namespace: "sensors",
                    receiptTimeMS: 0, provenance: provenance
                ),
                value: [value]
            ))
        }
        send(inside, 21, id, .transport)
        send(inside, 21, id, .transport)
        send(UUID16(bytes: UUID().uuid), 0, id, .transport)
        send(outside, 0, id, .local)
        send(outside, 0, UUID16(bytes: UUID().uuid), .transport)
        send(outside, 8, id, .transport)
        events.continuation.finish()
        do {
            let values = try await SensorExample.collect(events.stream, from: [inside, outside], correlationID: id)
            #expect(values == [inside: [21], outside: [8]])
        } catch {
            Issue.record("Collection failed with \(error)")
        }
    }

    @Test(arguments: [false, true])
    func rejectionIsDistinctFromTimeoutAndCancellation(cancel: Bool) async {
        let id = UUID16(bytes: UUID().uuid)
        let peer = UUID16(bytes: UUID().uuid)
        let runtime: AxolotyRuntime
        let stream: RuntimeEventStream
        let transport = SilentTransport()
        do {
            var builder = try RuntimeBuilder(sourceID: UUID16(bytes: UUID().uuid), namespace: "deadline")
            stream = try builder.events(matching: .correlatedResponse(capability: .resolve, correlationID: id))
            runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        } catch {
            Issue.record("Reader setup failed with \(error)")
            return
        }
        @Sendable func discover() async throws(SensorExample.Failure) {
            let timeout: Duration = cancel ? .seconds(5) : .milliseconds(20)
            _ = try await SensorExample.responses(runtime, id: id, stream: stream, from: [peer], timeout: timeout) {
                .discover(correlationID: $0, payload: Array(#"{"objectTypes":["com.example.Thermometer"]}"#.utf8), timeoutMS: 10_000)
            }
        }
        do {
            do {
                try await discover()
                Issue.record("A stopped reader admitted a request")
            } catch SensorExample.Failure.rejected(.rejected(.notRunning(.stopped))) {}
            try await runtime.start()
            let waiter = Task {
                defer { transport.sent.continuation.finish() }
                try await discover()
            }
            if cancel {
                // Cancel only after the transport has seen the admitted request.
                var sent = transport.sent.stream.makeAsyncIterator()
                #expect(await sent.next() != nil)
                waiter.cancel()
            }
            do {
                try await waiter.value
                Issue.record("A silent transport produced a response")
            } catch SensorExample.Failure.timeout {
                #expect(!cancel)
            } catch SensorExample.Failure.cancelled {
                #expect(cancel)
            }
            let snapshot = await runtime.diagnosticsSnapshot()
            #expect(snapshot.pendingRequests == 0)
            #expect(snapshot.cancelledRequests == 1)
        } catch {
            Issue.record("Unexpected request failure \(error)")
        }
        await runtime.close()
    }
}

private final class SilentTransport: AxolotyRuntimeTransport {
    let capabilities: RuntimeTransportCapabilities = []
    let sent = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
    func start(receive: @escaping @Sendable (RuntimeInboundFrame) -> Void, lastWill: RuntimeTransportLastWill?) async {}
    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async {}
    func perform(_ effect: RuntimeTransportEffect) async { sent.continuation.yield(()) }
    func stop() async {}
}
