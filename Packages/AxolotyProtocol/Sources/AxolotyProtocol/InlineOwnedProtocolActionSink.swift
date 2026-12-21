// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire

/// A fixed inline action sink that owns every byte until synchronous drain.
///
/// Action metadata and short selectors are copied per slot. Payload and route
/// bytes are retained in separate bounded arenas and reused when a fan-out
/// batch references equal bytes.
/// ``visit(at:_:)`` materializes borrowed views only for the duration of its nonescaping body.
/// This makes the sink suitable for runtimes that return to their caller
/// between protocol processing and action delivery.
public struct InlineOwnedProtocolActionSink<let capacity: Int, let payloadCapacity: Int>: ~Copyable, ProtocolActionSink {
    private var storage = InlineOwnedActionStorage<capacity, payloadCapacity, 0, 0>()

    /// Creates an empty owning action sink.
    public init() {}

    /// Number of actions currently retained by the sink.
    public var count: Int { storage.count }
    /// Maximum unique primary-payload bytes retained between drains.
    public var maximumPayloadBytes: Int { storage.maximumPayloadBytes }
    /// Maximum unique topic and route bytes retained between drains.
    public var maximumRouteBytes: Int { ProtocolBufferConfig.maxRetainedRouteBytes }
    /// Number of unreserved action slots.
    public var remainingCapacity: Int { storage.remainingCapacity }

    /// Reserves a complete atomic operation.
    /// - Parameter actionCount: Number of actions the processor will append.
    /// - Returns: Whether all requested slots were reserved.
    public mutating func preflight(actionCount: Int) -> Bool {
        storage.preflight(actionCount: actionCount)
    }

    /// Deep-copies a preflighted action, rolling back the batch on failure.
    /// - Parameter action: The action whose bytes remain caller-owned.
    /// - Returns: Whether the complete action was copied.
    public mutating func append(_ action: BorrowedProtocolAction) -> Bool {
        storage.append(action)
    }

    /// Visits one action through call-scoped borrowed views.
    /// - Parameters:
    ///   - index: Zero-based retained action index.
    ///   - body: Nonescaping visitor. All views expire when it returns.
    /// - Returns: Whether the index identified a retained action.
    public borrowing func visit(at index: Int, _ body: (BorrowedProtocolAction) -> Void) -> Bool {
        storage.visit(at: index, body)
    }

    /// Removes all retained actions and outstanding reservations.
    public mutating func removeAll() { storage.removeAll() }
}

/// Backing storage shared with the static runtime. Swift value generics
/// require separate inline banks for the trigger and the extra lifecycle
/// actions. The standalone sink specializes both additional banks to zero.
@_spi(AxolotyRuntimeAdapter)
public struct InlineOwnedActionStorage<
    let capacity: Int, let payloadCapacity: Int, let extra: Int, let trigger: Int
