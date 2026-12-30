// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyWire
import AxolotyZenoh
import Foundation
import Synchronization

/// The released side of the independent wire trial (#1386).
///
/// It uses only the public API of the release, so it observes what any
/// application on that release would observe.
@main
struct WireTrialPeer {
    static func main() async {
        do {
            try await run(try Options(CommandLine.arguments))
        } catch {
            log("failed", ["error": "\(error)"])
            exit(EXIT_FAILURE)
        }
    }

    private static func run(_ options: Options) async throws {
        let binding = ZenohBinding(configuration: try ZenohBindingConfiguration(connectEndpoints: [options.endpoint]))
        var builder = try RuntimeBuilder(
            sourceID: options.sourceID,
            namespace: options.namespace,
            presence: try RuntimePresenceConfiguration(leaseMS: options.leaseMS)
        )
        let withdrawn = Withdrawn()
        let policy = RuntimeBufferingPolicy.dropOldest(capacity: 64)
        var streams: [(String, RuntimeEventStream)] = [
            ("advertise", try builder.events(matching: .advertise(objectType: options.objectType), buffering: policy)),
            ("deadvertise", try builder.events(matching: .family(.deadvertise), buffering: policy)),
            ("channel", try builder.events(matching: .channel(identifier: options.channel), buffering: policy)),
        ]
        if options.role == "observer" {
            streams.append(("resolve", try builder.events(matching: .family(.resolve), buffering: policy)))
        } else {
            let wanted = CBOR.text(options.objectType).encoded
            let answer = CBOR.map([("object", options.object)]).encoded
            _ = try builder.respond(to: .discover) { invocation in
                guard case .deliver(let delivery) = invocation.action else { return .noResponse }
                let matches = !withdrawn.flag.load(ordering: .acquiring) && delivery.payload.contains(wanted)
                log("discover-received", ["payload": hex(delivery.payload), "answered": "\(matches)"])
                return matches ? .response(answer) : .noResponse
            }
        }
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: binding)
        for (name, stream) in streams {
            Task {
                for await event in stream {
                    log(name, [
                        "source": text(event.context.sourceID),
                        "correlation": event.context.correlationID.map(text) ?? "",
                        "tracked": event.context.isTracked.map { "\($0)" } ?? "",
                        "receipt": "\(event.context.receiptTimeMS)",
                        "payload": hex(event.value),
                    ])
                }
            }
        }
        let diagnostics = await runtime.diagnostics()
        Task { for await item in diagnostics { log("diagnostic", ["detail": "\(item)"]) } }
        let expiries = await runtime.presenceExpiries()
        Task {
            for await item in expiries {
                log("expired", ["source": text(item.sourceID), "object": text(item.objectID), "at": "\(item.atMS)"])
            }
        }
        try await runtime.start()
        log("started", ["role": options.role])

        // SIGTERM stops cleanly. The trial uses SIGKILL for a silent loss.
        signal(SIGTERM, SIG_IGN)
        let terminated = DispatchSource.makeSignalSource(signal: SIGTERM)
        let stopping = Task { try? await Task.sleep(for: .seconds(options.duration)) }
        terminated.setEventHandler { stopping.cancel() }
        terminated.resume()

