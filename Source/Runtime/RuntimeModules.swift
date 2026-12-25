// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyObjectModel
@_spi(AxolotyProtocol) import AxolotyWire

/// Package-only runtime module context used by first-party optional
/// products. The host remains the lifecycle owner; modules may only submit
/// closed one-way operations through this context.
package struct RuntimeModuleContext: Sendable {
    /// The configured runtime namespace.
    public let namespace: String
    /// The runtime's stable source identity.
    public let sourceID: UUID16
    /// Submits one closed one-way operation through the existing executor.
    public let publish: @Sendable (RuntimeOneWayOperation) async -> RuntimeReceipt
    /// Starts one bounded request through the existing executor.
    public let request: @Sendable (RuntimeRequest) async -> RuntimeReceipt
    /// Cancels one outstanding request correlation.
    public let cancelRequest: @Sendable (UUID16) async -> Bool
    /// Emits a structured diagnostic from an optional module.
    public let diagnose: @Sendable (RuntimeDiagnostic) async -> Void

    /// Creates a package-only module context.
    ///
    /// - Parameters:
    ///   - namespace: The configured runtime namespace.
    ///   - sourceID: The runtime's stable source identity.
    ///   - publish: The closed operation submission function.
    ///   - request: The closed request submission function.
    ///   - cancelRequest: The correlation cancellation function.
    ///   - diagnose: The structured diagnostic sink.
    public init(
        namespace: String,
        sourceID: UUID16,
        publish: @escaping @Sendable (RuntimeOneWayOperation) async -> RuntimeReceipt,
        request: @escaping @Sendable (RuntimeRequest) async -> RuntimeReceipt = { _ in .rejected(.notRunning(.closed)) },
        cancelRequest: @escaping @Sendable (UUID16) async -> Bool = { _ in false },
        diagnose: @escaping @Sendable (RuntimeDiagnostic) async -> Void = { _ in }
    ) {
        self.namespace = namespace
        self.sourceID = sourceID
        self.publish = publish
        self.request = request
        self.cancelRequest = cancelRequest
        self.diagnose = diagnose
    }
}

/// Package-only registration for one bounded first-party runtime module.
///
/// Optional products use this seam to attach tasks to the existing runtime
/// lifecycle. It is intentionally SPI-only and is not a general plugin API.
package struct RuntimeModuleRegistration: Sendable {
    let start: @Sendable (RuntimeModuleContext) async -> Void
    let run: @Sendable (RuntimeModuleContext) async -> Void
    let stop: @Sendable (RuntimeModuleContext) async -> Void

    /// Creates a bounded first-party module registration.
    ///
    /// - Parameters:
    ///   - start: Invoked before the module run task starts.
    ///   - run: Invoked for the module's lifetime.
    ///   - stop: Invoked while the runtime is stopping.
    public init(
        start: @escaping @Sendable (RuntimeModuleContext) async -> Void = { _ in },
        run: @escaping @Sendable (RuntimeModuleContext) async -> Void,
        stop: @escaping @Sendable (RuntimeModuleContext) async -> Void = { _ in }
    ) {
        self.start = start
        self.run = run
        self.stop = stop
    }
}

extension RuntimeBuilder {
    /// Registers one bounded first-party module through the package-only
    /// runtime adapter seam.
    ///
    /// - Parameters:
    ///   - registration: The module lifecycle callbacks.
    ///   - key: The stable internal module key.
    /// - Throws: ``AxolotyError`` when the key is invalid, duplicated, or at capacity.
    package mutating func registerRuntimeModule(
        _ registration: RuntimeModuleRegistration,
        key: String
    ) throws {
        try commitRuntimeModule(key: key, registration: registration)
    }

    /// Reserves a private correlation identity for an optional runtime module.
    ///
    /// The identity is derived from the definition nonce and a monotonic ordinal;
    /// callers receive no public correlation registry or lifecycle handle.
    ///
    /// - Returns: A correlation identity reserved within the current builder draft.
    /// - Throws: ``AxolotyError`` if the builder cannot commit the reservation.
    package mutating func reserveRuntimeModuleCorrelationID() throws -> UUID16 {
        return try commit { $0.reserveModuleCorrelationID() }
    }
}

/// Reads a `coaty/3` payload that the runtime already admitted.
///
/// Admission enforced the runtime's configured payload limit, so the reader is
/// bounded by the payload's own length instead of the 2,048-byte default.
///
/// - Parameters:
///   - payload: The complete event payload.
///   - body: Reads the payload. The reader is valid only during this call.
/// - Returns: The value from `body`, or `nil` for an empty payload.
package func withAdmittedPayload<Result>(
    _ payload: [UInt8],
    _ body: (WireReader) throws -> Result?
) rethrows -> Result? {
    try payload.withUnsafeBufferPointer { buffer in
        guard let base = buffer.baseAddress else { return nil }
        let codec = WireCodec(profile: .coaty3JSON, maximumPayloadBytes: buffer.count)
        return try body(codec.reader(bytes: base, length: buffer.count))
    }
}