>: ~Copyable, ProtocolActionSink {
    private var additional: InlineArray<extra, InlineOwnedProtocolActionSlot?>
    private var triggerSlots: InlineArray<trigger, InlineOwnedProtocolActionSlot?>
    private var releaseRoutes: InlineArray<extra, ProtocolRouteStorage>
    private var slotCount: Int { capacity + extra + trigger }

    private subscript(index: Int) -> InlineOwnedProtocolActionSlot? {
        get {
            if index < capacity { return slots[index] }
            if index < capacity + extra { return additional[index - capacity] }
            return triggerSlots[index - capacity - extra]
        }
        set {
            if index < capacity { slots[index] = newValue }
            else if index < capacity + extra { additional[index - capacity] = newValue }
            else { triggerSlots[index - capacity - extra] = newValue }
        }
    }

    private var slots: InlineArray<capacity, InlineOwnedProtocolActionSlot?>
    private var payloads: InlineArray<payloadCapacity, UInt8>
    private var routes: ProtocolRetainedRouteStorage
    private var payloadBytesUsed: Int
    private var routeBytesUsed: Int
    private var used: Int
    private var reserved: Int
    private var batchStartUsed: Int
    private var batchPayloadBytesUsed: Int
    private var batchRouteBytesUsed: Int

    /// Creates an empty owning action sink.
    public init() {
        slots = InlineArray(repeating: nil)
        additional = InlineArray(repeating: nil)
        triggerSlots = InlineArray(repeating: nil)
        releaseRoutes = InlineArray(repeating: ProtocolRouteStorage(repeating: 0))
        payloads = InlineArray(repeating: 0)
        routes = ProtocolRetainedRouteStorage(repeating: 0)
        payloadBytesUsed = 0
        routeBytesUsed = 0
        used = 0
        reserved = 0
        batchStartUsed = 0
        batchPayloadBytesUsed = 0
        batchRouteBytesUsed = 0
    }

    /// Number of actions currently retained by the sink.
    public var count: Int { used }
    /// Maximum unique primary-payload bytes retained between drains.
    public var maximumPayloadBytes: Int { payloadCapacity }

    /// Number of unreserved action slots.
    public var remainingCapacity: Int { slotCount - used - reserved }

    /// Reserves the complete action count for one atomic processor operation.
    ///
    /// - Parameter actionCount: Number of protocol-valid actions that will be
    ///   appended by the operation.
    /// - Returns: `true` when every action slot is reserved. A failed
    ///   reservation leaves the sink unchanged.
    public mutating func preflight(actionCount: Int) -> Bool {
        guard reserved == 0, actionCount >= 0,
              actionCount <= slotCount - used else { return false }
        batchStartUsed = used
        batchPayloadBytesUsed = payloadBytesUsed
        batchRouteBytesUsed = routeBytesUsed
        reserved = actionCount
        return true
    }

    /// Deep-copies one preflighted action into the next inline slot.
    ///
    /// - Parameter action: A protocol-valid action whose borrowed bytes remain
    ///   caller-owned.
    /// - Returns: `true` when the complete action was copied. Invalid byte
    ///   bounds or a missing reservation leave retained slots unchanged. A
    ///   failed append rolls back every action admitted by the current
    ///   preflight, including its retained bytes.
    public mutating func append(_ action: BorrowedProtocolAction) -> Bool {
        guard reserved > 0 else { return false }
        guard used < slotCount,
              var slot = InlineOwnedProtocolActionSlot(copying: action) else {
            rollbackBatch()
            return false
        }
        // Lifecycle headroom does not expand ordinary publication fan-out.
        if case .publish = action, used - batchStartUsed >= capacity {
            rollbackBatch()
            return false
        }
        if let payload = Self.payload(of: action) {
            guard let retained = retainPayload(payload) else {
                rollbackBatch()
                return false
            }
            slot.setPrimary(offset: retained.offset, length: retained.length)
        }
        if let secondary = Self.secondaryBytes(of: action) {
            guard let retained = retainRoute(secondary) else {
                rollbackBatch()
                return false
            }
            slot.setSecondary(offset: retained.offset, length: retained.length)
        }
        switch action {
        case .externalRouteActivated(let transition), .externalRouteDeactivated(let transition):
            guard let retained = retainRoute(transition.route, lifecycle: true) else {
                rollbackBatch()
                return false
            }
            slot.setSecondary(offset: retained.offset, length: retained.length)
        case .publish(let publication):
            switch publication.target {
            case .profile(let filter, _):
                if filter != nil {
                    let retained = publication.withDecodedFilter { $0.flatMap { retainRoute($0) } }
                    guard let retained else {
                        rollbackBatch()
                        return false
                    }
                    slot.setSecondary(offset: retained.offset, length: retained.length)
                }
            case .associationRoute(let route, _):
                guard let retained = retainRoute(route) else {
                    rollbackBatch()
                    return false
                }
                slot.setSecondary(offset: retained.offset, length: retained.length)
            }
        case .deliver, .associationChanged:
            break
        }
        if case .associationChanged(let transition) = action, let route = transition.route {
            let retained: (offset: Int, length: Int)?
            if let secondary = Self.secondaryBytes(of: action), Self.equal(secondary, route) {
                retained = (slot.secondaryOffset, slot.secondaryLength)
            } else {
                retained = retainRoute(route, lifecycle: true)
            }
            guard let retained else {
                rollbackBatch()
                return false
            }
            slot.setQuaternary(offset: retained.offset, length: retained.length)
        }
        self[used] = slot
        used += 1
        reserved -= 1
        return true
    }

    private mutating func rollbackBatch() {
        for index in batchStartUsed..<used { self[index] = nil }
        used = batchStartUsed
        payloadBytesUsed = batchPayloadBytesUsed
        routeBytesUsed = batchRouteBytesUsed
        reserved = 0
    }

    /// Visits one retained action through call-scoped borrowed views.
    ///
    /// - Parameters:
    ///   - index: Zero-based retained action index.
    ///   - body: Nonescaping visitor. The action and every byte slice become
    ///     invalid when this call returns.
    /// - Returns: `true` when `index` identified a retained action.
    public borrowing func visit(
        at index: Int,
        _ body: (BorrowedProtocolAction) -> Void
    ) -> Bool {
        guard index >= 0, index < used, let slot = self[index] else {
            return false
        }
        withUnsafeBytes(of: payloads) { payloadBytes in
            withUnsafeBytes(of: routes) { routeBytes in
                withUnsafeBytes(of: releaseRoutes) { releaseBytes in
                    slot.visit(primaryBytes: payloadBytes, routeBytes: routeBytes, releaseBytes: releaseBytes, body)
                }
            }
        }
        return true
    }

    /// Removes all retained actions and outstanding reservations.
    public mutating func removeAll() {
        for index in 0..<used { self[index] = nil }
        used = 0
        reserved = 0
        payloadBytesUsed = 0
        routeBytesUsed = 0
        batchStartUsed = 0
        batchPayloadBytesUsed = 0
        batchRouteBytesUsed = 0
    }

    private mutating func retainPayload(_ bytes: ByteSlice) -> (offset: Int, length: Int)? {
        guard bytes.length >= 0, bytes.length <= payloadCapacity else { return nil }
        if bytes.length == 0 { return (0, 0) }

        for index in 0..<used {
            guard let slot = self[index], slot.primaryLength == bytes.length else { continue }
            var equal = true
            for byteIndex in 0..<bytes.length where
                payloads[slot.primaryOffset + byteIndex] != bytes.byte(at: byteIndex)
            {
                equal = false
                break
            }
            if equal { return (slot.primaryOffset, slot.primaryLength) }
        }

        guard bytes.length <= payloadCapacity - payloadBytesUsed else { return nil }
        let offset = payloadBytesUsed
        for index in 0..<bytes.length {
            payloads[offset + index] = bytes.byte(at: index) ?? 0
        }
        payloadBytesUsed += bytes.length
        return (offset, bytes.length)
    }

    private mutating func retainRoute(_ bytes: ByteSlice) -> (offset: Int, length: Int)? {
        guard bytes.length > 0,
              bytes.length <= ProtocolBufferConfig.maxRouteBytes else { return nil }

        for index in 0..<used {
            guard let slot = self[index] else { continue }
            if routeEquals(bytes, offset: slot.secondaryOffset, length: slot.secondaryLength) {
                return (slot.secondaryOffset, slot.secondaryLength)
            }
            if routeEquals(bytes, offset: slot.quaternaryOffset, length: slot.quaternaryLength) {
                return (slot.quaternaryOffset, slot.quaternaryLength)
            }
        }

        guard bytes.length <= ProtocolBufferConfig.maxRetainedRouteBytes - routeBytesUsed else {
            return nil
        }
        let offset = routeBytesUsed
        for index in 0..<bytes.length {
            routes[offset + index] = bytes.byte(at: index) ?? 0
        }
        routeBytesUsed += bytes.length
        return (offset, bytes.length)
    }

    private mutating func retainRoute(
        _ snapshot: BorrowedProtocolRouteSnapshot,
        lifecycle: Bool = false
    ) -> (offset: Int, length: Int)? {
        guard snapshot.length > 0,
              snapshot.length <= ProtocolBufferConfig.maxRouteBytes else { return nil }
        for index in 0..<used {
            guard let slot = self[index] else { continue }
            if routeEquals(snapshot, offset: slot.secondaryOffset, length: slot.secondaryLength) {
                return (slot.secondaryOffset, slot.secondaryLength)
            }
            if routeEquals(snapshot, offset: slot.quaternaryOffset, length: slot.quaternaryLength) {
                return (slot.quaternaryOffset, slot.quaternaryLength)
            }
        }
        let limit = ProtocolBufferConfig.maxRetainedRouteBytes
        if snapshot.length > limit - routeBytesUsed {
            // Keep each snapshot contiguous. A release has at most one unique
            // route per row. Its deactivation and report share the same bytes.
            let offset = max(routeBytesUsed, limit) - limit
            guard lifecycle, snapshot.length <= extra * ProtocolBufferConfig.maxRouteBytes - offset else {
                return nil
            }
            withUnsafeMutableBytes(of: &releaseRoutes) { bytes in
                for index in 0..<snapshot.length { bytes[offset + index] = snapshot.byte(at: index) ?? 0 }
            }
            routeBytesUsed = limit + offset + snapshot.length
            return (limit + offset, snapshot.length)
        }
        let offset = routeBytesUsed
        for index in 0..<snapshot.length {
            routes[offset + index] = snapshot.byte(at: index) ?? 0
        }
        routeBytesUsed += snapshot.length
        return (offset, snapshot.length)
    }

    private borrowing func routeEquals(
        _ bytes: ByteSlice,
        offset: Int,
        length: Int
    ) -> Bool {
        guard length == bytes.length, offset < ProtocolBufferConfig.maxRetainedRouteBytes else { return false }
        for index in 0..<length where routes[offset + index] != bytes.byte(at: index) {
            return false
        }
        return true
    }

    private borrowing func routeEquals(
        _ snapshot: BorrowedProtocolRouteSnapshot,
        offset: Int,
        length: Int
    ) -> Bool {
        guard length == snapshot.length else { return false }
        if offset >= ProtocolBufferConfig.maxRetainedRouteBytes {
            let start = offset - ProtocolBufferConfig.maxRetainedRouteBytes
            return withUnsafeBytes(of: releaseRoutes) { bytes in
                for index in 0..<length where bytes[start + index] != snapshot.byte(at: index) { return false }
                return true
            }
        }
        for index in 0..<length where routes[offset + index] != snapshot.byte(at: index) {
            return false
        }
        return true
    }

    private static func payload(of action: BorrowedProtocolAction) -> ByteSlice? {
        switch action {
        case .deliver(let delivery): delivery.payload
        case .publish(let publication): publication.payload
        case .associationChanged(let transition): transition.delivery.payload
        case .externalRouteActivated, .externalRouteDeactivated: nil
        }
    }

    private static func secondaryBytes(of action: BorrowedProtocolAction) -> ByteSlice? {
        switch action {
        case .deliver(let delivery): return delivery.topic
        case .publish: return nil
        case .associationChanged(let transition): return transition.delivery.topic
        case .externalRouteActivated, .externalRouteDeactivated: return nil
        }
    }

    private static func equal(_ lhs: ByteSlice, _ rhs: BorrowedProtocolRouteSnapshot) -> Bool {
        guard lhs.length == rhs.length else { return false }
        for index in 0..<lhs.length where lhs.byte(at: index) != rhs.byte(at: index) {
            return false
        }
        return true
    }
}

