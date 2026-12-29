// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@_spi(AxolotyProtocol) import AxolotyWire

extension ProtocolExecutor {
    /// Run before installing any callbacks or starting the transport. The
    /// processor rechecks every concrete send, including replies and refreshes.
    func validatedRouteBudget() throws(AxolotyError) -> ProtocolRouteBudget {
        let limits = definition.capacities
        do {
            let budget = try ProtocolRouteBudget(
                namespaceBytes: definition.namespace.utf8.count, maximumBytes: limits.protocolMaximumTopicBytes
            )
            try budget.validate(limits.protocolCapabilities, profile: wireProfile)
            for handler in definition.registrations.handlers {
                try requireRole(handler.capability)
                if let response = responseFamily(for: handler.capability) { try requireRole(response) }
                if handler.capability == .call, let operation = handler.operation {
                    try budget.check(.call, profile: wireProfile, filterBytes: operation.utf8.count)
                }
            }
            for registration in eventRegistrations {
                for selector in registration.selectors { try validate(selector, budget: budget) }
            }
            if definition.identity != nil || definition.ioEndpointCount > 0 {
                try requireRole(.advertise)
                try requireRole(.deadvertise)
                try checkAnnouncements(budget)
            }
            return budget
        } catch let error as ProtocolRouteError {
            switch error {
            case let .route(role, required, limit):
                throw .invalidConfiguration(
                    option: "protocolMaximumTopicBytes", reason: "\(role) requires \(required) route bytes, local limit \(limit)"
                )
            case let .payload(role, required, limit):
                throw .invalidConfiguration(
                    option: "protocolMaximumPayloadBytes", reason: "\(role) requires \(required) payload bytes, local limit \(limit)"
                )
            default:
                throw .invalidConfiguration(option: "publication", reason: "\(error)")
            }
        } catch let error as AxolotyError {
            throw error
        } catch {
            throw .invalidConfiguration(option: "advertise", reason: "cannot encode lifecycle advertisement")
        }
    }

    private func requireRole(_ role: ProtocolCapability) throws(AxolotyError) {
        guard definition.capacities.protocolCapabilities.contains(role) else {
            throw .invalidConfiguration(option: "protocolCapabilities", reason: "missing local role \(role)")
        }
    }

    private func validate(_ selector: RuntimeEventSelector, budget: ProtocolRouteBudget) throws {
        switch selector {
        case .channel(let identifier):
            try requireRole(.channel)
            try budget.check(.channel, profile: wireProfile, filterBytes: identifier.utf8.count)
        case .advertise: try requireRole(.advertise)
        case .ioActor: try requireRole(.ioValue)
        case .correlatedResponse(let role, _): try requireRole(role)
        case .family(let family):
            for ordinal in 0..<ProtocolCapabilities.coatyCore3Count {
                if let role = ProtocolCapability(rawValue: UInt8(ordinal)), eventFamily(for: role) == family {
                    try requireRole(role)
                }
            }
        }
    }

    private func checkAnnouncements(_ budget: ProtocolRouteBudget) throws {
        // Measure the actual wire images, including the configured lease and
        // epoch, even when the deployment limit is smaller than the encoder.
        if let configuration = definition.presence {
            let announcements = try presenceAnnouncements(
                leaseMS: Int(configuration.leaseMS),
                maximumPayloadBytes: max(WireBufferConfig.maxPayloadSize, frameCodec.maximumPayloadBytes)
            )
            for announcement in announcements { try checkAdvertisement(announcement.envelope, budget: budget) }
            return
        }
        if let identity = definition.identity {
            try checkAdvertisement(RuntimeLifecyclePayload.advertise(identity, profile: wireProfile), budget: budget)
        }
        for endpoint in typedIoState.endpointRegistrations {
            let envelope = try runtimeAdvertisePayload(objectBytes: endpoint.objectBytes, profile: wireProfile)
            try checkAdvertisement(envelope, budget: budget)
        }
    }

    /// Offline operations have yet to reach the processor. Refuse impossible
    /// routes before retaining the operation or acknowledging the queue entry.
    func offlineRejection(_ operation: RuntimeOperation, budget: ProtocolRouteBudget) -> RuntimeRejection? {
        guard definition.capacities.protocolCapabilities.contains(operation.capability) else {
            return .protocol(.unsupportedCapability)
        }
        do {
            if operation.capability == .advertise {
                try checkAdvertisement(operation.payload, budget: budget)
            } else if let name = operation.operationName {
                try budget.check(operation.capability, profile: wireProfile, filterBytes: name.utf8.count)
            }
            return nil
        } catch ProtocolRouteError.invalid(let reason) {
            return .protocol(reason)
        } catch {
            return .capacityExceeded
        }
    }

    private func checkAdvertisement(_ bytes: [UInt8], budget: ProtocolRouteBudget) throws {
        let demand = try bytes.withUnsafeBufferPointer { buffer in
            try budget.checkAdvertisement(ByteSlice(bytes: buffer.baseAddress!, length: buffer.count), codec: frameCodec)
        }
        guard demand <= definition.capacities.dispatch else {
            throw AxolotyError.invalidConfiguration(
                option: "dispatch", reason: "advertise requires \(demand) slots, local limit \(definition.capacities.dispatch)"
            )
        }
    }
}
