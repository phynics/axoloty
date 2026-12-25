// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire
import Synchronization

/// Link reports that the executor has not handled yet, merged into one.
final class RuntimeLinkReports: Sendable {
    private let waiting = Mutex<RuntimeTransportLinks?>(nil)

    /// Adds a report.
    ///
    /// - Returns: Whether no other report waited, so this one needs a task.
    func merge(_ links: RuntimeTransportLinks) -> Bool {
        waiting.withLock { waiting in
            let isFirst = waiting == nil
            waiting = RuntimeTransportLinks(
                count: links.count, hasNewLink: links.hasNewLink || waiting?.hasNewLink == true
            )
            return isFirst
        }
    }

    func take() -> RuntimeTransportLinks? {
        waiting.withLock { waiting in
            defer { waiting = nil }
            return waiting
        }
    }
}

/// A Discover that can be sent again when a new link appears.
///
/// Hosts that were already linked answer the repeated request again. The
/// answers show which objects the requester has.
struct RuntimeOpenDiscover {
    struct Answer: Hashable {
        let sourceID: UUID16
        let objectID: UUID16
    }

    /// A request with more answers can deliver the later ones twice.
    static let maximumAnswers = 256
    /// The runtime keeps the payload until the request ends, so it is bounded.
    static let maximumPayloadBytes = WireBufferConfig.maxPayloadSize

    let publication: OwnedProtocolPublication
    var isRepeated = false
    private var answers: Set<Answer> = []

    init(publication: OwnedProtocolPublication) {
        self.publication = publication
    }

    /// Notes an answer.
    ///
    /// - Returns: Whether the requester has it already because of a repeated request.
    mutating func isRepetition(_ answer: Answer) -> Bool {
        if answers.contains(answer) { return isRepeated }
        if answers.count < Self.maximumAnswers { answers.insert(answer) }
        return false
    }
}

/// What the executor knows about the links of its transport.
struct RuntimeLinkState {
    /// Links that appear within this time cause one repetition.
    static let settleMS: UInt64 = 100
    /// The least time between two repetitions.
    static let minimumIntervalMS: UInt64 = 1_000

    var streams: [UInt64: AsyncStream<Int>.Continuation] = [:]
    var lastStreamID: UInt64 = 0
    /// A new link appeared, and nothing was repeated for it yet.
    var isRepetitionDue = false
    var repetitionTask: Task<Void, Never>?
    var lastRepetitionMS: UInt64?
    var openDiscovers: [UUID16: RuntimeOpenDiscover] = [:]
    /// The identity and IO endpoints of a runtime without presence. Presence
    /// keeps its own records.
    var announcements: [OwnedProtocolPublication] = []
}

// Links to other hosts, and what the runtime repeats for a new one.
extension ProtocolExecutor {
    var reportsLinks: Bool { diagnosticsSnapshotValue.linkCount != nil }

    func installLinkHandler() async {
        guard let transport = transport as? any RuntimeLinkReportingTransport else { return }
        await transport.setLinkHandler { [weak self, linkReports] links in
            guard linkReports.merge(links) else { return }
            Task { await self?.handleLinkReport() }
        }
    }

    private func handleLinkReport() {
        guard let report = linkReports.take(), state != .stopped, state != .closed else { return }
        recordLinkCount(report.count)
        guard report.hasNewLink else { return }
        links.isRepetitionDue = true
        scheduleLinkRepetition()
    }

    private func recordLinkCount(_ count: Int) {
        guard let previous = diagnosticsSnapshotValue.linkCount, previous != count else { return }
        diagnosticsSnapshotValue.linkCount = count
        for stream in links.streams.values { stream.yield(count) }
    }

