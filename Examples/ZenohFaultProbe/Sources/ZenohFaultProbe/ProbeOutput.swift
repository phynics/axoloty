// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import FaultProbeCore
import Foundation

/// The first line of a process.
struct StartLine: Encodable {
    let type = "start"
    let atMS: UInt64
    let host: String
    let run: UInt64
    let pid: Int32
    let role: String
    let listen: [String]
    let connect: [String]
    let senders: [String]
    let payloadBytes: Int
    let rate: Int
    let lateMS: Int64
    let zenohRuntime: String?
}

/// One line for each change of the runtime state.
struct StateLine: Encodable {
    let type = "state"
    let atMS: UInt64
    let host: String
    let run: UInt64
    let state: String
}

/// One line per second and sender.
struct SenderLine: Encodable {
    let fromMS: UInt64
    let atMS: UInt64
    let host: String
    let run: UInt64
    let sender: String
    let counts: SenderCounts

    private enum Key: String, CodingKey {
        case type, fromMS, atMS, host, run, sender
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode("sender", forKey: .type)
        try container.encode(fromMS, forKey: .fromMS)
        try container.encode(atMS, forKey: .atMS)
        try container.encode(host, forKey: .host)
        try container.encode(run, forKey: .run)
        try container.encode(sender, forKey: .sender)
        try counts.encode(to: encoder)
    }
}

/// One line per second with the counters of this process since its start.
struct HostLine: Encodable {
    let type = "host"
    let fromMS: UInt64
    let atMS: UInt64
    let host: String
    let run: UInt64
    /// The last sequence number that this host used.
    let sequence: UInt64
    /// Messages that the runtime refused. Each of them used a sequence number.
    let refused: UInt64
    let unattributed: UInt64
    let linkCount: Int?
    let possiblyLostFrames: UInt64
    let publishedFrames: UInt64
    let receivedFrames: UInt64
    let receiveDrops: UInt64
    let oversizedSamples: UInt64
    let malformedFrames: Int
    let transportFailures: Int
    let transportReconnects: UInt64
    let ingressSaturation: Int
    /// Events that a stream of this probe dropped because it was full. The
    /// runtime counts them together with refused messages.
    let streamDrops: UInt64

    init(_ report: ProbeReport, host: String, run: UInt64, sent: SentCounts, diagnostics: RuntimeDiagnostics) {
        fromMS = report.fromMS
        atMS = report.toMS
        self.host = host
        self.run = run
        sequence = sent.sequence
        refused = sent.refused
        unattributed = report.unattributed
        linkCount = diagnostics.linkCount
        possiblyLostFrames = diagnostics.possiblyLostFrames
        publishedFrames = diagnostics.publishedFrames
        receivedFrames = diagnostics.receivedFrames
        receiveDrops = diagnostics.receiveDrops
        oversizedSamples = diagnostics.oversizedSamples
        malformedFrames = diagnostics.malformedFrames
        transportFailures = diagnostics.transportFailures
        transportReconnects = diagnostics.transportReconnects
        ingressSaturation = diagnostics.ingressSaturation
        let saturation = UInt64(max(0, diagnostics.dispatchSaturation))
        streamDrops = saturation - min(saturation, sent.refused)
    }
}

/// Writes one JSON object per line on standard output, and nothing else.
enum ProbeOutput {
    static func write(_ line: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(line)
        data.append(UInt8(ascii: "\n"))
        // One write for each line, so lines of two tasks never mix.
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    static func diagnostic(_ text: String) {
        FileHandle.standardError.write(Data("ZenohFaultProbe: \(text)\n".utf8))
    }
}
