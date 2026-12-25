// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Axoloty
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire
import AxolotyZenohCore
import Foundation

enum ZenohBindingSupport {
    // One tick every 10 ms, with at most one façade queue capacity (four
    // polls) per subscription. Eight handles cap work per tick at 32 polls,
    // further bounded by the poll-batch byte limit.
    static let receivePumpIntervalNanoseconds: UInt64 = 10_000_000
    static let receivePumpDrainLimit = 4
    /// The wait before the pump asks a runtime without free room again.
    static let receivePumpPacingNanoseconds: UInt64 = 1_000_000
    static let receiveOverflowDetail = "Zenoh receive queue was full and received messages were lost"
    static let defaultPollBatchByteLimit = 8 * 1024 * 1024

    static func monotonicNowMS() -> UInt32 {
        UInt32(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds / 1_000_000)
    }

    static func validateNamespace(_ namespace: String) throws(AxolotyError) {
        let bytes = Array(namespace.utf8)
        guard (1...64).contains(bytes.count),
              !bytes.contains(where: { [0, 0x2F, 0x23, 0x2B, 0x2A].contains($0) }) else {
            throw AxolotyError.invalidArgument(
                argument: "namespace",
                reason: "must contain 1...64 UTF-8 bytes and no route separators or Zenoh wildcards"
            )
        }
    }

    static func profileInterestRoutes(namespace: String) -> [String] {
        [
            "axoloty/1/\(namespace)/*/*",
            "axoloty/1/\(namespace)/*/*/*",
        ]
    }

