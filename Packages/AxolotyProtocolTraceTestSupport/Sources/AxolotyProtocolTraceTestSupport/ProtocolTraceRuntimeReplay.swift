// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
// The shared executable replay keeps its established cross-check path intact.
// swiftlint:disable file_length

import Foundation
import Axoloty
import AxolotyObjectModel
import AxolotyProtocol
import AxolotyStaticRuntime
import AxolotyWire

private func traceEventLevel(_ family: TraceEventFamily) -> String {
    switch family {
    case .advertise, .update: return family.rawValue + ":CoatyObject"
    case .associate, .call, .channel: return family.rawValue + ":trace"
    default: return family.rawValue
    }
}

private func traceOperationName(_ capability: ProtocolCapability) -> ByteSlice? {
    switch capability {
    case .associate, .call, .channel:
        let name: StaticString = "trace"
        return ByteSlice(bytes: name.utf8Start, length: name.utf8CodeUnitCount)
    default:
        return nil
    }
}

/// Carries the result of ``StaticTraceReplayAdapter/runOnLargeStack(_:)``
/// back off the dedicated thread that ran the body.
private final class LargeStackResultBox<Value>: @unchecked Sendable {
    var value: Value?
    var error: Error?
}

private final class RuntimeEventReceiptQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var iterator: AsyncStream<RuntimeEvent>.Iterator

    init(stream: AsyncStream<RuntimeEvent>) {
        iterator = stream.makeAsyncIterator()
    }

    func next() async -> RuntimeEvent? {
        var current = lock.withLock { iterator }
        let event = await current.next()
        lock.withLock { iterator = current }
        return event
    }
}

struct HostTraceReplayAdapter: TraceReplayAdapter {
    /// The wire profile the host runtime composes for this replay.
    var profile: WireProfile = .coaty3JSON
    /// Per-trace payload bytes that replace the JSON fixture text.
    var payloadOverride: @Sendable (ProtocolTrace) -> [Int: [UInt8]] = { _ in [:] }
    /// When false, the replay returns its observed run without asserting the
    /// corpus-authored expected observation. Used to derive a profile reference
    /// run before an exact expected observation exists.
    var assertExpected = true

    func replay(_ trace: ProtocolTrace) async throws -> TraceRun {
        try await RuntimeTraceReplayAdapter(
            profile: profile,
            payloadOverride: payloadOverride,
            assertExpected: assertExpected,
            makeTransport: { HostTraceTransport() }
        ).replay(trace)
    }
}

/// Replays one shared protocol trace using a caller-selected runtime carrier.
///
/// The factory must return a fresh, stopped transport for each replay. The
/// runtime is created and closed inside the adapter, so every trace starts from
/// the corpus state and no carrier metadata enters ``TraceObservation``.
struct RuntimeTraceReplayAdapter: TraceReplayAdapter {
    let makeTransport: @Sendable () throws -> any RuntimeTraceCarrier
    /// The wire profile the host runtime composes for this replay. The carrier
    /// may override it; this value seeds the payload override shape.
    let profile: WireProfile
    /// Per-trace payload bytes that replace the JSON fixture text.
    let payloadOverride: @Sendable (ProtocolTrace) -> [Int: [UInt8]]
    /// When false, skip the expected-observation assertion. See
    /// ``HostTraceReplayAdapter/assertExpected``.
    let assertExpected: Bool

    init(
        profile: WireProfile = .coaty3JSON,
        payloadOverride: @escaping @Sendable (ProtocolTrace) -> [Int: [UInt8]] = { _ in [:] },
        assertExpected: Bool = true,
        makeTransport: @escaping @Sendable () throws -> any RuntimeTraceCarrier
    ) {
        self.profile = profile
        self.payloadOverride = payloadOverride
        self.assertExpected = assertExpected
        self.makeTransport = makeTransport
    }

    func replay(_ trace: ProtocolTrace) async throws -> TraceRun {
        var replay = try HostRuntimeTraceReplay(
            trace: trace,
            transport: makeTransport(),
            wireInputs: TraceWireInputs(
                profile: profile,
                payloadOverride: payloadOverride(trace)
            ),
            assertExpected: assertExpected
        )
        return try await replay.replay()
    }
}

/// The profile-visible route prefix and per-step payload bytes for one replay.
///
/// The trace corpus stores `coaty/3` JSON fixture text in the sealed trace
/// schema. A profile replay may supply the `axoloty/1` CBOR bytes that encode
/// the same step, keyed by `TraceStep.sequence`, together with the matching
/// route prefix. These inputs affect the replay only; they never change the
/// trace schema or its canonical serialization.
private struct TraceWireInputs {
    let profile: WireProfile
    let payloadOverride: [Int: [UInt8]]

    init(profile: WireProfile, payloadOverride: [Int: [UInt8]] = [:]) {
        self.profile = profile
        self.payloadOverride = payloadOverride
    }

    /// The route prefix for this profile's bound topics.
    var routePrefix: String {
        profile == .axoloty1CBOR ? "axoloty/1" : "coaty/3"
    }

    /// The codec the replay's processor reads and writes.
    var codec: WireCodec { WireCodec(profile: profile) }

    /// The payload bytes for one step, preferring an explicit override.
    func payload(for step: TraceStep) -> [UInt8] {
        payloadOverride[step.sequence] ?? Array(step.input.fixturePayload.utf8)
    }

    /// The payload bytes for a JSON literal that the replay derives itself.
    func payload(forJSON json: String) -> [UInt8] {
        profile == .axoloty1CBOR ? TracePayloadCBOR.encode(json) : Array(json.utf8)
    }

    /// Builds the Advertise seed payload for one active trace object.
    ///
    /// The seed advertises a bounded `trace.Object` so a later step can
    /// observe it. The profile's wire writer emits the sealed `coaty/3` JSON
    /// bytes unchanged and a native `axoloty/1` CBOR map otherwise, so a
    /// CBOR-bound replay never hands JSON to its CBOR decoder.
    ///
    /// - Parameters:
    ///   - objectID: The formatted object identity the replay seeds.
    ///   - name: The trace-local object name.
    /// - Returns: The Advertise payload bytes in ``profile``'s encoding.
    /// - Throws: ``WireEncodeError`` if a fixed buffer cannot hold the encoding.
    func seedPayload(objectID: String, name: String) throws(WireEncodeError) -> [UInt8] {
        let objectBytes = try Self.encodeSeedObject(objectID: objectID, name: name, profile: profile)
        var output = [UInt8](repeating: 0, count: 256)
        let length = try output.withUnsafeMutableBufferPointer { buffer throws(WireEncodeError) -> Int in
            guard let baseAddress = buffer.baseAddress else { throw WireEncodeError.bufferOverflow }
            var writer = WireCodec(profile: profile).writer(buffer: baseAddress, capacity: buffer.count)
            try writer.beginObject()
            try objectBytes.withUnsafeBufferPointer { objectBuffer throws(WireEncodeError) in
                guard let objectAddress = objectBuffer.baseAddress else { throw WireEncodeError.invalidValue }
                try writer.writeRawField("object", ByteSlice(bytes: objectAddress, length: objectBuffer.count))
            }
            try writer.endObject()
            return writer.position
        }
        output.removeSubrange(length..<output.count)
        return output
    }

    /// Encodes the advertised object map for ``seedPayload(objectID:name:)``.
    private static func encodeSeedObject(objectID: String, name: String, profile: WireProfile) throws(WireEncodeError) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 256)
        let length = try output.withUnsafeMutableBufferPointer { buffer throws(WireEncodeError) -> Int in
            guard let baseAddress = buffer.baseAddress else { throw WireEncodeError.bufferOverflow }
            var writer = WireCodec(profile: profile).writer(buffer: baseAddress, capacity: buffer.count)
            try writer.beginObject()
            try Self.writeSeedStringField(&writer, "objectId", objectID)
            try writer.writeComma()
            try Self.writeSeedStringField(&writer, "coreType", "CoatyObject")
            try writer.writeComma()
            try Self.writeSeedStringField(&writer, "objectType", "trace.Object")
            try writer.writeComma()
            try Self.writeSeedStringField(&writer, "name", name)
            try writer.endObject()
            return writer.position
        }
        output.removeSubrange(length..<output.count)
        return output
    }

    /// Writes one string-valued seed field from a Swift string.
    private static func writeSeedStringField(_ writer: inout WireWriter, _ key: StaticString, _ value: String) throws(WireEncodeError) {
        let bytes = Array(value.utf8)
        try bytes.withUnsafeBufferPointer { buffer throws(WireEncodeError) in
            guard let baseAddress = buffer.baseAddress else { throw WireEncodeError.invalidValue }
            try writer.writeStringField(key, ByteSlice(bytes: baseAddress, length: buffer.count))
        }
    }
}