    func linkCounts() -> AsyncStream<Int> {
        let (stream, continuation) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard let count = diagnosticsSnapshotValue.linkCount else {
            continuation.finish()
            return stream
        }
        continuation.yield(count)
        guard state != .closed, !hasStarted || state != .stopped else {
            continuation.finish()
            return stream
        }
        links.lastStreamID &+= 1
        let id = links.lastStreamID
        links.streams[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeLinkStream(id) }
        }
        return stream
    }

    private func removeLinkStream(_ id: UInt64) {
        links.streams.removeValue(forKey: id)
    }

    /// Ends the link state of a stopped or closed runtime.
    func finishLinks() {
        recordLinkCount(0)
        links.repetitionTask?.cancel()
        let streams = links.streams.values
        links = RuntimeLinkState()
        for stream in streams { stream.finish() }
    }

    /// Repeats after a short wait, or as soon as the runtime is running.
    func scheduleLinkRepetition() {
        guard links.isRepetitionDue, links.repetitionTask == nil, state == .running else { return }
        let nowMS = presenceClock.nowMS()
        let earliestMS = links.lastRepetitionMS.map { $0 + RuntimeLinkState.minimumIntervalMS } ?? 0
        let dueMS = max(nowMS + RuntimeLinkState.settleMS, earliestMS)
        links.repetitionTask = Task { [weak self, clock = presenceClock] in
            await clock.sleepUntilMS(dueMS)
            guard !Task.isCancelled else { return }
            await self?.repeatForNewLinks()
        }
    }

    /// Announces the local objects and sends the open Discover requests again.
    ///
    /// The peers behind a new link missed both. Other messages are not repeated.
    private func repeatForNewLinks() {
        links.repetitionTask = nil
        guard links.isRepetitionDue, state == .running else { return }
        let nowMS = presenceClock.nowMS()
        links.lastRepetitionMS = nowMS
        links.isRepetitionDue = false
        repeatPresence(nowMS: nowMS)
        for publication in links.announcements where !enqueueRepetition(publication) {
            links.isRepetitionDue = true
        }
        forgetClosedDiscovers()
        for (correlationID, discover) in links.openDiscovers {
            if enqueueRepetition(discover.publication) {
                links.openDiscovers[correlationID]?.isRepeated = true
            } else {
                links.isRepetitionDue = true
            }
        }
        // A full queue leaves the rest for the next repetition.
        scheduleLinkRepetition()
    }

    /// Sends a message again without the processor, which would see a duplicate.
    private func enqueueRepetition(_ publication: OwnedProtocolPublication) -> Bool {
        guard outboundContinuation != nil, remainingOutboundCapacity > 0 else { return false }
        let lease: RuntimeFrameLease?
        do {
            lease = try outboundBudget?.reserve(publication.payload.count)
        } catch {
            return false
        }
        enqueueTransportEffects([RuntimeHeld(value: .publish(publication), lease: lease)])
        return true
    }

    /// Keeps what a new link may need. Called for each message that is sent.
    func retainForNewLinks(_ publication: OwnedProtocolPublication) {
        guard reportsLinks, publication.routingKey.capability == .discover,
              let correlationID = publication.routingKey.correlationID,
              publication.payload.count <= RuntimeOpenDiscover.maximumPayloadBytes else { return }
        forgetClosedDiscovers()
        links.openDiscovers[correlationID] = RuntimeOpenDiscover(publication: publication)
    }

    private func forgetClosedDiscovers() {
        guard !links.openDiscovers.isEmpty else { return }
        let nowMS = monotonicNowMS()
        links.openDiscovers = links.openDiscovers.filter { correlationID, _ in
            pendingRequestCapabilities[correlationID] == .discover
                && !processor.isOverdue(correlationID: correlationID, nowMS: nowMS)
        }
    }

    /// Whether an answer to a repeated Discover brings an object that the
    /// requester already has from the same host.
    func isRepeatedAnswer(_ key: ProtocolRoutingKey, payload: [UInt8]) -> Bool {
        guard key.capability == .resolve, let correlationID = key.correlationID,
              links.openDiscovers[correlationID] != nil,
              let objectID = advertisedObjectID(in: payload) else { return false }
        return links.openDiscovers[correlationID]?.isRepetition(
            RuntimeOpenDiscover.Answer(sourceID: key.sourceID, objectID: objectID)
        ) == true
    }
}
