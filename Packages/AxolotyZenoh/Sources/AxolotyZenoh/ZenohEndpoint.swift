// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE

/// The parts of `<protocol>/<host>:<port>` that show whether a configuration
/// connects to itself.
///
/// It finds only addresses that name this host in the configuration itself. The
/// address of a network interface in `connectEndpoints` with a wildcard in
/// `listenEndpoints` is not found.
struct ZenohEndpoint {
    private let transport: Substring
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

    private var isWildcard: Bool { host == "0.0.0.0" || host == "[::]" }
    private var isLoopback: Bool { host == "[::1]" || host.hasPrefix("127.") }
}
#endif