struct StaticTraceReplayAdapter: TraceReplayAdapter {
    func replay(_ trace: ProtocolTrace) async throws -> TraceRun {
        try Self.runOnLargeStack {
            var replay = try SharedProtocolTraceReplay<16>(trace: trace)
            var sink = InlineProtocolActionSink<16>()
            var verifier: StaticTraceVerifier<16>? = try StaticTraceVerifier<16>(trace: trace)
            return try replay.replay(trace, sink: &sink, staticVerifier: &verifier)
        }
    }

    /// Runs synchronous static-runtime work on a dedicated thread with a
    /// generous stack.
    ///
    /// `StaticRuntimeESP32C6` (`StaticRuntime<16, 2048>`) embeds its fixed
    /// IO-endpoint table, payload arena, and route storage inline, so a
    /// single value is roughly 85 KB (`MemoryLayout<StaticRuntimeESP32C6>.size`).
    /// That is intentional for the embedded target this preset ships to,
    /// where the runtime lives as a statically-sized value with no heap.
    /// It is fatal here: Swift Testing runs `async` test bodies on the
    /// concurrency pool's worker threads, whose stacks are far smaller than
    /// the process main thread's, and constructing (and copying through
    /// nested initializers) an 85 KB value there overflows the stack guard
    /// page — a SIGBUS in `___chkstk_darwin` inside
    /// `StaticTraceVerifier.init(trace:)`, invisible to test-result parsing
    /// because the process dies before Swift Testing can report anything.
    ///
    /// None of this adapter's work actually suspends, so it is safe to hop
    /// onto a plain `Thread` sized for the value it constructs and block
    /// synchronously for the (sub-millisecond) result instead.
    fileprivate static func runOnLargeStack<Result>(_ body: @escaping @Sendable () throws -> Result) throws -> Result {
        let box = LargeStackResultBox<Result>()
        let semaphore = DispatchSemaphore(value: 0)
        let thread = Thread {
            do {
                box.value = try body()
            } catch {
                box.error = error
            }
            semaphore.signal()
        }
        // StaticRuntimeESP32C6 alone is ~85 KB; 4 MiB leaves ample headroom
        // for its nested initializers plus the surrounding replay/verifier
        // state without depending on how a given host schedules test bodies.
        thread.stackSize = 4 << 20
        thread.start()
        semaphore.wait()
        if let error = box.error { throw error }
        return box.value!
    }
}

/// Replays one trace through the shared processor and the fixed-storage
/// runtime using an explicit wire profile.
///
/// The trace corpus carries `coaty/3` JSON fixture text. `payloadOverride`
/// supplies the per-step `axoloty/1` CBOR bytes that encode the same logical
/// payload. Both the shared processor and the ``StaticRuntimeESP32C6``
/// verifier are composed with that profile's ``WireCodec``, so the adapter
/// proves the static/`axoloty/1`/CBOR leg reaches the same operations, state,
/// and structured rejections as the host/`coaty/3`/JSON leg.
struct ProfileStaticTraceReplayAdapter: TraceReplayAdapter {
    /// The wire profile this adapter binds at composition time.
    let profile: WireProfile
    /// Per-step payload bytes, keyed by ``TraceStep/sequence``.
    let payloadOverride: [Int: [UInt8]]
    /// When false, skip the expected-observation assertion. See
    /// ``HostTraceReplayAdapter/assertExpected``.
    var assertExpected = true

    func replay(_ trace: ProtocolTrace) async throws -> TraceRun {
        try StaticTraceReplayAdapter.runOnLargeStack {
            var replay = try SharedProtocolTraceReplay<16>(
                trace: trace,
                profile: profile,
                payloadOverride: payloadOverride,
                assertExpected: assertExpected
            )
            var sink = InlineProtocolActionSink<16>()
            var verifier: StaticTraceVerifier<16>? = try StaticTraceVerifier<16>(
                trace: trace,
                profile: profile,
                payloadOverride: payloadOverride
            )
            return try replay.replay(trace, sink: &sink, staticVerifier: &verifier)
        }
    }
}

private final class HostTraceTransport: RuntimeTraceCarrier, @unchecked Sendable {
    var capabilities: RuntimeTransportCapabilities { [] }
    private let lock = NSLock()
    private var receive: (@Sendable (RuntimeInboundFrame) -> Void)?

    func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
        lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError) {
        _ = lastWill
        lock.withLock { self.receive = receive }
    }
    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async {}
    func activateProfileInterest(namespace: String) async throws(AxolotyError) { _ = namespace }
    func deactivateProfileInterest(namespace: String) async throws(AxolotyError) { _ = namespace }
    func stop() async {
        lock.withLock { receive = nil }
    }

    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        _ = effect
    }

    func setOutboundEffectsEnabled(_ enabled: Bool) { _ = enabled }

    func inject(_ frame: RuntimeInboundFrame, traceID: String, sequence: Int) async throws {
        _ = traceID
        _ = sequence
        let callback = lock.withLock { receive }
        callback?(frame)
    }

    func classifyRoute(_ route: ByteSlice) -> ProtocolRouteClassification {
        let prefix = Array("external/".utf8)
        guard route.length >= prefix.count else { return .coaty }
        for index in prefix.indices where route.byte(at: index) != prefix[index] { return .coaty }
        return .external
    }
}

private struct HostRuntimeTraceReplay: RuntimeTraceDriver {
    private let trace: ProtocolTrace
    private let runtime: AxolotyRuntime
    private let transport: any RuntimeTraceCarrier
    private let wireInputs: TraceWireInputs
    private let assertExpected: Bool
    private var driverState = TraceState()
    private var driverLabels = TraceLabels()
    private var driverStarted = false
    private var eventReceipts: RuntimeEventReceiptQueue?

    init(
        trace: ProtocolTrace,
        transport: any RuntimeTraceCarrier = HostTraceTransport(),
        wireInputs: TraceWireInputs = TraceWireInputs(profile: .coaty3JSON),
        assertExpected: Bool = true
    ) throws {
        self.trace = trace
        self.transport = transport
        self.wireInputs = wireInputs
        self.assertExpected = assertExpected
        // A non-zero runtime identity is required by the protocol routing-key
        // boundary.  Keeping it deterministic makes host traces reproducible.
        let sourceID = Self.identity("trace-runtime")
        let firstLimits = (trace.setup.first ?? trace.steps.first)?.limits ?? .default
        let capacities = try RuntimeCapacities(
            protocolMaximumPayloadBytes: firstLimits.maximumPayloadBytes,
            protocolMaximumObjects: firstLimits.maximumObjects,
            protocolMaximumPendingCorrelations: firstLimits.maximumPendingCorrelations,
            protocolCapabilities: try SharedProtocolTraceReplay<64>.capabilities(
                (trace.setup.first ?? trace.steps.first)?.capabilities.supportedFamilies ?? TraceEventFamily.allCases
            )
        )
        let definition = try RuntimeBuilder(
            sourceID: sourceID,
            namespace: "trace",
            capacities: capacities
        )
        let sealedDefinition = try definition.finish()
        self.runtime = AxolotyRuntime(definition: sealedDefinition, transport: transport)
        self.driverState = trace.initialState
    }

    mutating func start() async throws {
        eventReceipts = RuntimeEventReceiptQueue(stream: await runtime.events())
        try await runtime.start()
        _ = await runtime.conformanceObservation()
        driverStarted = true
    }

    mutating func apply(_ step: TraceStep) async throws -> TraceObservation {
        if !driverStarted { try await start() }
        guard step.priorState == driverState else {
            throw TraceReplayError.stateMismatch(traceID: trace.id, sequence: step.sequence)
        }
        driverLabels.learn(state: driverState)
        driverLabels.learn(input: step.input)
        let (receipt, projection) = try await applyRuntime(step)
        let observation = Self.observation(receipt: receipt, projection: projection, step: step, labels: driverLabels)
        if observation.rejection == nil { driverState = observation.nextState }
        return observation
    }

