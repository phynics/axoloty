// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

import AxolotyZenoh
import FaultProbeCore

/// Why the command line is not usable.
struct ProbeUsageError: Error, CustomStringConvertible {
    let description: String
}

/// The role of a host in the network.
enum ProbeRole: String {
    /// Router mode with a fixed listen endpoint.
    case entryPoint = "entry-point"
    /// Peer mode with multicast scouting and without gossip.
    case peer
    /// Client mode: one of the connect endpoints at a time.
    case client

    var mode: ZenohBindingMode {
        switch self {
        case .entryPoint: .router
        case .peer: .peer
        case .client: .client
        }
    }
}

/// The validated command line of one probe host.
struct ProbeOptions {
    static let usage = """
    Usage:
      ZenohFaultProbe run --name <host> --role entry-point|peer|client [options]
      ZenohFaultProbe clock

    Options of run:
      --listen <endpoint>     Accept connections here. Repeatable, for an entry point.
      --connect <endpoint>    Connect to this host. Repeatable.
      --sender <host>         Read the Channel of this host. Repeatable.
      --payload <bytes>       Size of the message body (default 200, at most \(maximumBodyBytes)).
      --rate <number>         Messages per second (default 10, at most 100).
      --late-ms <number>      Count a message as late after this time (default 2000).
      --namespace <name>      Axoloty namespace (default zenoh-fault-probe).

    run writes JSON lines on standard output until it is stopped.
    clock answers each line of standard input with the time in milliseconds.

    """

    /// The payload limit of every probe host, so that each accepts all others.
    static let maximumPayloadBytes = 65_536
    static let maximumBodyBytes = 60_000

    var name = ""
    var role = ProbeRole.peer
    var listen: [String] = []
    var connect: [String] = []
    var senders: [String] = []
    var payloadBytes = 200
    var rate = 10
    var lateMS: Int64 = 2_000
    var namespace = "zenoh-fault-probe"

    init(_ arguments: [String]) throws(ProbeUsageError) {
        var role: ProbeRole?
        var remaining = arguments[...]
        while let option = remaining.popFirst() {
            guard let value = remaining.popFirst() else {
                throw ProbeUsageError(description: "\(option) needs a value")
            }
            switch option {
            case "--name": name = value
            case "--role": role = ProbeRole(rawValue: value)
            case "--listen": listen.append(value)
            case "--connect": connect.append(value)
            case "--sender": senders.append(value)
            case "--payload": payloadBytes = try Self.number(value, for: option, in: 1...Self.maximumBodyBytes)
            case "--rate": rate = try Self.number(value, for: option, in: 1...100)
            case "--late-ms": lateMS = Int64(try Self.number(value, for: option, in: 1...3_600_000))
            case "--namespace": namespace = value
            default: throw ProbeUsageError(description: "unknown option \(option)")
            }
        }
        // Each name becomes one segment of a route.
        guard ([name] + senders).allSatisfy(Self.isName) else {
            throw ProbeUsageError(description: "--name and --sender need 1 to 32 letters, digits or hyphens")
        }
        guard senders.count <= ProbeLedger.maximumSenders, Set(senders).count == senders.count,
              !senders.contains(name) else {
            throw ProbeUsageError(
                description: "--sender takes at most \(ProbeLedger.maximumSenders) different other hosts"
            )
        }
        guard let role else {
            throw ProbeUsageError(description: "--role must be entry-point, peer or client")
        }
        self.role = role
    }

    func bindingConfiguration() throws -> ZenohBindingConfiguration {
        try ZenohBindingConfiguration(
            mode: role.mode,
            connectEndpoints: connect,
            listenEndpoints: listen,
            gossipScoutingEnabled: false,
            maximumPayloadBytes: Self.maximumPayloadBytes
        )
    }

    private static func number(
        _ text: String, for option: String, in range: ClosedRange<Int>
    ) throws(ProbeUsageError) -> Int {
        guard let number = Int(text), range.contains(number) else {
            throw ProbeUsageError(description: "\(option) must be in \(range.lowerBound)...\(range.upperBound)")
        }
        return number
    }

    private static func isName(_ text: String) -> Bool {
        (1...32).contains(text.utf8.count) && text.utf8.allSatisfy(isNameByte)
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"): true
        default: false
        }
    }
}