private enum InlineOwnedProtocolActionKind: UInt8 {
    case deliver
    case publish
    case associationChanged
    case externalRouteActivated
    case externalRouteDeactivated
}

private enum InlineOwnedDeliveryKeyKind: UInt8 {
    case capability
    case advertiseFilter
    case channel
    case ioActor
    case correlated
}

private enum InlineOwnedPublishTargetKind: UInt8 {
    case profile
    case associationRoute
}

private struct InlineOwnedProtocolActionSlot {
    private var kind: InlineOwnedProtocolActionKind
    private var routingKey: ProtocolRoutingKey?
    private var deliveryKeyKind: InlineOwnedDeliveryKeyKind
    private var deliveryCapability: ProtocolCapability?
    private var deliveryIdentity: UUID16
    private var routeClassification: ProtocolRouteClassification
    private var topicPresent: Bool
    private var publishTargetKind: InlineOwnedPublishTargetKind
    private var filterKind: ProtocolEventTypeFilterKind
    private var applicationDelivery: Bool
    private var sourceID: UUID16
    private var actorID: UUID16
    private var associationChange: ProtocolIoAssociationChange
    private var associationRoutePresent: Bool
    private var associationRouteClassification: ProtocolRouteClassification = .unrelated
    private(set) var primaryOffset: Int
    private(set) var primaryLength: Int
    private(set) var secondaryOffset: Int
    private(set) var secondaryLength: Int
    private var tertiaryLength: Int
    private(set) var quaternaryOffset: Int
    private(set) var quaternaryLength: Int
    private var tertiary: InlineArray<128, UInt8>