    mutating func snapshot() async -> NormalizedProtocolState {
        let projection = await runtime.conformanceObservation().state
        return TraceState(
            activeObjectIDs: projection.activeObjectIDs.map { driverLabels.objectLabel(for: $0) ?? Self.uuidText($0) },
            pendingCorrelationIDs: projection.pendingCorrelationIDs.map { driverLabels.correlationLabel(for: $0) ?? Self.uuidText($0) },
            associationIDs: projection.associationSourceIDs.map { driverLabels.associationLabel(for: $0) ?? Self.uuidText($0) },
            generation: Int(projection.generation)
        )
    }

    mutating func stop() async {
        await runtime.close()
        driverStarted = false
    }

    mutating func replay() async throws -> TraceRun {
        guard trace.schemaVersion == ProtocolTrace.schemaVersion else {
            throw TraceReplayError.schemaVersion(trace.schemaVersion)
        }
        eventReceipts = RuntimeEventReceiptQueue(stream: await runtime.events())
        transport.setOutboundEffectsEnabled(false)
        try await runtime.start()
        _ = await runtime.conformanceObservation()
        var state = trace.initialState
        var labels = TraceLabels()
        var observations: [TraceObservation] = []
        if trace.setup.isEmpty, let firstStep = trace.steps.first {
            try await seed(state: state, time: firstStep.timeMilliseconds, family: firstStep.input.family)
            _ = await runtime.conformanceObservation()
        }
        transport.setOutboundEffectsEnabled(true)
        if !trace.setup.isEmpty {
            for setupStep in trace.setup {
                labels.learn(state: state)
                labels.learn(input: setupStep.input)
                let (receipt, projection) = try await applyRuntime(setupStep)
                let observation = Self.observation(receipt: receipt, projection: projection, step: setupStep, labels: labels)
                if assertExpected {
                    guard observation == setupStep.expected else {
                        await runtime.close()
                        throw TraceReplayError.expectedMismatch(traceID: trace.id, sequence: setupStep.sequence)
                    }
                }
                if observation.rejection == nil { state = observation.nextState }
            }
            _ = await runtime.conformanceObservation()
        }
        for step in trace.steps {
            guard step.priorState == state else {
                await runtime.close()
                throw TraceReplayError.stateMismatch(traceID: trace.id, sequence: step.sequence)
            }
            labels.learn(state: state)
            labels.learn(input: step.input)
            let (receipt, projection) = try await applyRuntime(step)
            let observation = Self.observation(
                receipt: receipt,
                projection: projection,
                step: step,
                labels: labels
            )
            if assertExpected {
                guard observation == step.expected else {
                    await runtime.close()
                    throw TraceReplayError.expectedMismatch(traceID: trace.id, sequence: step.sequence)
                }
            }
            if observation.rejection == nil { state = observation.nextState }
            observations.append(observation)
        }
        await runtime.close()
        return TraceRun(traceID: trace.id, observations: observations)
    }

    private mutating func seed(state: TraceState, time: UInt64, family: TraceEventFamily) async throws {
        for objectID in state.activeObjectIDs {
            let object = Self.identity(objectID)
            let topic = "\(wireInputs.routePrefix)/trace/ADV:CoatyObject/\(Self.uuidText(object))"
            let payload = try wireInputs.seedPayload(objectID: Self.uuidText(object), name: objectID)
            _ = try await injectAndAwaitReceipt(.profile(route: topic, payload: payload, nowMS: UInt32(time)))
        }
        if let correlationID = state.pendingCorrelationIDs.first {
            let correlation = Self.identity(correlationID)
            let payloadJSON: String
            switch family {
            case .resolve: payloadJSON = "{}"
            case .retrieve: payloadJSON = "{}"
            case .complete: payloadJSON = "{\"object\":{\"id\":\"x\",\"coreType\":\"CoatyObject\"}}"
            case .return: payloadJSON = "{\"parameters\":{\"value\":1},\"filter\":null}"
            default: payloadJSON = "{}"
            }
            let payload = wireInputs.payload(forJSON: payloadJSON)
            let request: RuntimeRequest = family == .return
                ? .call(correlationID: correlation, operation: "trace", payload: payload, timeoutMS: 5_000)
                : family == .complete
                    ? .update(correlationID: correlation, payload: payload, timeoutMS: 5_000)
                    : family == .retrieve
                        ? .query(correlationID: correlation, payload: payload, timeoutMS: 5_000)
                        : .discover(correlationID: correlation, payload: payload, timeoutMS: 5_000)
            _ = await runtime.request(request, nowMS: UInt32(time))
            _ = try await nextRuntimeReceipt(sequence: 0)
        }
    }

    private mutating func applyRuntime(_ step: TraceStep) async throws -> (RuntimeReceipt, RuntimeConformanceObservation) {
        let input = step.input
        let payload = wireInputs.payload(for: step)
        let source = Self.identity(input.objectID ?? "trace-source")
        let correlation = input.correlationID.map(Self.identity)
            ?? (SharedProtocolTraceReplay<64>.capability(input.family).isOneWay ? nil : Self.identity("malformed-correlation"))
        let receipt: RuntimeReceipt
        if input.direction == .outbound {
            switch input.family {
            case .advertise: receipt = await runtime.publish(.advertise(payload), nowMS: UInt32(step.timeMilliseconds))
            case .deadvertise: receipt = await runtime.publish(.deadvertise(payload), nowMS: UInt32(step.timeMilliseconds))
            case .channel: receipt = await runtime.publish(.channel(identifier: "trace", payload: payload), nowMS: UInt32(step.timeMilliseconds))
            case .associate: receipt = await runtime.publish(.associateInContext(contextName: "trace", payload: payload), nowMS: UInt32(step.timeMilliseconds))
            case .ioValue: receipt = await runtime.publish(.ioValue(payload), nowMS: UInt32(step.timeMilliseconds))
            case .discover: receipt = await runtime.request(.discover(correlationID: correlation!, payload: payload, timeoutMS: input.deadlineExpired ? 0 : 5_000), nowMS: UInt32(step.timeMilliseconds))
            case .query: receipt = await runtime.request(.query(correlationID: correlation!, payload: payload, timeoutMS: input.deadlineExpired ? 0 : 5_000), nowMS: UInt32(step.timeMilliseconds))
            case .update: receipt = await runtime.request(.update(correlationID: correlation!, payload: payload, timeoutMS: input.deadlineExpired ? 0 : 5_000), nowMS: UInt32(step.timeMilliseconds))
            case .call: receipt = await runtime.request(.call(correlationID: correlation!, operation: "trace", payload: payload, timeoutMS: input.deadlineExpired ? 0 : 5_000), nowMS: UInt32(step.timeMilliseconds))
            case .resolve: receipt = await runtime.respond(.resolve(correlationID: correlation!, payload: payload), nowMS: UInt32(step.timeMilliseconds))
            case .retrieve: receipt = await runtime.respond(.retrieve(correlationID: correlation!, payload: payload), nowMS: UInt32(step.timeMilliseconds))
            case .complete: receipt = await runtime.respond(.complete(correlationID: correlation!, payload: payload), nowMS: UInt32(step.timeMilliseconds))
            case .return: receipt = await runtime.respond(.returnEvent(correlationID: correlation!, payload: payload), nowMS: UInt32(step.timeMilliseconds))
            }
            try await consumeLocalTransition(receipt, sequence: step.sequence)
        } else {
            let correlationText = correlation.map(Self.uuidText)
            let topic = "\(wireInputs.routePrefix)/trace/\(traceEventLevel(input.family))/\(Self.uuidText(source))"
                + (correlationText.map { "/\($0)" } ?? "")
            let frame = RuntimeInboundFrame.profile(
                route: topic,
                payload: payload,
                nowMS: UInt32(step.timeMilliseconds)
            )
            receipt = try await injectAndAwaitReceipt(frame, sequence: step.sequence)
        }
        return (receipt, await runtime.conformanceObservation())
    }

    /// Consumes the transition event that the runtime emits for a local
    /// operation, in addition to the receipt that the operation returns.
    ///
    /// An unconsumed event would settle the next inbound step before the
    /// runtime processes its frame. The runtime emits no event for an
    /// operation that it refuses before the protocol processor runs.
    private mutating func consumeLocalTransition(_ receipt: RuntimeReceipt, sequence: Int) async throws {
        switch receipt {
        case .rejected(.notRunning), .rejected(.malformedPayload), .rejected(.invalidOperationName):
            return
        case .accepted, .ignored, .rejected:
            let emitted = try await nextRuntimeReceipt(sequence: sequence)
            guard emitted == receipt else {
                throw TraceReplayError.missingRuntimeReceipt(traceID: trace.id, sequence: sequence)
            }
        }
    }