/// Copies the elements of an array read through ``withAdmittedPayload(_:_:)``.
///
/// - Parameter array: The encoded array.
/// - Returns: The encoded elements, or `nil` when the value is not a valid array.
package func admittedArrayElements(_ array: ByteSlice) -> [[UInt8]]? {
    var elements: [[UInt8]] = []
    do {
        try WireValueReader(array, maximumPayloadBytes: array.length).withArrayElements { elements.append($0.ownedBytes()) }
    } catch {
        return nil
    }
    return elements
}

/// Reads the object identifiers that a Deadvertise payload withdraws.
///
/// - Parameter payload: A Deadvertise payload that the runtime admitted.
/// - Returns: The identifiers that are UUIDs, or `nil` for a malformed payload.
package func withdrawnObjectIDs(_ payload: [UInt8]) -> [ObjectID]? {
    withAdmittedPayload(payload) { reader in
        var ids: [ObjectID] = []
        do throws(WireDecodeError) {
            try reader.readIdentifierElements("objectIds") { id in
                if let id { ids.append(ObjectID(uuid: id)) }
            }
        } catch {
            return nil
        }
        return ids
    }
}

private extension RuntimeBuilder {
    mutating func commitRuntimeModule(key: String, registration: RuntimeModuleRegistration) throws {
        guard !key.isEmpty, key.utf8.count <= 64 else {
            throw AxolotyError.invalidArgument(argument: "key", reason: "runtime module key must contain 1...64 UTF-8 bytes")
        }
        try commit { draft in
            guard !draft.moduleKeys.contains(key) else {
                throw AxolotyError.runtime(code: .capacityExceeded, reason: "runtime module key is already registered")
            }
            guard draft.modules.count < 4 else {
                throw AxolotyError.runtime(code: .capacityExceeded, reason: "runtime module capacity is full")
            }
            draft.moduleKeys.insert(key)
            draft.modules.append(registration)
        }
    }
}

extension ProtocolExecutor {
    func runtimeModuleContext(duringShutdown: Bool = false) -> RuntimeModuleContext {
        RuntimeModuleContext(
            namespace: definition.namespace,
            sourceID: definition.sourceID,
            publish: { [weak self] operation in
                guard let self else {
                    return .rejected(.notRunning(.closed))
                }
                return await self.publish(
                    RuntimeOperation(oneWay: operation, sourceID: self.definition.sourceID),
                    nowMS: monotonicNowMS(),
                    duringModuleShutdown: duringShutdown
                )
            },
            request: { [weak self] request in
                guard let self else {
                    return .rejected(.notRunning(.closed))
                }
                return await self.publish(
                    RuntimeOperation(request: request, sourceID: self.definition.sourceID),
                    nowMS: monotonicNowMS()
                )
            },
            cancelRequest: { [weak self] correlationID in
                guard let self else { return false }
                return await self.cancel(correlationID: correlationID, duringModuleShutdown: duringShutdown)
            },
            diagnose: { [weak self] diagnostic in
                guard let self else { return }
                await self.emit(diagnostic)
            }
        )
    }

    /// Starts the modules in their registration order.
    ///
    /// - Parameter restarting: Whether the modules run already and only their
    ///   `start` is due again after a reconnect.
    /// - Returns: Whether all modules started. `false` means that the runtime was
    ///   stopped meanwhile. The remaining modules are then left alone.
    @discardableResult
    func startRuntimeModules(restarting: Bool = false) async -> Bool {
        let context = runtimeModuleContext()
        if !restarting {
            runtimeModuleTasks.reserveCapacity(definition.registrations.modules.count)
        }
        for registration in definition.registrations.modules {
            guard !runtimeModulesStopped else { return false }
            await registration.start(context)
            guard !runtimeModulesStopped else {
                // The shutdown stopped this module before its start ended.
                await registration.stop(context)
                return false
            }
            guard !restarting else { continue }
            let task = Task { await registration.run(context) }
            runtimeModuleTasks.append(task)
        }
        return true
    }

    func stopRuntimeModules(allowPublications: Bool) async {
        // A module's stop callback can withdraw its publications after the
        // runtime stops accepting work from applications.
        let context = runtimeModuleContext(duringShutdown: allowPublications)
        runtimeModulesStopped = true
        let tasks = runtimeModuleTasks
        for task in tasks { task.cancel() }
        runtimeModuleTasks.removeAll(keepingCapacity: true)
        for registration in definition.registrations.modules {
            await registration.stop(context)
        }
        for task in tasks { await task.value }
    }
}