    init?(copying action: BorrowedProtocolAction) {
        kind = .deliver
        routingKey = nil
        deliveryKeyKind = .capability
        deliveryCapability = nil
        deliveryIdentity = .zero
        routeClassification = .unrelated
        topicPresent = false
        publishTargetKind = .profile
        filterKind = .direct
        applicationDelivery = false
        sourceID = .zero
        actorID = .zero
        associationChange = .established
        associationRoutePresent = false
        primaryOffset = 0
        primaryLength = 0
        secondaryOffset = 0
        secondaryLength = 0
        tertiaryLength = 0
        quaternaryOffset = 0
        quaternaryLength = 0
        tertiary = InlineArray(repeating: 0)

        switch action {
        case .deliver(let delivery):
            kind = .deliver
            guard copy(delivery: delivery) else { return nil }
        case .publish(let publication):
            kind = .publish
            routingKey = publication.routingKey
            applicationDelivery = publication.isApplicationDelivery
            switch publication.target {
            case .profile(let filter, let kind):
                publishTargetKind = .profile
                filterKind = kind
                topicPresent = filter != nil
            case .associationRoute(let route, let classification):
                publishTargetKind = .associationRoute
                routeClassification = classification
                guard route.length > 0,
                      route.length <= ProtocolBufferConfig.maxRouteBytes else { return nil }
            }
        case .associationChanged(let transition):
            kind = .associationChanged
            sourceID = transition.sourceID
            actorID = transition.actorID
            associationChange = transition.change
            associationRouteClassification = transition.routeClassification
            guard copy(delivery: transition.delivery) else { return nil }
            if let route = transition.route {
                guard route.length <= ProtocolBufferConfig.maxRouteBytes else { return nil }
                associationRoutePresent = true
            }
        case .externalRouteActivated(let transition):
            kind = .externalRouteActivated
            sourceID = transition.sourceID
            actorID = transition.actorID
            guard transition.route.length > 0,
                  transition.route.length <= ProtocolBufferConfig.maxRouteBytes else { return nil }
        case .externalRouteDeactivated(let transition):
            kind = .externalRouteDeactivated
            sourceID = transition.sourceID
            actorID = transition.actorID
            guard transition.route.length > 0,
                  transition.route.length <= ProtocolBufferConfig.maxRouteBytes else { return nil }
        }
    }