    private mutating func injectAndAwaitReceipt(
        _ frame: RuntimeInboundFrame,
        sequence: Int = 0
    ) async throws -> RuntimeReceipt {
        try await transport.inject(frame, traceID: trace.id, sequence: sequence)
        return try await nextRuntimeReceipt(sequence: sequence)
    }

    private mutating func nextRuntimeReceipt(sequence: Int) async throws -> RuntimeReceipt {
        guard let eventReceipts else {
            throw TraceReplayError.missingRuntimeReceipt(traceID: trace.id, sequence: sequence)
        }
        let traceID = trace.id
        let event = try await withThrowingTaskGroup(of: RuntimeEvent?.self) { group in
            group.addTask { await eventReceipts.next() }
            group.addTask {
                try await Task.sleep(for: .seconds(10))
                throw TraceReplayError.missingRuntimeReceipt(traceID: traceID, sequence: sequence)
            }
            guard let result = try await group.next() else {
                throw TraceReplayError.missingRuntimeReceipt(traceID: traceID, sequence: sequence)
            }
            group.cancelAll()
            return result
        }
        guard case let .transition(receipt) = event else {
            throw TraceReplayError.missingRuntimeReceipt(traceID: trace.id, sequence: sequence)
        }
        return receipt
    }

    private static func observation(
        receipt: RuntimeReceipt,
        projection: RuntimeConformanceObservation,
        step: TraceStep,
        labels: TraceLabels
    ) -> TraceObservation {
        let state = TraceState(
            activeObjectIDs: projection.state.activeObjectIDs.map { labels.objectLabel(for: $0) ?? uuidText($0) },
            pendingCorrelationIDs: projection.state.pendingCorrelationIDs.map { labels.correlationLabel(for: $0) ?? uuidText($0) },
            associationIDs: projection.state.associationSourceIDs.map { labels.associationLabel(for: $0) ?? uuidText($0) },
            generation: Int(projection.state.generation)
        )
        switch receipt {
        case .accepted:
            return TraceObservation(
                actions: projection.actions.compactMap { action in
                    switch action {
                    case .publish(let value): return TraceAction(kind: "publish", family: SharedProtocolTraceReplay<64>.traceFamily(value.routingKey.capability), correlationID: value.routingKey.correlationID.map { labels.correlationLabel(for: $0) ?? uuidText($0) }, route: routeName(value.target), payload: value.payload)
                    case .deliver(let value): return TraceAction(kind: "deliver", family: SharedProtocolTraceReplay<64>.traceFamily(value.routingKey.capability), correlationID: value.routingKey.correlationID.map { labels.correlationLabel(for: $0) ?? uuidText($0) }, route: routeName(value.routeClassification), payload: value.payload)
                    case .associationChanged(let value): return TraceAction(kind: "deliver", family: SharedProtocolTraceReplay<64>.traceFamily(value.delivery.routingKey.capability), correlationID: value.delivery.routingKey.correlationID.map { labels.correlationLabel(for: $0) ?? uuidText($0) }, route: routeName(value.routeClassification), payload: value.delivery.payload)
                    case .externalRouteActivated, .externalRouteDeactivated: return nil
                    }
                },
                rejection: nil,
                nextState: state
            )
        case .ignored:
            return TraceObservation(actions: [], rejection: nil, nextState: state)
        case .rejected(let rejection):
            let code: TraceRejectionCode
            switch rejection {
            case .capacityExceeded: code = step.input.payloadBytes > step.limits.maximumPayloadBytes ? .payloadTooLarge : .saturated
            case .malformedFrame, .malformedPayload, .invalidOperationName: code = .malformed
            case .protocol(let value): code = SharedProtocolTraceReplay<64>.traceCode(value)
            case .notRunning: code = .malformed
            case .staleTransport: code = .malformed
            }
            return TraceObservation(actions: [], rejection: TraceRejection(code: code, reason: SharedProtocolTraceReplay<64>.reason(code)), nextState: state)
        }
    }

    private static func routeName(_ classification: ProtocolRouteClassification) -> String {
        classification == .external ? "external" : "profile"
    }

    private static func routeName(_ target: OwnedProtocolPublishTarget) -> String {
        switch target {
        case .profile: return "profile"
        case .associationRoute(_, let kind): return routeName(kind)
        }
    }

    private static func identity(_ value: String) -> UUID16 {
        var hash: UInt32 = 2_166_136_261
        for byte in value.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        return UUID16(bytes: (
            UInt8(truncatingIfNeeded: hash >> 24), UInt8(truncatingIfNeeded: hash >> 16),
            UInt8(truncatingIfNeeded: hash >> 8), UInt8(truncatingIfNeeded: hash),
            0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 1
        ))
    }

    private static func uuidText(_ id: UUID16) -> String {
        let bytes = id.bytes
        return String(format: "%02x%02x%02x%02x-0000-4000-8000-000000000001", bytes.0, bytes.1, bytes.2, bytes.3)
    }
}

private protocol TraceReplaySink: ~Copyable, ProtocolActionSink {
    var count: Int { get }
    subscript(index: Int) -> BorrowedProtocolAction? { get }
    mutating func removeAll()
}

extension InlineProtocolActionSink: TraceReplaySink {}
extension ReusableProtocolActionSink: TraceReplaySink {}

private struct TraceLabels {
    var objects: [(UUID16, String)] = []
    var correlations: [(UUID16, String)] = []
    var associations: [(UUID16, String)] = []

    mutating func learn(state: TraceState) {
        for value in state.activeObjectIDs { objects.append((Self.identity(value), value)) }
        for value in state.pendingCorrelationIDs { correlations.append((Self.identity(value), value)) }
    }

    mutating func learn(input: TraceInput) {
        if let objectID = input.objectID { objects.append((Self.identity(objectID), objectID)) }
        if let correlationID = input.correlationID { correlations.append((Self.identity(correlationID), correlationID)) }
        guard input.family == .associate else { return }
        let bytes = Array(input.fixturePayload.utf8)
        bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            let reader = WireReader(bytes: base, length: buffer.count)
            if let event = try? AssociateWireData(from: reader), let label = input.objectID {
                associations.append((event.ioSourceId, label))
            }
        }
    }

    func objectLabel(for id: UUID16) -> String? { objects.last { $0.0 == id }?.1 }
    func correlationLabel(for id: UUID16) -> String? { correlations.last { $0.0 == id }?.1 }
    func associationLabel(for id: UUID16) -> String? { associations.last { $0.0 == id }?.1 }

    private static func identity(_ value: String) -> UUID16 {
        var hash: UInt32 = 2_166_136_261
        for byte in value.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        let b0 = UInt8(truncatingIfNeeded: hash >> 24), b1 = UInt8(truncatingIfNeeded: hash >> 16), b2 = UInt8(truncatingIfNeeded: hash >> 8), b3 = UInt8(truncatingIfNeeded: hash)
        return UUID16(bytes: (b0, b1, b2, b3, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 1))
    }
}

/// The static adapter uses the fixed-runtime replay below; the host adapter
/// above enters the production ``AxolotyRuntime`` seam. The shared processor
/// replay remains the static reference implementation used by the embedded
/// profile verifier.
private struct SharedProtocolTraceReplay<let capacity: Int>: ~Copyable {
    private var processor: ProtocolProcessor<capacity>
    private let wireInputs: TraceWireInputs
    private let assertExpected: Bool

    init(
        trace: ProtocolTrace,
        profile: WireProfile = .coaty3JSON,
        payloadOverride: [Int: [UInt8]] = [:],
        assertExpected: Bool = true
    ) throws {
        let wireInputs = TraceWireInputs(profile: profile, payloadOverride: payloadOverride)
        self.wireInputs = wireInputs
        self.assertExpected = assertExpected
        guard let firstStep = trace.setup.first ?? trace.steps.first else {
            self.processor = ProtocolProcessor<capacity>(wireCodec: wireInputs.codec)
            return
        }
        self.processor = ProtocolProcessor<capacity>(
            capabilities: try Self.capabilities(firstStep.capabilities.supportedFamilies),
            wireCodec: wireInputs.codec,
            maximumPayloadBytes: firstStep.limits.maximumPayloadBytes,
            maximumObjects: firstStep.limits.maximumObjects,
            maximumPendingCorrelations: firstStep.limits.maximumPendingCorrelations
        )
    }

    mutating func replay<S: ~Copyable & TraceReplaySink>(
        _ trace: ProtocolTrace,
        sink: inout S
    ) throws -> TraceRun {
        var staticVerifier: StaticTraceVerifier<capacity>?
        return try replay(trace, sink: &sink, staticVerifier: &staticVerifier)
    }