        if options.role == "provider" {
            let receipt = await runtime.advertise(
                objectID: options.objectID, object: options.object.encoded, leaseMS: options.leaseMS
            )
            log("advertise-sent", ["receipt": "\(receipt)"])
            let publishing = Task {
                var sequence: UInt64 = 0
                while !Task.isCancelled {
                    let payload = CBOR.map([("privateData", .map([("sequence", .uint(sequence))]))]).encoded
                    let receipt = await runtime.publish(.channel(identifier: options.channel, payload: payload))
                    log("reading-sent", ["sequence": "\(sequence)", "receipt": "\(receipt)"])
                    sequence += 1
                    try? await Task.sleep(for: .milliseconds(options.intervalMS))
                }
            }
            await stopping.value
            publishing.cancel()
            withdrawn.flag.store(true, ordering: .releasing)
            let withdrawal = CBOR.map([("objectIds", .array([.uuid(options.objectBytes)]))]).encoded
            log("withdraw-sent", ["receipt": "\(await runtime.publish(.deadvertise(withdrawal)))"])
            try? await Task.sleep(for: .milliseconds(300))
        } else {
            let request = CBOR.map([("objectTypes", .array([.text(options.objectType)]))]).encoded
            let discovering = Task {
                while !Task.isCancelled {
                    let id = UUID().uuidString.lowercased()
                    let receipt = await runtime.request(.discover(
                        correlationID: try Options.uuid(id), payload: request, timeoutMS: 4_000
                    ))
                    log("discover-sent", ["correlation": id, "receipt": "\(receipt)"])
                    try await Task.sleep(for: .seconds(5))
                }
            }
            await stopping.value
            discovering.cancel()
        }
        await runtime.stop()
        log("stopped", [:])
    }
}

/// Set before the withdrawal, so that no answer follows it.
final class Withdrawn: Sendable {
    let flag = Atomic(false)
}

struct Options: Sendable {
    let role, endpoint, namespace, objectType, channel: String
    let sourceID, objectID: UUID16
    let objectBytes: [UInt8]
    let leaseMS: UInt32
    let intervalMS, duration: Int

    var object: CBOR {
        .map([
            ("objectId", .uuid(objectBytes)), ("coreType", .text("CoatyObject")),
            ("objectType", .text(objectType)), ("name", .text("released provider")),
        ])
    }

    init(_ arguments: [String]) throws {
        guard arguments.count >= 2, ["provider", "observer"].contains(arguments[1]) else { throw OptionError.usage }
        var values: [String: String] = [:]
        var index = 2
        while index + 1 < arguments.count {
            values[arguments[index]] = arguments[index + 1]
            index += 2
        }
        func value(_ key: String) throws -> String {
            guard let value = values["--\(key)"] else { throw OptionError.missing(key) }
            return value
        }
        role = arguments[1]
        endpoint = try value("endpoint")
        namespace = try value("namespace")
        objectType = try value("object-type")
        channel = try value("channel")
        sourceID = try Self.uuid(try value("source-id"))
        let object = values["--object-id"] ?? "00000000-0000-4000-8000-000000000000"
        objectID = try Self.uuid(object)
        let digits = Array(object.replacingOccurrences(of: "-", with: ""))
        objectBytes = stride(from: 0, to: 32, by: 2).compactMap { UInt8(String(digits[$0...$0 + 1]), radix: 16) }
        leaseMS = UInt32(values["--lease-ms"] ?? "") ?? 6_000
        intervalMS = Int(values["--interval-ms"] ?? "") ?? 500
        duration = Int(values["--duration-s"] ?? "") ?? 60
    }

    static func uuid(_ text: String) throws -> UUID16 {
        guard let id = UUID16(parsing: text) else { throw OptionError.missing("valid UUID, got \(text)") }
        return id
    }
}

enum OptionError: Error { case usage, missing(String) }

func text(_ id: UUID16) -> String {
    let digits = withUnsafeBytes(of: id.bytes) { hex(Array($0)) }
    var result = ""
    for (index, digit) in digits.enumerated() {
        if [8, 12, 16, 20].contains(index) { result.append("-") }
        result.append(digit)
    }
    return result
}

func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

func log(_ event: String, _ fields: [String: String]) {
    var record: [String: Any] = fields
    record["event"] = event
    record["wall_ms"] = Int(Date().timeIntervalSince1970 * 1_000)
    guard let data = try? JSONSerialization.data(withJSONObject: record, options: .sortedKeys) else { return }
    // One write per line keeps lines whole when tasks log at the same time.
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}
