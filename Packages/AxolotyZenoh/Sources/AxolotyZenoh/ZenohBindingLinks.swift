// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
@_spi(AxolotyRuntimeAdapter) import Axoloty
import AxolotyZenohCore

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
    static let aloneLimitNanoseconds: UInt64 = 30_000_000_000

    /// How long after its start a link is reported.
    ///
    /// A connection is open before the subscriptions of the other host arrive. A
    /// message that is sent in between does not reach that host.
    static let linkSettleNanoseconds: UInt64 = 200_000_000

    /// Reads the links and reports a change. A lost link is reported at once.
    ///
    /// After the start and after a reported loss, a client announces its objects
    /// anyway. So its only new link is a router that replaced another one at once.
    func pollLinksLocked() {
        guard let status = session.linkStatus() else { return }
        let previous = links
        links = status
        if status.count > 0 {
            aloneSinceNanoseconds = nil
        } else if aloneSinceNanoseconds == nil {
            aloneSinceNanoseconds = monotonicNowNanoseconds()
        }
        let isClient = configuration.mode == .client
        let hasOpenedLink = status.opened != previous.opened || status.count > previous.count
        if !isClient, status.lost != previous.lost || status.count < previous.count {
            recordPossibleLossLocked()
        }
        if hasOpenedLink {
            newestLinkNanoseconds = monotonicNowNanoseconds()
            if !isClient || awaitsReplacedRouter {
                hasUnreportedNewLink = true
                awaitsReplacedRouter = false
            }
        }
        if status.count == 0 { hasUnreportedNewLink = false }
        reportLinksLocked()
    }

    private func reportLinksLocked() {
        if let newestLinkNanoseconds,
           monotonicNowNanoseconds() &- newestLinkNanoseconds >= Self.linkSettleNanoseconds {
            self.newestLinkNanoseconds = nil
        }
        let isSettled = newestLinkNanoseconds == nil
        let count = isSettled ? links.count : min(links.count, reportedLinkCount)
        let hasNewLink = isSettled && hasUnreportedNewLink
        guard hasNewLink || count != reportedLinkCount else { return }
        if hasNewLink { hasUnreportedNewLink = false }
        reportedLinkCount = count
        linkHandler?(RuntimeTransportLinks(count: Int(count), hasNewLink: hasNewLink))
    }

    func forgetLinksLocked() {
        aloneSinceNanoseconds = nil
        awaitsReplacedRouter = false
        newestLinkNanoseconds = nil
        hasUnreportedNewLink = false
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
        return monotonicNowNanoseconds() &- aloneSinceNanoseconds >= Self.aloneLimitNanoseconds
    }

    /// Replaces the session of a host without links, and subscribes again.
    ///
    /// The runtime stays running, because nobody is linked who could notice. If
    /// the new session does not open, the runtime gets a transport failure.
    func openNewSession() async {
        do throws(AxolotyError) {
            try await onSessionQueue { () throws(AxolotyError) in try self.replaceSession() }
        } catch {
            reportFailure(ZenohBindingSupport.failure(for: error))
        }
    }

    private func replaceSession() throws(AxolotyError) {
        stateLock.lock()
        defer { stateLock.unlock() }
        pollLinksLocked()
        guard started, !stopping, needsNewSessionLocked() else { return }
        _ = session.close()
        forgetLinksLocked()
        try openSessionLocked()
        if let namespace = activeNamespace {
            profileSubscriptions = try installProfileSubscriptions(namespace: namespace)
        }
        for index in externalSubscriptions.indices {
            externalSubscriptions[index].subscription = try session.subscribe(route: externalSubscriptions[index].route)
        }
        nextSubscriptionCursor = 0
        pollLinksLocked()
    }
}
#endif