    mutating func replay<S: ~Copyable & TraceReplaySink>(
        _ trace: ProtocolTrace,
        sink: inout S,
        staticVerifier: inout StaticTraceVerifier<capacity>?
    ) throws -> TraceRun {
        guard trace.schemaVersion == ProtocolTrace.schemaVersion else { throw TraceReplayError.schemaVersion(trace.schemaVersion) }
        var state = trace.initialState
        var observations: [TraceObservation] = []
        var labels = TraceLabels()
        var projection = ProtocolFixedStateSnapshot<capacity>()
        var seeded = false
        let seedStep = trace.setup.first ?? trace.steps.first
        if let seedStep {
            labels.learn(state: state)
            for objectID in state.activeObjectIDs {
                try Self.seedObject(objectID, wireInputs: wireInputs, processor: &processor, sink: &sink, time: seedStep.timeMilliseconds)
                sink.removeAll()
            }
            if let correlationID = state.pendingCorrelationIDs.first {
                let request = Self.requestSeed(for: seedStep.input.family, profile: wireInputs.profile)
                try Self.withBorrowedPayload(request.payload) { payload in
                    let operation = try ProtocolLocalOperation(
                        capability: request.capability,
                        sourceID: Self.identity("trace-requester"),
                        correlationID: Self.identity(correlationID),
                        payload: payload,
                        requestTimeoutMS: 5_000,
                        operationName: traceOperationName(request.capability)
                    )
                    _ = processor.processOutbound(
                        operation,
                        nowMS: UInt32(seedStep.timeMilliseconds),
                        sink: &sink
                    )
                    sink.removeAll()
                }
            }
            if staticVerifier != nil {
                try staticVerifier!.seed(state: state, time: seedStep.timeMilliseconds)
            }
            seeded = true
        }
        for setupStep in trace.setup {
            guard setupStep.priorState == state else { throw TraceReplayError.stateMismatch(traceID: trace.id, sequence: setupStep.sequence) }
            labels.learn(input: setupStep.input)
            let (outcome, ownedActions) = try Self.process(setupStep, wireInputs: wireInputs, processor: &processor, sink: &sink)
            processor.copyState(into: &projection)
            let generation = processor.state.generation
            let observation = Self.observation(for: outcome, step: setupStep, projection: projection, generation: generation, actions: ownedActions, labels: labels)
            if assertExpected {
                guard observation == setupStep.expected else { throw TraceReplayError.expectedMismatch(traceID: trace.id, sequence: setupStep.sequence) }
            }
            if staticVerifier != nil {
                let staticObservation = try staticVerifier!.process(step: setupStep, labels: labels)
                guard staticObservation == observation else {
                    throw TraceReplayError.expectedMismatch(traceID: trace.id, sequence: setupStep.sequence)
                }
            }
            if observation.rejection == nil { state = observation.nextState }
            sink.removeAll()
        }
        for step in trace.steps {
            guard step.priorState == state else { throw TraceReplayError.stateMismatch(traceID: trace.id, sequence: step.sequence) }
            labels.learn(state: state)
            labels.learn(input: step.input)
            if !seeded {
                // Materialize initial state once through the production
                // Interface; later steps exercise the same processor state.
                for objectID in state.activeObjectIDs {
                    try Self.seedObject(objectID, wireInputs: wireInputs, processor: &processor, sink: &sink, time: step.timeMilliseconds)
                    sink.removeAll()
                }
                if let correlationID = state.pendingCorrelationIDs.first {
                    let request = Self.requestSeed(for: trace.steps.first?.input.family ?? .resolve, profile: wireInputs.profile)
                    try Self.withBorrowedPayload(request.payload) { payload in
                        let operation = try ProtocolLocalOperation(
                            capability: request.capability,
                            sourceID: Self.identity("trace-requester"),
                            correlationID: Self.identity(correlationID),
                            payload: payload,
                            requestTimeoutMS: 5_000,
                            operationName: traceOperationName(request.capability)
                        )
                        _ = processor.processOutbound(
                            operation,
                            nowMS: UInt32(step.timeMilliseconds),
                            sink: &sink
                        )
                        sink.removeAll()
                    }
                }
                if staticVerifier != nil { try staticVerifier!.seed(state: state, time: step.timeMilliseconds) }
                seeded = true
            }
            let (outcome, ownedActions) = try Self.process(step, wireInputs: wireInputs, processor: &processor, sink: &sink)
            processor.copyState(into: &projection)
            let generation = processor.state.generation
            let observation = Self.observation(for: outcome, step: step, projection: projection, generation: generation, actions: ownedActions, labels: labels)
            if assertExpected {
                guard observation == step.expected else { throw TraceReplayError.expectedMismatch(traceID: trace.id, sequence: step.sequence) }
            }
            if staticVerifier != nil {
                let staticObservation = try staticVerifier!.process(step: step, labels: labels)
                guard staticObservation == observation else {
                    throw TraceReplayError.expectedMismatch(traceID: trace.id, sequence: step.sequence)
                }
            }
            if observation.rejection == nil { state = observation.nextState }
            observations.append(observation)
            sink.removeAll()
        }
        return TraceRun(traceID: trace.id, observations: observations)
    }

    fileprivate static func seedObject<S: ~Copyable & ProtocolActionSink>(_ name: String, wireInputs: TraceWireInputs, processor: inout ProtocolProcessor<capacity>, sink: inout S, time: UInt64) throws {
        let object = Self.identity(name)
        let topic = "\(wireInputs.routePrefix)/trace/ADV:CoatyObject/\(Self.uuidText(object))"
        // Seed through the same validated Advertise path as the trace step.
        // The profile's wire writer keeps the sealed `coaty/3` JSON bytes and
        // gives the `axoloty/1` leg a native CBOR object rather than JSON.
        let payload = try wireInputs.seedPayload(objectID: Self.uuidText(object), name: name)
        try Self.withBorrowed(topic: topic, payload: payload) { frame in
            _ = processor.processInbound(.profile(frame), nowMS: UInt32(time), sink: &sink)
        }
    }

    fileprivate static func process<S: ~Copyable & TraceReplaySink>(_ step: TraceStep, wireInputs: TraceWireInputs, processor: inout ProtocolProcessor<capacity>, sink: inout S) throws -> (ProtocolProcessOutcome, [OwnedProtocolAction]) {
        let input = step.input
        let source = Self.identity(input.objectID ?? "trace-source")
        let capabilityValue = Self.capability(input.family)
        // Malformed payload traces must still carry a syntactically valid
        // response topic; otherwise frame construction fails before the
        // processor can record the intended payload rejection.
        let correlation = input.correlationID.map(Self.identity)
            ?? (capabilityValue.isOneWay ? nil : Self.identity("malformed-correlation"))
        let code = traceEventLevel(input.family)
        let correlationText = correlation.map(Self.uuidText)
        let topic = "\(wireInputs.routePrefix)/trace/\(code)/\(Self.uuidText(source))" + (correlationText.map { "/\($0)" } ?? "")
        let payloadBytes = wireInputs.payload(for: step)
        if input.direction == .outbound {
            return try Self.withBorrowedPayload(payloadBytes) { payload in
                let operation = try ProtocolLocalOperation(
                    capability: capabilityValue, sourceID: source, correlationID: correlation,
                    payload: payload,
                    requestTimeoutMS: input.deadlineExpired ? 0 : (correlation == nil ? nil : 5_000),
                    operationName: traceOperationName(capabilityValue)
                )
                let outcome = processor.processOutbound(operation, nowMS: UInt32(step.timeMilliseconds), sink: &sink)
                return (outcome, Self.copyActions(sink))
            }
        }
        return try Self.withBorrowed(topic: topic, payload: payloadBytes) { frame in
            let classifier = TraceClassifier(classification: input.routeClassification == .external ? .external : (input.routeClassification == .coaty ? .coaty : .coaty))
            let outcome = processor.processInbound(.profile(frame), nowMS: UInt32(step.timeMilliseconds), classifier: classifier, sink: &sink)
            return (outcome, Self.copyActions(sink))
        }
    }

    fileprivate static func copyActions<S: ~Copyable & TraceReplaySink>(_ sink: borrowing S) -> [OwnedProtocolAction] {
        var actions: [OwnedProtocolAction] = []
        actions.reserveCapacity(sink.count)
        for index in 0..<sink.count {
            guard let action = sink[index] else { continue }
            actions.append(action.owned())
        }
        return actions
    }

