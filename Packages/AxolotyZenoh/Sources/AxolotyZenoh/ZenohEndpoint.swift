// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Foundation

/// The parts of `<protocol>/<host>:<port>` that show whether a configuration
/// connects to itself, and from where others can reach an endpoint.
///
/// For the first, it finds only addresses that name this host in the configuration itself. The
/// address of a network interface in `connectEndpoints` with a wildcard in
/// `listenEndpoints` is not found.
struct ZenohEndpoint {
    let transport: Substring
    private let host: String
    private let port: Substring

    init(_ text: String) {
        // Zenoh allows metadata after `?` and settings after `#`.
        let locator = text.prefix { $0 != "?" && $0 != "#" }
        let slash = locator.firstIndex(of: "/")
        transport = locator[..<(slash ?? locator.startIndex)]
        let address = slash.map { locator[locator.index(after: $0)...] } ?? locator
        let colon = address.lastIndex(of: ":")
        let name = address[..<(colon ?? address.endIndex)].lowercased()
        host = name == "localhost" ? "127.0.0.1" : name
        port = colon.map { address[address.index(after: $0)...] } ?? ""
    }

    static func isWellFormed(_ text: String) -> Bool {
        (1...512).contains(text.utf8.count)
            && text.utf8.allSatisfy { (0x21...0x7E).contains($0) && $0 != 0x22 && $0 != 0x5C }
    }

    /// Whether a connection to `target` reaches this listener on the same host.
    func accepts(_ target: ZenohEndpoint) -> Bool {
        guard transport == target.transport, port == target.port, port != "0" else { return false }
        return host == target.host || (isWildcard && (target.isWildcard || target.isLoopback))
    }

    enum Reach {
        case privateNetwork
        case publicNetwork
        /// A name, a wildcard or a multicast address does not show it.
        case unknown
    }

    /// From where a literal address can be reached.
    var reach: Reach {
        if let address = Self.bytes(of: host, family: AF_INET, count: 4) { return Self.reach(ofIPv4: address) }
        let name = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        // An address of a link can name its interface after `%`.
        guard let address = Self.bytes(of: String(name.prefix { $0 != "%" }), family: AF_INET6, count: 16) else {
            return .unknown
        }
        if address.allSatisfy({ $0 == 0 }) { return .unknown }
        if address.dropLast().allSatisfy({ $0 == 0 }), address[15] == 1 { return .privateNetwork }
        if address[..<10].allSatisfy({ $0 == 0 }), address[10] == 0xFF, address[11] == 0xFF {
            return Self.reach(ofIPv4: Array(address[12...]))
        }
        if address[0] == 0xFF { return .unknown }
        let isPrivate = address[0] & 0xFE == 0xFC || (address[0] == 0xFE && address[1] & 0xC0 == 0x80)
        return isPrivate ? .privateNetwork : .publicNetwork
    }

    /// Loopback, link-local and private use.
    private static func reach(ofIPv4 address: [UInt8]) -> Reach {
        switch (address[0], address[1]) {
        case (0, _): .unknown
        case (10, _), (127, _), (192, 168), (169, 254), (172, 16...31): .privateNetwork
        // Some VPNs use this range, but it can also belong to all customers of a provider.
        case (100, 64...127): .unknown
        case (224...239, _): .unknown
        default: .publicNetwork
        }
    }

    private static func bytes(of text: String, family: Int32, count: Int) -> [UInt8]? {
        var address = [UInt8](repeating: 0, count: count)
        return inet_pton(family, text, &address) == 1 ? address : nil
    }

    var hasIPv6Address: Bool { host.hasPrefix("[") }
    private var isWildcard: Bool { host == "0.0.0.0" || host == "[::]" }
    private var isLoopback: Bool { host == "[::1]" || host.hasPrefix("127.") }
}
#endif