    mutating func setPrimary(offset: Int, length: Int) {
        primaryOffset = offset
        primaryLength = length
    }

    mutating func setSecondary(offset: Int, length: Int) {
        secondaryOffset = offset
        secondaryLength = length
    }

    mutating func setQuaternary(offset: Int, length: Int) {
        quaternaryOffset = offset
        quaternaryLength = length
    }

    borrowing func visit(
        primaryBytes: UnsafeRawBufferPointer,
        routeBytes: UnsafeRawBufferPointer,
        releaseBytes: UnsafeRawBufferPointer,
        _ body: (BorrowedProtocolAction) -> Void
    ) {
        let snapshot = copy self
        withUnsafeBytes(of: snapshot.tertiary) { tertiaryBytes in
            let primarySlice = Self.slice(
                primaryBytes,
                offset: snapshot.primaryOffset,
                length: snapshot.primaryLength
            )
            func routeSlice(offset: Int, length: Int) -> ByteSlice {
                let limit = ProtocolBufferConfig.maxRetainedRouteBytes
                if offset >= limit { return Self.slice(releaseBytes, offset: offset - limit, length: length) }
                return Self.slice(routeBytes, offset: offset, length: length)
            }
            let secondarySlice = routeSlice(offset: snapshot.secondaryOffset, length: snapshot.secondaryLength)
            let tertiarySlice = Self.slice(tertiaryBytes, length: snapshot.tertiaryLength)
            let quaternarySlice = routeSlice(offset: snapshot.quaternaryOffset, length: snapshot.quaternaryLength)
            body(snapshot.materialize(
                primary: primarySlice,
                secondary: secondarySlice,
                tertiary: tertiarySlice,
                quaternary: quaternarySlice
            ))
        }
    }