    fileprivate static func observation(for outcome: ProtocolProcessOutcome, step: TraceStep, projection: borrowing ProtocolFixedStateSnapshot<capacity>, generation: UInt32, actions ownedActions: [OwnedProtocolAction], labels: borrowing TraceLabels) -> TraceObservation {
        let nextState = Self.snapshot(projection, generation: generation, labels: labels)
        switch outcome {
        case .accepted:
            var actions: [TraceAction] = []
            for ownedAction in ownedActions {
                let kind: String
                let routingKey: ProtocolRoutingKey
                switch ownedAction {
                case .publish(let publication):
                    kind = "publish"
                    routingKey = publication.routingKey
                case .deliver(let delivery):
                    kind = "deliver"
                    routingKey = delivery.routingKey
                case .associationChanged(let transition):
                    kind = "deliver"
                    routingKey = transition.delivery.routingKey
                case .externalRouteActivated, .externalRouteDeactivated:
                    kind = "deliver"
                    continue
                }
                actions.append(TraceAction(
                    kind: kind,
                    family: Self.traceFamily(routingKey.capability),
                    correlationID: routingKey.correlationID.map { labels.correlationLabel(for: $0) ?? Self.uuidText($0) },
                    route: Self.routeName(ownedAction),
                    payload: Self.payload(ownedAction)
                ))
            }
            return TraceObservation(actions: actions, rejection: nil, nextState: nextState)
        case .ignored:
            return TraceObservation(actions: [], rejection: nil, nextState: nextState)
        case .rejected(let code):
            let traceCode: TraceRejectionCode = code == .capacityExceeded && step.input.payloadBytes > step.limits.maximumPayloadBytes ? .payloadTooLarge : Self.traceCode(code)
            return TraceObservation(actions: [], rejection: TraceRejection(code: traceCode, reason: Self.reason(traceCode)), nextState: nextState)
        }
    }

    private static func routeName(_ action: OwnedProtocolAction) -> String {
        switch action {
        case .publish(let value):
            switch value.target {
            case .profile: return "profile"
            case .associationRoute(_, let kind): return kind == .external ? "external" : "profile"
            }
        case .deliver(let value): return value.routeClassification == .external ? "external" : "profile"
        case .associationChanged(let value): return value.routeClassification == .external ? "external" : "profile"
        case .externalRouteActivated, .externalRouteDeactivated: return "external"
        }
    }

    private static func payload(_ action: OwnedProtocolAction) -> [UInt8]? {
        switch action {
        case .publish(let value): return value.payload
        case .deliver(let value): return value.payload
        case .associationChanged(let value): return value.delivery.payload
        case .externalRouteActivated, .externalRouteDeactivated: return nil
        }
    }

    private struct TraceClassifier: ProtocolRouteClassifier, Sendable {
        let classification: ProtocolRouteClassification
        func classify(_: ByteSlice) -> ProtocolRouteClassification { classification }
    }

    private static func withBorrowed<R>(topic: String, payload: String, _ body: (BorrowedProtocolFrame) throws -> R) throws -> R {
        let topicBytes = Array(topic.utf8); let payloadBytes = Array(payload.utf8)
        return try topicBytes.withUnsafeBufferPointer { topicBuffer in
            try payloadBytes.withUnsafeBufferPointer { payloadBuffer in
                let view = TopicView(topicBytes: topicBuffer.baseAddress!, length: topicBuffer.count)
                let slice = payloadBuffer.baseAddress.map { ByteSlice(bytes: $0, length: payloadBuffer.count) } ?? .empty
                return try body(try BorrowedProtocolFrame(topic: view, payload: slice))
            }
        }
    }
    private static func withBorrowed<R>(topic: String, payload: [UInt8], _ body: (BorrowedProtocolFrame) throws -> R) throws -> R {
        let topicBytes = Array(topic.utf8)
        return try topicBytes.withUnsafeBufferPointer { topicBuffer in
            try payload.withUnsafeBufferPointer { payloadBuffer in
                let view = TopicView(topicBytes: topicBuffer.baseAddress!, length: topicBuffer.count)
                let slice = payloadBuffer.baseAddress.map { ByteSlice(bytes: $0, length: payloadBuffer.count) } ?? .empty
                return try body(try BorrowedProtocolFrame(topic: view, payload: slice))
            }
        }
    }
    private static func withBorrowedPayload<R>(_ payload: String, _ body: (ByteSlice) throws -> R) throws -> R {
        let bytes = Array(payload.utf8)
        return try bytes.withUnsafeBufferPointer { buffer in
            let slice = buffer.baseAddress.map { ByteSlice(bytes: $0, length: buffer.count) } ?? .empty
            return try body(slice)
        }
    }
    private static func withBorrowedPayload<R>(_ payload: [UInt8], _ body: (ByteSlice) throws -> R) throws -> R {
        try payload.withUnsafeBufferPointer { buffer in
            let slice = buffer.baseAddress.map { ByteSlice(bytes: $0, length: buffer.count) } ?? .empty
            return try body(slice)
        }
    }
    private static func requestSeed(for responseFamily: TraceEventFamily, profile: WireProfile) -> (capability: ProtocolCapability, payload: [UInt8]) {
        // The CBOR bytes encode the same logical request as the JSON text.
        // Seeding runs through the production Interface, which validates the
        // payload with the composed codec, so the seed must use the profile's
        // encoding rather than reusing the JSON fixture text.
        switch responseFamily {
        case .resolve: return (.discover, Self.seedBytes("{}", cbor: [0xA0], profile: profile))
        case .retrieve: return (.query, Self.seedBytes("{}", cbor: [0xA0], profile: profile))
        case .complete: return (.update, Self.seedBytes(
            "{\"object\":{\"id\":\"x\",\"coreType\":\"CoatyObject\"}}",
            cbor: [
                0xA1,
                0x66, 0x6F, 0x62, 0x6A, 0x65, 0x63, 0x74,
                0xA2, 0x62, 0x69, 0x64, 0x61, 0x78,
                0x68, 0x63, 0x6F, 0x72, 0x65, 0x54, 0x79, 0x70, 0x65,
                0x6B, 0x43, 0x6F, 0x61, 0x74, 0x79, 0x4F, 0x62, 0x6A, 0x65, 0x63, 0x74
            ],
            profile: profile
        ))
        case .return: return (.call, Self.seedBytes(
            "{\"parameters\":{\"value\":1},\"filter\":null}",
            cbor: [
                0xA2,
                0x6A, 0x70, 0x61, 0x72, 0x61, 0x6D, 0x65, 0x74, 0x65, 0x72, 0x73,
                0xA1, 0x65, 0x76, 0x61, 0x6C, 0x75, 0x65, 0x01,
                0x66, 0x66, 0x69, 0x6C, 0x74, 0x65, 0x72, 0xF6
            ],
            profile: profile
        ))
        default: return (.discover, Self.seedBytes("{}", cbor: [0xA0], profile: profile))
        }
    }

    private static func seedBytes(_ json: String, cbor: [UInt8], profile: WireProfile) -> [UInt8] {
        profile == .axoloty1CBOR ? cbor : Array(json.utf8)
    }
    fileprivate static func capability(_ family: TraceEventFamily) -> ProtocolCapability {
        switch family { case .advertise: return .advertise; case .deadvertise: return .deadvertise; case .channel: return .channel; case .associate: return .associate; case .ioValue: return .ioValue; case .discover: return .discover; case .resolve: return .resolve; case .query: return .query; case .retrieve: return .retrieve; case .update: return .update; case .complete: return .complete; case .call: return .call; case .return: return .returnEvent }
    }
    fileprivate static func traceFamily(_ capability: ProtocolCapability) -> TraceEventFamily {
        switch capability { case .advertise: return .advertise; case .deadvertise: return .deadvertise; case .channel: return .channel; case .associate: return .associate; case .ioValue: return .ioValue; case .discover: return .discover; case .resolve: return .resolve; case .query: return .query; case .retrieve: return .retrieve; case .update: return .update; case .complete: return .complete; case .call: return .call; case .returnEvent: return .return }
    }

