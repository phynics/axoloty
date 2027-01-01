// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@_spi(AxolotyProtocol) import AxolotyWire

extension ProtocolExecutor {
    /// Called synchronously after acceptance and repeat suppression, before
    /// ordinary fan-out. Only the envelope and its routing identity are read.
    func observeOrderedDelivery(_ event: RuntimeEventValue, at now: UInt64) {
        let source = event.context.sourceID
        guard source != definition.sourceID, event.context.provenance == .transport else { return }
        event.value.withUnsafeBufferPointer { bytes in
            guard let base = bytes.baseAddress else { return }
            let envelope = frameCodec.reader(bytes: base, length: bytes.count)
            if event.family == .deadvertise {
                observeOrderedWithdrawal(envelope, source: source, event: event, now: now)
                return
            }
            let object: WireNestedObject
            if let nested = envelope.nestedObject("object") {
                object = nested
            } else if event.family == .channel, envelope.readField("object") == nil,
                      envelope.readField("objects") == nil, envelope.readField("privateData") == nil,
                      let bare = frameCodec.nestedObject(validating: ByteSlice(bytes: base, length: bytes.count)) {
                object = bare
            } else {
                return
            }
            guard object.hasValidKeys() else { return }
            let identity = object.readIdentity()
            guard let id = identity.objectID else { return }
            let key = RuntimeOrderedReader.Key(sourceID: source, objectID: id)
            let type = identity.objectType
            let tracking = event.family == .advertise ? orderedTracking(key) : nil
            for reader in orderedReaders {
                guard reader.source == nil || reader.source == source,
                      reader.object == nil || reader.object == id else { continue }
                let matches = type.map { value in
                    reader.types.contains { contractCodec.isStringContent(value, equalTo: $0) }
                } ?? false
                if !matches {
                    if event.family == .advertise, reader.keys[key] != nil, reader.keys[key] != .withdrawn {
                        removeOrderedKeys([key], from: reader, reason: .replaced, at: now)
                    }
                    continue
                }
                let change: RuntimeOrderedReader.Change
                let membership: OrderedSubscription.Membership
                switch event.family {
                case .advertise:
                    guard let tracking else { continue }
                    membership = .known(tracking)
                    change = .announced(key, tracking)
                case .resolve:
                    guard let round = reader.round, round.id == event.context.correlationID,
                          !reader.fences.contains(key) else { continue }
                    membership = reader.keys[key] ?? .known(nil)
                    change = .answered(key)
                case .channel:
                    guard let channel = reader.channel, let delivered = event.context.channelIdentifier,
                          channel.utf8.elementsEqual(delivered.utf8) else { continue }
                    // New readings are independent of the fence against stale Resolve.
                    let prior = reader.keys[key]
                    membership = prior == .withdrawn ? .known(nil) : prior ?? .known(nil)
                    change = .reading(key)
                default:
                    continue
                }
                if offerOrdered(change, to: reader, at: now, event: event, addingKey: reader.keys[key] == nil) {
                    reader.keys[key] = membership
                }
            }
        }
    }

    private func orderedTracking(_ key: RuntimeOrderedReader.Key) -> RuntimeOrderedReader.Tracking {
        var tracking = RuntimeOrderedReader.Tracking.untracked
        processor.forEachTrackedPeerObject { source, object, managed in
            if key.sourceID == source, key.objectID == object {
                tracking = managed ? .leased : .tracked
            }
        }
        return tracking
    }

    /// A same-epoch renewal can carry different bytes. The processor kept
    /// the old metadata, so use only the identity of an already known lease.
    func observeOrderedRenewal(source: UUID16, payload: [UInt8], receiptMS: UInt32, at now: UInt64) {
        guard source != definition.sourceID else { return }
        let renewal = payload.withUnsafeBufferPointer { bytes -> (UUID16, Int, Int)? in
            guard let base = bytes.baseAddress else { return nil }
            let envelope = frameCodec.reader(bytes: base, length: bytes.count)
            guard let id = advertisedObjectID(in: envelope),
                  let lease = envelope.readInt("leaseMs"), let owner = envelope.readInt("ownerEpoch") else { return nil }
            return (id, lease, owner)
        }
        guard let (object, lease, owner) = renewal else { return }
        let key = RuntimeOrderedReader.Key(sourceID: source, objectID: object)
        guard orderedTracking(key) == .leased else { return }
        for reader in orderedReaders {
            guard reader.keys[key] == .known(.leased) || reader.keys[key] == .suspendedLease else { continue }
            if offerOrdered(.renewed(key, receiptMS: receiptMS, leaseMS: lease, ownerEpoch: owner), to: reader, at: now) {
                reader.keys[key] = .known(.leased)
            }
        }
    }

