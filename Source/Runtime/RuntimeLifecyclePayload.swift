// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import AxolotyObjectModel
import AxolotyProtocol
import AxolotyWire

/// Encodes the lifecycle payloads emitted by the host runtime.
///
/// The `coaty/3` builders keep their exact JSON bytes. When the transport is
/// bound to `axoloty/1`, ``RuntimeWirePayload`` re-encodes the same value as
/// CBOR.
enum RuntimeLifecyclePayload {
    /// Encodes an advertise payload for `profile`.
    ///
    /// - Parameters:
    ///   - identity: The runtime identity to advertise.
    ///   - profile: The bound transport profile.
    /// - Returns: The advertise payload bytes.
    /// - Throws: ``ProtocolError`` when the payload cannot be built.
    static func advertise(
        _ identity: RuntimeIdentity,
        profile: WireProfile = .coaty3JSON
    ) throws(ProtocolError) -> [UInt8] {
        switch profile {
        case .coaty3JSON:
            let object: [String: Any] = [
                "objectId": CoatyRoute.uuidString(identity.id),
                "coreType": "Identity",
                "objectType": "coaty.Identity",
                "name": identity.name
            ]
            guard let json = try? JSONSerialization.data(
                withJSONObject: ["object": object],
                options: [.sortedKeys]
            ) else {
                throw ProtocolError(.malformedPayload)
            }
            return Array(json)
        case .axoloty1CBOR:
            return try RuntimeWirePayload.cborAdvertise(identity: identity)
        }
    }

    /// Encodes the runtime identity and its lifecycle endpoints in one will.
    ///
    /// - Parameters:
    ///   - identity: The identity to deadvertise.
    ///   - endpoints: Lifecycle endpoints in registration order.
    ///   - capacity: The byte limit for the complete envelope.
    ///   - profile: The bound transport profile.
    /// - Returns: The deadvertise payload bytes.
    /// - Throws: ``ProtocolError`` when the complete payload cannot be encoded.
    static func deadvertise(
        _ identity: RuntimeIdentity,
        endpoints: [RuntimeIoEndpointRegistration] = [],
        capacity: Int = WireBufferConfig.maxPayloadSize,
        profile: WireProfile = .coaty3JSON
    ) throws(ProtocolError) -> [UInt8] {
        try RuntimeWirePayload.deadvertise(
            uuid: identity.id, additionalIDs: endpoints.map { $0.id.uuid }, capacity: capacity, profile: profile
        )
    }

    /// Encodes a deadvertise payload for one object identifier.
    ///
    /// - Parameters:
    ///   - objectID: The object identifier to deadvertise.
    ///   - profile: The bound transport profile.
    /// - Returns: The deadvertise payload bytes.
    /// - Throws: ``ProtocolError`` when the CBOR form does not fit.
    static func deadvertise(
        objectID: ObjectID,
        profile: WireProfile = .coaty3JSON
    ) throws(ProtocolError) -> [UInt8] {
        try RuntimeWirePayload.deadvertise(uuid: objectID.uuid, profile: profile)
    }
}