    static func classify(
        _ route: ByteSlice,
        activeNamespace: String?,
        maximumProfileKeyLength: Int
    ) -> ProtocolRouteClassification {
        let bytes = (0..<route.length).compactMap { route.byte(at: $0) }
        guard bytes.starts(with: "axoloty/1/".utf8) else {
            return (try? validateExternalRoute(bytes)) == nil ? .unrelated : .external
        }
        guard route.length <= maximumProfileKeyLength, let activeNamespace else { return .unrelated }
        return bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return .unrelated }
            let topic = TopicView(topicBytes: base, length: buffer.count)
            guard (try? topic.validate(
                maximumTopicLength: maximumProfileKeyLength,
                profile: .axoloty1CBOR
            )) != nil,
                  topic.namespaceLevel.map({ equals($0, activeNamespace) }) == true,
                  let eventType = topic.eventType,
                  staticStringEquals(eventType.wireCode, "IOV") else {
                return .unrelated
            }
            return .coaty
        }
    }

    /// The one rule for an exact external route, used by `classify` and before
    /// every subscription.
    ///
    /// The route is one canonical Zenoh key expression without wildcards. Zenoh
    /// reserves `*`, `$`, `?` and `#`. `+` stays excluded because it is a
    /// wildcard in other carriers of the same route. An `axoloty/1/` key
    /// belongs to the profile.
    static func validateExternalRoute(_ route: [UInt8]) throws(AxolotyError) {
        guard (1...WireBufferConfig.maxTopicLength).contains(route.count),
              !route.contains(where: { [0, 0x23, 0x24, 0x2A, 0x2B, 0x3F].contains($0) }),
              !route.split(separator: 0x2F, omittingEmptySubsequences: false).contains(where: \.isEmpty),
              !route.starts(with: "axoloty/1/".utf8),
              String(bytes: route, encoding: .utf8) != nil else {
            throw AxolotyError.invalidArgument(
                argument: "route",
                reason: "must be an exact Zenoh key expression without wildcards"
            )
        }
    }

    static func inboundFrame(
        routeBytes: [UInt8],
        payload: [UInt8],
        nowMS: UInt32,
        routeState: ZenohInboundRouteState
    ) -> RuntimeInboundFrame? {
        guard !routeBytes.isEmpty,
              routeBytes.count <= WireBufferConfig.maxTopicLength,
              !routeBytes.contains(where: { $0 == 0 || $0 == 0x23 || $0 == 0x2B || $0 == 0x2A }) else {
            return nil
        }
        guard let route = String(bytes: routeBytes, encoding: .utf8) else { return nil }
        if let activeNamespace = routeState.activeNamespace,
           routeBytes.count <= routeState.maximumProfileKeyLength,
           isActiveProfile(
               routeBytes,
               namespace: activeNamespace,
               maximumKeyLength: routeState.maximumProfileKeyLength
           ) {
            return .profile(route: route, payload: payload, nowMS: nowMS)
        }
        guard routeState.externalRoutes.contains(routeBytes) else { return nil }
        return .externalIo(route: route, payload: payload, nowMS: nowMS)
    }

    private static func isActiveProfile(
        _ routeBytes: [UInt8],
        namespace: String,
        maximumKeyLength: Int
    ) -> Bool {
        routeBytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return false }
            let topic = TopicView(topicBytes: base, length: buffer.count)
            guard (try? topic.validate(
                maximumTopicLength: maximumKeyLength,
                profile: .axoloty1CBOR
            )) != nil,
                  let actualNamespace = topic.namespaceLevel else { return false }
            return equals(actualNamespace, namespace)
        }
    }

    static func requireSuccess(_ result: ZenohResult, operation: String) throws(AxolotyError) {
        guard result == .success else { throw error(for: result, operation: operation) }
    }

    static func error(for result: ZenohResult, operation: String) -> AxolotyError {
        switch result {
        case .success:
            return .runtime(code: .cancelled, reason: "\(operation) unexpectedly reported success as a failure")
        case .invalidArgument:
            return .invalidArgument(argument: "Zenoh", reason: "\(operation) rejected a key or argument")
        case .notOpen:
            return .runtime(code: .notStarted, reason: "\(operation) requires an open Zenoh session")
        case .capacityExceeded, .queueFull:
            return .runtime(code: .capacityExceeded, reason: "\(operation) exceeded a bounded Zenoh capacity")
        case .transportError:
            return .runtime(code: .brokerUnavailable, reason: "\(operation) failed in the Zenoh transport")
        case .queueEmpty:
            return .runtime(code: .streamEnded, reason: "\(operation) had no queued Zenoh frame")
        case .frameTooLarge:
            return .invalidArgument(argument: "Zenoh", reason: "\(operation) exceeded the configured frame bound")
        case .unsupportedEncoding:
            return .invalidArgument(
                argument: "Zenoh",
                reason: "\(operation) received a sample whose encoding is not application/cbor"
            )
        case .damagedFrame:
            return .invalidArgument(argument: "Zenoh", reason: "\(operation) received a damaged sample")
        }
    }

    static func failure(for error: AxolotyError) -> RuntimeTransportFailure {
        let code: AxolotyError.RuntimeErrorCode
        if case let .runtime(runtimeCode, _) = error {
            code = runtimeCode
        } else {
            code = .brokerUnavailable
        }
        return RuntimeTransportFailure(code: code, detail: error.userFriendlyMessage)
    }

    static func runtimeError(for error: ZenohBindingConfigurationError) -> AxolotyError {
        let option: String
        let reason: String
        switch error {
        case .invalidConnectEndpoint:
            option = "connectEndpoints"
            reason = "each must contain 1...512 printable ASCII bytes excluding quote and backslash, "
                + "and client mode needs one"
        case .invalidListenEndpoint:
            option = "listenEndpoints"
            reason = "each must contain 1...512 printable ASCII bytes excluding quote and backslash, "
                + "and router mode needs one"
        case .listenEndpointsInClientMode:
            option = "listenEndpoints"
            reason = "client mode accepts no connections; use peer or router mode"
        case .tooManyEndpoints:
            option = "connectEndpoints and listenEndpoints"
            reason = "each list can have at most \(ZenohBindingConfiguration.maximumEndpointCount) endpoints"
        case .connectsToItself:
            option = "connectEndpoints"
            reason = "an endpoint leads to a listen endpoint of the same configuration"
        case .encryptionNeedsSecurity:
            option = "security"
            reason = "a quic/ endpoint needs certificates"
        case .unsupportedTransport:
            option = "connectEndpoints and listenEndpoints"
            reason = "tls/ is not supported; use quic/"
        case .endpointSettingsNotAllowed:
            option = "connectEndpoints and listenEndpoints"
            reason = "a quic/ endpoint cannot have settings after #"
        case .unencryptedPublicEndpoint:
            option = "connectEndpoints and listenEndpoints"
            reason = "an endpoint that other networks can reach needs quic/ and certificates"
        case .unencryptedEndpointWithDiscovery:
            option = "multicastScoutingEnabled and gossipScoutingEnabled"
            reason = "a peer with certificates and a tcp/ endpoint cannot look for other hosts; "
                + "turn both off or use router mode"
        case .discoveryNeedsAllowedNames:
            option = "security.allowedNames"
            reason = "a peer that looks for other hosts needs the names that it accepts"
        case .unsupportedIPv6Endpoint:
            option = "connectEndpoints"
            reason = "a quic/ endpoint needs a name or an IPv4 address"
        case .invalidSecurityFile:
            option = "security"
            reason = "each path must contain 1...1024 bytes without control characters and \" \\ ; ? #"
        case .invalidAllowedName:
            option = "security.allowedNames"
            reason = "must have 1...\(ZenohLinkSecurity.maximumAllowedNameCount) names of 1...64 printable ASCII "
                + "bytes excluding quote, backslash and asterisk; use nil to allow every certificate"
        case .maximumProfileKeyBytesOutOfRange:
            option = "maximumProfileKeyBytes"
            reason = "must be in 1...256"
        case .maximumExternalRoutesOutOfRange:
            option = "maximumExternalRoutes"
            reason = "must be in 1...\(ZenohBindingConfiguration.maximumExternalRouteCapacity)"
        case .receiveKeyCapacityOutOfRange:
            option = "receiveKeyCapacity"
            reason = "must be in 1...\(ZenohFrameStorage.keyCapacity)"
        case .receivePayloadCapacityOutOfRange:
            option = "receivePayloadCapacity"
            reason = "must be in 1...maximumPayloadBytes"
        case .maximumPayloadBytesOutOfRange:
            option = "maximumPayloadBytes"
            reason = "must be in 1...\(ZenohBindingConfiguration.maximumHostedPayloadBytes)"
        }
        return .invalidConfiguration(option: option, reason: reason)
    }

    private static func staticStringEquals(_ value: StaticString, _ literal: StaticString) -> Bool {
        guard value.utf8CodeUnitCount == literal.utf8CodeUnitCount else { return false }
        for index in 0..<value.utf8CodeUnitCount where value.utf8Start[index] != literal.utf8Start[index] {
            return false
        }
        return true
    }

    private static func equals(_ slice: ByteSlice, _ string: String) -> Bool {
        let bytes = Array(string.utf8)
        guard slice.length == bytes.count else { return false }
        for index in bytes.indices where slice.byte(at: index) != bytes[index] { return false }
        return true
    }
}

struct ZenohInboundRouteState {
    let activeNamespace: String?
    let externalRoutes: [[UInt8]]
    let maximumProfileKeyLength: Int
}
#endif