    fileprivate static func capabilities(_ families: [TraceEventFamily]) throws -> ProtocolCapabilities {
        var rawValue: UInt16 = 0
        for family in families {
            rawValue |= UInt16(1) << UInt16(Self.capability(family).rawValue)
        }
        return try ProtocolCapabilities(rawValue: rawValue)
    }
    private static func identity(_ value: String) -> UUID16 {
        var hash: UInt32 = 2_166_136_261
        for byte in value.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        let b0 = UInt8(truncatingIfNeeded: hash >> 24), b1 = UInt8(truncatingIfNeeded: hash >> 16), b2 = UInt8(truncatingIfNeeded: hash >> 8), b3 = UInt8(truncatingIfNeeded: hash)
        return UUID16(bytes: (b0, b1, b2, b3, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 1))
    }
    private static func uuidText(_ id: UUID16) -> String {
        let b = id.bytes
        return String(format: "%02x%02x%02x%02x-0000-4000-8000-000000000001", b.0, b.1, b.2, b.3)
    }

    fileprivate static func snapshot(_ state: borrowing ProtocolFixedStateSnapshot<capacity>, generation: UInt32, labels: borrowing TraceLabels) -> TraceState {
        TraceState(
            activeObjectIDs: (0..<state.activeObjectCount).compactMap { index in
                guard let id = state.activeObjectIDs[index] else { return nil }
                return labels.objectLabel(for: id) ?? Self.uuidText(id)
            },
            pendingCorrelationIDs: (0..<state.pendingCorrelationCount).compactMap { index in
                guard let id = state.pendingCorrelationIDs[index] else { return nil }
                return labels.correlationLabel(for: id) ?? Self.uuidText(id)
            },
            associationIDs: (0..<state.associationCount).compactMap { index in
                guard let id = state.associationSourceIDs[index] else { return nil }
                return labels.associationLabel(for: id) ?? Self.uuidText(id)
            },
            generation: Int(generation)
        )
    }

    fileprivate static func traceCode(_ code: ProtocolError.Code) -> TraceRejectionCode {
        switch code { case .malformedFrame, .malformedPayload, .invalidCorrelation, .invalidEndpoint: return .malformed; case .unsupportedCapability: return .unsupported; case .capacityExceeded: return .saturated; case .duplicate: return .duplicate; case .deadlineExpired: return .deadlineExpired; case .correlationMismatch: return .correlationMismatch; case .externalRouteMismatch: return .externalRouteMismatch; case .borrowedValueEscaped: return .malformed }
    }
    fileprivate static func reason(_ code: TraceRejectionCode) -> String {
        switch code { case .payloadTooLarge: return "payload exceeds bounded trace workspace"; case .malformed: return "fixture is marked malformed"; case .deadlineExpired: return "operation deadline has elapsed"; case .unsupported: return "family is outside the runtime capability set"; case .duplicate: return "object is already active"; case .saturated: return "object table is at capacity"; case .correlationMismatch: return "response correlation is not pending"; case .externalRouteMismatch: return "external route flag does not match the binding route" }
    }
}

/// Drives the real fixed-storage runtime alongside the host trace replay.
///
/// The host adapter remains the observation producer, while this verifier
/// executes every seed and trace step through ``StaticRuntimeESP32C6`` and
/// compares the copied action/state/rejection projection before the trace can
/// pass. This keeps the equality assertion honest without making borrowed
/// static-runtime values escape their synchronous drain scope.
private struct StaticTraceVerifier<let traceCapacity: Int>: ~Copyable {
    private var runtime: StaticRuntimeESP32C6
    private let firstFamily: TraceEventFamily
    private let wireInputs: TraceWireInputs

    init(
        trace: ProtocolTrace,
        profile: WireProfile = .coaty3JSON,
        payloadOverride: [Int: [UInt8]] = [:]
    ) throws {
        let wireInputs = TraceWireInputs(profile: profile, payloadOverride: payloadOverride)
        self.wireInputs = wireInputs
        let firstStep = trace.setup.first ?? trace.steps.first
        firstFamily = firstStep?.input.family ?? .resolve
        let capabilities = try SharedProtocolTraceReplay<traceCapacity>.capabilities(
            firstStep?.capabilities.supportedFamilies ?? TraceEventFamily.allCases
        )
        runtime = StaticRuntimeESP32C6(
            definition: try StaticRuntimeDefinition(
                registryID: ObjectID(uuid: Self.identity("trace-static-registry")),
                capabilities: capabilities,
                maximumObjects: firstStep?.limits.maximumObjects ?? 16,
                maximumPendingCorrelations: firstStep?.limits.maximumPendingCorrelations ?? 16,
                wireCodec: wireInputs.codec
            ),
            routeClassifier: ExactProtocolRouteClassifier(externalRoute: "external/wire-compat-v1/io-external-1")
        )
    }

    mutating func seed(state: TraceState, time: UInt64) throws {
        for objectID in state.activeObjectIDs {
            try seedObject(objectID, time: time)
        }
        if let correlationID = state.pendingCorrelationIDs.first {
            let request = Self.requestSeed(for: firstFamily, profile: wireInputs.profile)
            try Self.withBorrowedPayload(request.payload) { payload in
                let operation = try ProtocolLocalOperation(
                    capability: request.capability,
                    sourceID: Self.identity("trace-requester"),
                    correlationID: Self.identity(correlationID),
                    payload: payload,
                    requestTimeoutMS: 5_000,
                    operationName: traceOperationName(request.capability)
                )
                _ = runtime.send(operation, nowMS: UInt32(time))
                _ = drainOwned()
            }
        }
    }

    fileprivate mutating func process(
        step: TraceStep,
        labels: borrowing TraceLabels
    ) throws -> TraceObservation {
        let (outcome, actions) = try processStep(step)
        var projection = ProtocolFixedStateSnapshot<16>()
        runtime.copyState(into: &projection)
        let nextState = SharedProtocolTraceReplay<16>.snapshot(
            projection,
            generation: runtime.state.generation,
            labels: labels
        )
        switch outcome {
        case .accepted:
            return TraceObservation(
                actions: actions.compactMap { action in
                    switch action {
                    case .publish(let publication):
                        return TraceAction(
                            kind: "publish",
                            family: SharedProtocolTraceReplay<traceCapacity>.traceFamily(publication.routingKey.capability),
                            correlationID: publication.routingKey.correlationID.map {
                                labels.correlationLabel(for: $0) ?? Self.uuidText($0)
                            },
                            route: Self.routeName(publication),
                            payload: publication.payload
                        )
                    case .deliver(let delivery):
                        return TraceAction(
                            kind: "deliver",
                            family: SharedProtocolTraceReplay<traceCapacity>.traceFamily(delivery.routingKey.capability),
                            correlationID: delivery.routingKey.correlationID.map {
                                labels.correlationLabel(for: $0) ?? Self.uuidText($0)
                            },
                            route: Self.routeName(delivery),
                            payload: delivery.payload
                        )
                    case .associationChanged(let transition):
                        return TraceAction(
                            kind: "deliver",
                            family: SharedProtocolTraceReplay<traceCapacity>.traceFamily(transition.delivery.routingKey.capability),
                            correlationID: transition.delivery.routingKey.correlationID.map {
                                labels.correlationLabel(for: $0) ?? Self.uuidText($0)
                            },
                            route: Self.routeName(transition),
                            payload: transition.delivery.payload
                        )
                    case .externalRouteActivated, .externalRouteDeactivated:
                        return nil
                    }
                },
                rejection: nil,
                nextState: nextState
            )
        case .ignored:
            return TraceObservation(actions: [], rejection: nil, nextState: nextState)
        case .rejected(let code):
            let traceCode = step.input.payloadBytes > step.limits.maximumPayloadBytes
                && code == .capacityExceeded ? TraceRejectionCode.payloadTooLarge
                : SharedProtocolTraceReplay<traceCapacity>.traceCode(code)
            return TraceObservation(
                actions: [],
                rejection: TraceRejection(code: traceCode, reason: SharedProtocolTraceReplay<traceCapacity>.reason(traceCode)),
                nextState: nextState
            )
        }
    }

    private mutating func seedObject(_ name: String, time: UInt64) throws {
        let object = Self.identity(name)
        let topic = "\(wireInputs.routePrefix)/trace/ADV:CoatyObject/\(Self.uuidText(object))"
        let payload = try wireInputs.seedPayload(objectID: Self.uuidText(object), name: name)
        _ = try Self.withBorrowed(topic: topic, payload: payload) { frame in
            runtime.receive(frame, nowMS: UInt32(time))
        }
        _ = drainOwned()
    }

