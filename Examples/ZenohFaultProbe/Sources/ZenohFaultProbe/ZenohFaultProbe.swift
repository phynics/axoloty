// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyWire
import AxolotyZenoh
import FaultProbeCore
import Foundation
import Synchronization

/// The numbers that this host gave to its messages.
struct SentCounts: Sendable {
    var sequence: UInt64 = 0
    var refused: UInt64 = 0
}

/// The runtime ended by itself. An operator must start this host again.
struct ProbeRuntimeEnded: Error, CustomStringConvertible {
    let description = "the runtime ended, see the last state line"
}

/// One host of the network qualification in
/// `docs/proposals/zenoh-network-qualification.md`.
@main
struct ZenohFaultProbe {
    private static let clock = ContinuousClock()
    private static let origin = clock.now

    static func main() async {
        var arguments = CommandLine.arguments.dropFirst()
        do {
            switch arguments.popFirst() {
            case "run": try await run(ProbeOptions(Array(arguments)))
            case "clock": try answerClock()
            default: throw ProbeUsageError(description: "the first argument must be run or clock")
            }
        } catch let error as ProbeUsageError {
            ProbeOutput.diagnostic("\(error.description)\n\n\(ProbeOptions.usage)")
            exit(64)
        } catch {
            ProbeOutput.diagnostic("failed: \(String(describing: error))")
            exit(EXIT_FAILURE)
        }
    }

    /// Lets a controller measure the clock offset of this host over one open
    /// connection, without the start of a process in each measurement.
    private static func answerClock() throws {
        while readLine() != nil {
            try FileHandle.standardOutput.write(contentsOf: Data("\(now().wallMS)\n".utf8))
        }
    }

    private static func run(_ options: ProbeOptions) async throws {
        let run = now().wallMS
        let limits = try RuntimeHostedLimits(maximumPayloadBytes: ProbeOptions.maximumPayloadBytes)
        var builder = try RuntimeBuilder(
            identity: RuntimeIdentity(id: identity(of: options.name), name: options.name),
            namespace: options.namespace,
            capacities: RuntimeCapacities(hosted: limits, base: RuntimeCapacities()),
            presence: RuntimePresenceConfiguration()
        )
        // A stream holds at most 64 events, and after a stall the messages of all
        // hosts arrive at once. One stream for each Channel keeps them apart. The
        // own Channel is read too, because a misrouted message can arrive there.
        let channels = try (options.senders + [options.name]).map { name in
            try builder.events(matching: .channel(identifier: name), buffering: .dropOldest(capacity: 64))
        }
        let runtime = AxolotyRuntime(
            definition: try builder.finish(),
            transport: ZenohBinding(configuration: try options.bindingConfiguration())
        )
        let ledger = ProbeLedger(host: options.name, senders: options.senders, lateAfterMS: options.lateMS, startedMS: run)
        let sent = Mutex(SentCounts())

        try ProbeOutput.write(StartLine(
            atMS: run, host: options.name, run: run, pid: ProcessInfo.processInfo.processIdentifier,
            role: options.role.rawValue, listen: options.listen, connect: options.connect, senders: options.senders,
            payloadBytes: options.payloadBytes, rate: options.rate, lateMS: options.lateMS,
            zenohRuntime: ProcessInfo.processInfo.environment["ZENOH_RUNTIME"]
        ))
        let states = await runtime.states()

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await state in states {
                    try ProbeOutput.write(StateLine(
                        atMS: now().wallMS, host: options.name, run: run, state: "\(state)"
                    ))
                }
            }
            for events in channels {
                group.addTask {
                    for await event in events where event.context.provenance == .transport {
                        ledger.receive(channel: event.context.channelIdentifier, payload: event.value, at: now())
                    }
                }
            }
            try await runtime.start(reconnect: .backoff())
            group.addTask {
                try await send(options, run: run, runtime: runtime) { sequence, accepted in
                    sent.withLock {
                        $0.sequence = sequence
                        if !accepted { $0.refused += 1 }
                    }
                }
            }
            group.addTask {
                while true {
                    try await Task.sleep(for: .seconds(1), clock: clock)
                    let report = ledger.report(at: now())
                    for (name, counts) in report.senders {
                        try ProbeOutput.write(SenderLine(
                            fromMS: report.fromMS, atMS: report.toMS, host: options.name, run: run,
                            sender: name, counts: counts
                        ))
                    }
                    try ProbeOutput.write(HostLine(
                        report, host: options.name, run: run, sent: sent.withLock { $0 },
                        diagnostics: await runtime.diagnosticsSnapshot()
                    ))
                }
            }
            // Only the state and event streams end, and only with the runtime.
            try await group.next()
            group.cancelAll()
        }
        throw ProbeRuntimeEnded()
    }

    /// Sends numbered messages at a steady rate.
    ///
    /// A message that the runtime refuses still uses its number, so the receivers
    /// see the hole that it leaves. After a pause of the process, the sender goes
    /// on with the next message and does not send the missed ones at once.
    private static func send(
        _ options: ProbeOptions, run: UInt64, runtime: AxolotyRuntime,
        record: @Sendable (_ sequence: UInt64, _ accepted: Bool) -> Void
    ) async throws {
        let interval = Duration.seconds(1) / options.rate
        var next = clock.now
        var sequence: UInt64 = 0
        while true {
            next = max(next + interval, clock.now)
            try await clock.sleep(until: next)
            sequence += 1
            let message = ProbeMessage(sender: options.name, run: run, sequence: sequence, sentMS: now().wallMS)
            let receipt = await runtime.publish(.channel(
                identifier: options.name, payload: try message.payload(bodyBytes: options.payloadBytes)
            ))
            record(sequence, receipt == .accepted)
        }
    }

    private static func now() -> ProbeInstant {
        let steady = origin.duration(to: clock.now).components
        return ProbeInstant(
            wallMS: UInt64(max(0, Date().timeIntervalSince1970 * 1_000)),
            steadyMS: UInt64(max(0, steady.seconds * 1_000 + steady.attoseconds / 1_000_000_000_000_000))
        )
    }

    /// The same identity after each start, as an installed application has one.
    private static func identity(of name: String) -> UUID16 {
        let high = ProbeMessage.checksum(of: Array(name.utf8))
        let low = ProbeMessage.checksum(of: Array("identity of \(name)".utf8))
        func byte(_ word: UInt64, _ index: UInt64) -> UInt8 { UInt8(truncatingIfNeeded: word >> (56 - 8 * index)) }
        // Version 8 marks an identifier of a custom scheme.
        return UUID16(bytes: (
            byte(high, 0), byte(high, 1), byte(high, 2), byte(high, 3),
            byte(high, 4), byte(high, 5), byte(high, 6) & 0x0F | 0x80, byte(high, 7),
            byte(low, 0) & 0x3F | 0x80, byte(low, 1), byte(low, 2), byte(low, 3),
            byte(low, 4), byte(low, 5), byte(low, 6), byte(low, 7)
        ))
    }
}