    private mutating func copy(delivery: BorrowedProtocolDelivery) -> Bool {
        routingKey = delivery.routingKey
        routeClassification = delivery.routeClassification
        if let topic = delivery.topic {
            guard topic.length <= ProtocolBufferConfig.maxRouteBytes else { return false }
            topicPresent = true
        }
        switch delivery.deliveryKey {
        case .capability(let capability):
            deliveryKeyKind = .capability
            deliveryCapability = capability
        case .advertiseFilter(let filter):
            deliveryKeyKind = .advertiseFilter
            guard Self.copy(filter, into: &tertiary, length: &tertiaryLength) else {
                return false
            }
        case .channel(let channel):
            deliveryKeyKind = .channel
            guard Self.copy(channel, into: &tertiary, length: &tertiaryLength) else {
                return false
            }
        case .ioActor(let actor):
            deliveryKeyKind = .ioActor
            deliveryIdentity = actor
        case .correlated(let capability, let correlation):
            deliveryKeyKind = .correlated
            deliveryCapability = capability
            deliveryIdentity = correlation
        }
        return true
    }

    private borrowing func materialize(
        primary: ByteSlice,
        secondary: ByteSlice,
        tertiary: ByteSlice,
        quaternary: ByteSlice
    ) -> BorrowedProtocolAction {
        switch kind {
        case .deliver:
            return .deliver(materializeDelivery(
                payload: primary,
                topic: secondary,
                selector: tertiary
            ))
        case .publish:
            let target: BorrowedProtocolPublishTarget
            switch publishTargetKind {
            case .profile:
                target = .profile(
                    eventTypeFilter: topicPresent ? secondary : nil,
                    filterKind: filterKind
                )
            case .associationRoute:
                // `secondary` is a nonescaping view into this call's own
                // retained byte arena (see `visit(at:_:)`), so snapshotting
                // it here is safe: the snapshot's storage is copied, not
                // pointer-borrowed, and the source view never needs to
                // outlive this materialization.
                target = .associationRoute(route: BorrowedProtocolRouteSnapshot(slice: secondary)!, kind: routeClassification)
            }
            return .publish(BorrowedProtocolPublication(
                routingKey: routingKey!,
                target: target,
                payload: primary,
                isApplicationDelivery: applicationDelivery
            ))
        case .associationChanged:
            let route = associationRoutePresent
                ? BorrowedProtocolRouteSnapshot(slice: quaternary)
                : nil
            return .associationChanged(BorrowedIoAssociationTransition(
                delivery: materializeDelivery(
                    payload: primary,
                    topic: secondary,
                    selector: tertiary
                ),
                sourceID: sourceID,
                actorID: actorID,
                change: associationChange,
                route: route,
                routeClassification: associationRouteClassification
            ))
        case .externalRouteActivated:
            return .externalRouteActivated(BorrowedExternalRouteTransition(
                sourceID: sourceID,
                actorID: actorID,
                route: secondary
            ))
        case .externalRouteDeactivated:
            return .externalRouteDeactivated(BorrowedExternalRouteTransition(
                sourceID: sourceID,
                actorID: actorID,
                route: secondary
            ))
        }
    }

    private borrowing func materializeDelivery(
        payload: ByteSlice,
        topic: ByteSlice,
        selector: ByteSlice
    ) -> BorrowedProtocolDelivery {
        let key: BorrowedProtocolDeliveryKey
        switch deliveryKeyKind {
        case .capability:
            key = .capability(deliveryCapability!)
        case .advertiseFilter:
            key = .advertiseFilter(selector)
        case .channel:
            key = .channel(selector)
        case .ioActor:
            key = .ioActor(deliveryIdentity)
        case .correlated:
            key = .correlated(deliveryCapability!, deliveryIdentity)
        }
        return BorrowedProtocolDelivery(
            routingKey: routingKey!,
            deliveryKey: key,
            routeClassification: routeClassification,
            topic: topicPresent ? topic : nil,
            payload: payload
        )
    }

    private static func copy<let byteCapacity: Int>(
        _ bytes: ByteSlice,
        into storage: inout InlineArray<byteCapacity, UInt8>,
        length: inout Int
    ) -> Bool {
        guard bytes.length >= 0, bytes.length <= byteCapacity else { return false }
        for index in 0..<bytes.length { storage[index] = bytes.byte(at: index) ?? 0 }
        length = bytes.length
        return true
    }

    private static func slice(_ bytes: UnsafeRawBufferPointer, length: Int) -> ByteSlice {
        slice(bytes, offset: 0, length: length)
    }

    private static func slice(
        _ bytes: UnsafeRawBufferPointer,
        offset: Int,
        length: Int
    ) -> ByteSlice {
        ByteSlice(
            bytes: bytes.baseAddress!.assumingMemoryBound(to: UInt8.self).advanced(by: offset),
            length: length
        )
    }
}