    /// Local publication can evict a peer without a withdrawal or expiry.
    /// Inspect the authoritative table in this same actor turn.
    func observeOrderedDisplacement() {
        let now = presenceClock.nowMS()
        expireOrderedRounds(at: now)
        var remaining = Set<RuntimeOrderedReader.Key>()
        processor.forEachTrackedPeerObject { source, object, _ in
            remaining.insert(.init(sourceID: source, objectID: object))
        }
        for reader in orderedReaders {
            for (key, membership) in reader.keys where !remaining.contains(key) {
                guard membership == .known(.tracked) || membership == .known(.leased)
                        || membership == .suspendedLease else { continue }
                guard offerOrdered(.displaced(key), to: reader, at: now) else { break }
                reader.keys[key] = .known(.untracked)
            }
        }
    }

    /// Removes the named keys. A peer that names its own source ID left, so its
    /// other keys go too, after the named ones and in no particular order.
    private func observeOrderedWithdrawal(
        _ envelope: WireReader, source: UUID16, event: RuntimeEventValue, now: UInt64
    ) {
        for reader in orderedReaders where reader.source == nil || reader.source == source {
            // Deadvertise carries no type. Only an exact subscription identifies
            // a peer object before the reader has seen it.
            let provisioned = reader.source == source ? reader.object : nil
            guard provisioned != nil || !reader.keys.isEmpty else { continue }
            var namesObject = false
            // The scratch set is bounded by the registered keys, even when
            // the wire list contains many more identifiers.
            var seen = Set<RuntimeOrderedReader.Key>()
            var removed: [RuntimeOrderedReader.Key] = []
            var hasPeerLeft = false
            do {
                try envelope.readIdentifierElements("objectIds") { id in
                    guard let id else { return }
                    if id == source { hasPeerLeft = true }
                    if id == provisioned { namesObject = true }
                    let key = RuntimeOrderedReader.Key(sourceID: source, objectID: id)
                    guard let membership = reader.keys[key], membership != .withdrawn,
                          seen.insert(key).inserted else { return }
                    removed.append(key)
                }
            } catch {
                return
            }
            if let provisioned, reader.keys.isEmpty, hasPeerLeft || namesObject {
                removed.append(.init(sourceID: source, objectID: provisioned))
            } else if hasPeerLeft {
                for (key, membership) in reader.keys
                where key.sourceID == source && membership != .withdrawn && !seen.contains(key) {
                    removed.append(key)
                }
            }
            guard !removed.isEmpty else { continue }
            removeOrderedKeys(removed, from: reader, reason: .withdrawn, at: now, event: event)
        }
    }

    func observeOrderedExpiry(source: UUID16, object: UUID16, reason: RuntimeOrderedReader.Removal, at now: UInt64) {
        let key = RuntimeOrderedReader.Key(sourceID: source, objectID: object)
        for reader in orderedReaders {
            guard let membership = reader.keys[key], membership != .withdrawn else { continue }
            removeOrderedKeys([key], from: reader, reason: reason, at: now)
        }
    }

    private func removeOrderedKeys(
        _ keys: [RuntimeOrderedReader.Key], from reader: OrderedSubscription, reason: RuntimeOrderedReader.Removal,
        at now: UInt64, event: RuntimeEventValue? = nil
    ) {
        // Only an unseen, provisioned key can add a fence without prior membership.
        let addingKey = reader.round != nil && reader.keys.isEmpty
        guard offerOrdered(.removed(keys, reason), to: reader, at: now, event: event, addingKey: addingKey) else {
            return
        }
        for key in keys {
            if reader.round != nil {
                reader.keys[key] = .withdrawn
                reader.fences.insert(key)
            } else {
                reader.keys.removeValue(forKey: key)
            }
        }
    }
}