    private mutating func processStep(_ step: TraceStep) throws -> (ProtocolProcessOutcome, [OwnedProtocolAction]) {
        let input = step.input
        let source = Self.identity(input.objectID ?? "trace-source")
        let capability = SharedProtocolTraceReplay<traceCapacity>.capability(input.family)
        let correlation = input.correlationID.map(Self.identity)
            ?? (capability.isOneWay ? nil : Self.identity("malformed-correlation"))
        let topic = "\(wireInputs.routePrefix)/trace/\(traceEventLevel(input.family))/\(Self.uuidText(source))"
            + (correlation.map { "/\(Self.uuidText($0))" } ?? "")
        let payloadBytes = wireInputs.payload(for: step)
        let outcome: ProtocolProcessOutcome
        if input.direction == .outbound {
            outcome = try Self.withBorrowedPayload(payloadBytes) { payload in
                let operation = try ProtocolLocalOperation(
                    capability: capability,
                    sourceID: source,
                    correlationID: correlation,
                    payload: payload,
                    requestTimeoutMS: input.deadlineExpired ? 0 : (correlation == nil ? nil : 5_000),
                    operationName: traceOperationName(capability)
                )
                return runtime.send(operation, nowMS: UInt32(step.timeMilliseconds))
            }
        } else {
            outcome = try Self.withBorrowed(topic: topic, payload: payloadBytes) { frame in
                let classifier = StaticTraceClassifier(
                    classification: input.routeClassification == .external ? .external : .coaty
                )
                return runtime.receive(
                    frame,
                    nowMS: UInt32(step.timeMilliseconds),
                    classifier: classifier
                )
            }
        }
        return (outcome, drainOwned())
    }

    private mutating func drainOwned() -> [OwnedProtocolAction] {
        var actions: [OwnedProtocolAction] = []
        runtime.drain { action in actions.append(action.owned()) }
        return actions
    }

    private static func routeName(_ publication: OwnedProtocolPublication) -> String {
        switch publication.target {
        case .profile: return "profile"
        case .associationRoute(_, let kind): return kind == .external ? "external" : "profile"
        }
    }

    private static func routeName(_ delivery: OwnedProtocolDelivery) -> String {
        delivery.routeClassification == .external ? "external" : "profile"
    }

    private static func routeName(_ transition: OwnedIoAssociationTransition) -> String {
        transition.routeClassification == .external ? "external" : "profile"
    }

    private struct StaticTraceClassifier: ProtocolRouteClassifier, Sendable {
        let classification: ProtocolRouteClassification
        func classify(_: ByteSlice) -> ProtocolRouteClassification { classification }
    }

    private static func withBorrowed<R>(topic: String, payload: String, _ body: (BorrowedProtocolFrame) throws -> R) throws -> R {
        let topicBytes = Array(topic.utf8)
        let payloadBytes = Array(payload.utf8)
        return try topicBytes.withUnsafeBufferPointer { topicBuffer in
            try payloadBytes.withUnsafeBufferPointer { payloadBuffer in
                let view = TopicView(topicBytes: topicBuffer.baseAddress!, length: topicBuffer.count)
                let slice = payloadBuffer.baseAddress.map { ByteSlice(bytes: $0, length: payloadBuffer.count) } ?? .empty
                return try body(try BorrowedProtocolFrame(
                    topic: view,
                    payload: slice
                ))
            }
        }
    }

    private static func withBorrowed<R>(topic: String, payload: [UInt8], _ body: (BorrowedProtocolFrame) throws -> R) throws -> R {
        let topicBytes = Array(topic.utf8)
        return try topicBytes.withUnsafeBufferPointer { topicBuffer in
            try payload.withUnsafeBufferPointer { payloadBuffer in
                let view = TopicView(topicBytes: topicBuffer.baseAddress!, length: topicBuffer.count)
                let slice = payloadBuffer.baseAddress.map { ByteSlice(bytes: $0, length: payloadBuffer.count) } ?? .empty
                return try body(try BorrowedProtocolFrame(
                    topic: view,
                    payload: slice
                ))
            }
        }
    }

    private static func withBorrowedPayload<R>(_ payload: String, _ body: (ByteSlice) throws -> R) throws -> R {
        let bytes = Array(payload.utf8)
        return try bytes.withUnsafeBufferPointer { buffer in
            let slice = buffer.baseAddress.map { ByteSlice(bytes: $0, length: buffer.count) } ?? .empty
            return try body(slice)
        }
    }

    private static func withBorrowedPayload<R>(_ payload: [UInt8], _ body: (ByteSlice) throws -> R) throws -> R {
        try payload.withUnsafeBufferPointer { buffer in
            let slice = buffer.baseAddress.map { ByteSlice(bytes: $0, length: buffer.count) } ?? .empty
            return try body(slice)
        }
    }

    private static func requestSeed(for family: TraceEventFamily, profile: WireProfile) -> (capability: ProtocolCapability, payload: [UInt8]) {
        switch family {
        case .resolve: return (.discover, Self.seedBytes("{}", cbor: [0xA0], profile: profile))
        case .retrieve: return (.query, Self.seedBytes("{}", cbor: [0xA0], profile: profile))
        case .complete: return (.update, Self.seedBytes(
            "{\"object\":{\"id\":\"x\",\"coreType\":\"CoatyObject\"}}",
            cbor: [
                0xA1,
                0x66, 0x6F, 0x62, 0x6A, 0x65, 0x63, 0x74,
                0xA2, 0x62, 0x69, 0x64, 0x61, 0x78,
                0x68, 0x63, 0x6F, 0x72, 0x65, 0x54, 0x79, 0x70, 0x65,
                0x6B, 0x43, 0x6F, 0x61, 0x74, 0x79, 0x4F, 0x62, 0x6A, 0x65, 0x63, 0x74
            ],
            profile: profile
        ))
        case .return: return (.call, Self.seedBytes(
            "{\"parameters\":{\"value\":1},\"filter\":null}",
            cbor: [
                0xA2,
                0x6A, 0x70, 0x61, 0x72, 0x61, 0x6D, 0x65, 0x74, 0x65, 0x72, 0x73,
                0xA1, 0x65, 0x76, 0x61, 0x6C, 0x75, 0x65, 0x01,
                0x66, 0x66, 0x69, 0x6C, 0x74, 0x65, 0x72, 0xF6
            ],
            profile: profile
        ))
        default: return (.discover, Self.seedBytes("{}", cbor: [0xA0], profile: profile))
        }
    }

    private static func seedBytes(_ json: String, cbor: [UInt8], profile: WireProfile) -> [UInt8] {
        profile == .axoloty1CBOR ? cbor : Array(json.utf8)
    }

    private static func identity(_ value: String) -> UUID16 {
        var hash: UInt32 = 2_166_136_261
        for byte in value.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        return UUID16(bytes: (
            UInt8(truncatingIfNeeded: hash >> 24),
            UInt8(truncatingIfNeeded: hash >> 16),
            UInt8(truncatingIfNeeded: hash >> 8),
            UInt8(truncatingIfNeeded: hash), 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 1
        ))
    }

    private static func uuidText(_ id: UUID16) -> String {
        let bytes = id.bytes
        return String(format: "%02x%02x%02x%02x-0000-4000-8000-000000000001", bytes.0, bytes.1, bytes.2, bytes.3)
    }
}

/// A one-step static-runtime driver used by the same executable trace
/// contract. All borrowed action values are copied inside `process` before
/// this driver returns to its caller.
private struct StaticRuntimeTraceDriver: ~Copyable, RuntimeTraceDriver {
    private var verifier: StaticTraceVerifier<16>
    private var state: TraceState
    private var labels = TraceLabels()
    private var started = false
    private var seeded = false
    private let traceID: String
    private let seedTime: UInt64?

    init(trace: ProtocolTrace) throws {
        self.verifier = try StaticTraceVerifier<16>(trace: trace)
        self.state = trace.initialState
        self.traceID = trace.id
        self.seedTime = (trace.setup.first ?? trace.steps.first)?.timeMilliseconds
    }

    mutating func start() async throws {
        if !seeded, let seedTime {
            try verifier.seed(state: state, time: seedTime)
            seeded = true
        }
        started = true
    }

    mutating func apply(_ step: TraceStep) async throws -> TraceObservation {
        if !started { try await start() }
        guard step.priorState == state else {
            throw TraceReplayError.stateMismatch(traceID: traceID, sequence: step.sequence)
        }
        labels.learn(state: state)
        labels.learn(input: step.input)
        let observation = try verifier.process(step: step, labels: labels)
        if observation.rejection == nil { state = observation.nextState }
        return observation
    }

    mutating func snapshot() async -> NormalizedProtocolState { state }

    mutating func stop() async { started = false }
}

enum ProtocolTraceCanonicalEncoding {
    static func data(for traces: [ProtocolTrace]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(traces)
    }
}
