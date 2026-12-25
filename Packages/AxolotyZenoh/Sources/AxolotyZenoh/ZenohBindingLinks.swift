// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
@_spi(AxolotyRuntimeAdapter) import Axoloty
internal import AxolotyZenohCore

@_spi(AxolotyRuntimeAdapter)
extension ZenohBinding: RuntimeLinkReportingTransport {
    /// Stores the function that takes reports about the links to other hosts.
    ///
    /// - Parameter handler: Takes a report and returns at once.
    public func setLinkHandler(_ handler: @escaping @Sendable (RuntimeTransportLinks) -> Void) async {
        stateLock.withLock { linkHandler = handler }
    }
}

extension ZenohBinding {
    /// How long a host is without links before it opens a new session, and the
    /// least time between two new sessions.
    static let defaultAloneLimitNanoseconds: UInt64 = 30_000_000_000

    /// How long after its start a link is reported.
    ///
    /// A connection is open before the subscriptions of the other host arrive. A
    /// message that is sent in between does not reach that host.
    static let linkSettleNanoseconds: UInt64 = 200_000_000

    /// Links that a poll saw for the first time, and that do not count yet.
    struct UnsettledLinks {
        let seenAtNanoseconds: UInt64
        let count: UInt32
        /// Whether the runtime must repeat its announcements for them.
        let isNewHost: Bool
    }

    /// Reads the links and reports a change. A lost link is reported at once.
    ///
    /// After the start and after a reported loss, a client announces its objects
    /// anyway. So its only new link is a router that replaced another one at once.
    func pollLinksLocked() {
        guard !isWithoutSession, let status = session.linkStatus() else { return }
        let previous = links
        links = status
        if status.count > 0 {
            aloneSinceNanoseconds = nil
        } else if aloneSinceNanoseconds == nil {
            aloneSinceNanoseconds = monotonicNowNanoseconds()
        }
        let isClient = configuration.mode == .client
        if !isClient, status.lost != previous.lost || status.count < previous.count {
            recordPossibleLossLocked()
        }
        // A link that existed when the session opened can be missing in `opened`.
        let opened = max(
            status.opened &- previous.opened, status.count > previous.count ? status.count - previous.count : 0
        )
        if opened > 0 {
            unsettledLinks.append(UnsettledLinks(
                seenAtNanoseconds: monotonicNowNanoseconds(), count: opened,
                isNewHost: !isClient || awaitsReplacedRouter
            ))
            awaitsReplacedRouter = false
        }
        if status.count == 0 { unsettledLinks.removeAll() }
        reportLinksLocked()
    }

    private func reportLinksLocked() {
        let now = monotonicNowNanoseconds()
        let settled = unsettledLinks.prefix(while: { now &- $0.seenAtNanoseconds >= Self.linkSettleNanoseconds })
        let hasNewLink = settled.contains(where: \.isNewHost)
        unsettledLinks.removeFirst(settled.count)
        let unsettledCount = unsettledLinks.reduce(0) { $0 + UInt64($1.count) }
        let settledCount = UInt32(UInt64(links.count) - min(UInt64(links.count), unsettledCount))
        // A new link that replaces a lost one does not lower the number.
        let count = max(settledCount, min(links.count, reportedLinkCount))
        guard hasNewLink || count != reportedLinkCount else { return }
        reportedLinkCount = count
        linkHandler?(RuntimeTransportLinks(count: Int(count), hasNewLink: hasNewLink))
    }

    func forgetLinksLocked() {
        aloneSinceNanoseconds = nil
        awaitsReplacedRouter = false
        unsettledLinks.removeAll()
        links = ZenohLinkStatus()
        reportLinksLocked()
    }

    /// Whether multicast must be bound again to find other hosts.
    ///
    /// Zenoh binds it to the network addresses that exist when a session opens. A
    /// host that changed its network finds nobody with the old session.
    func needsNewSessionLocked() -> Bool {
        guard configuration.mode != .client, configuration.multicastScoutingEnabled,
              let aloneSinceNanoseconds else { return false }
        return monotonicNowNanoseconds() &- aloneSinceNanoseconds >= aloneLimitNanoseconds
    }

    /// Replaces the session of a host without links, and subscribes again.
    ///
    /// The runtime stays running, because nobody is linked who could notice. The
    /// new session can fail to open, for example while the network of a listen
    /// endpoint is down. The host is then still alone, and tries again after the
    /// same time.
    func openNewSession() async {
        await withCheckedContinuation { continuation in
            sessionQueue.async {
                self.stateLock.withLock { self.replaceSessionLocked() }
                continuation.resume()
            }
        }
    }

    private func replaceSessionLocked() {
        pollLinksLocked()
        guard started, !stopping, needsNewSessionLocked() else { return }
        if !isWithoutSession { _ = session.close() }
        forgetLinksLocked()
        isWithoutSession = true
        do throws(AxolotyError) {
            try openSessionLocked()
            do throws(AxolotyError) {
                try subscribeAgainLocked()
            } catch {
                _ = session.close()
                throw error
            }
            isWithoutSession = false
            pollLinksLocked()
        } catch {
            diagnostics?.recordSessionFailure()
            aloneSinceNanoseconds = monotonicNowNanoseconds()
        }
    }

    private func subscribeAgainLocked() throws(AxolotyError) {
        if let namespace = activeNamespace {
            try declareLivelinessLocked(namespace: namespace)
            profileSubscriptions = []
            var installed: [Int] = []
            for route in ZenohBindingSupport.profileInterestRoutes(namespace: namespace) {
                installed.append(try session.subscribe(route: Array(route.utf8)))
            }
            profileSubscriptions = installed
        }
        for index in externalSubscriptions.indices {
            externalSubscriptions[index].subscription = try session.subscribe(route: externalSubscriptions[index].route)
        }
        nextSubscriptionCursor = 0
    }
}
#endif
