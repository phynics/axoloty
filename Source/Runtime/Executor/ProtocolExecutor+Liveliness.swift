// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Synchronization

/// Liveliness changes that the executor has not handled yet, at most one for
/// each start of a host.
final class RuntimeLivelinessChanges: Sendable {
    struct Waiting {
        /// Whether each host is alive after its last change.
        var hosts: [RuntimeHostStart: Bool] = [:]
        /// Whether changes were lost before these.
        var isIncomplete = false
        var hasTask = false
    }

    /// With more changed hosts than this, only the leases decide.
    static let maximumHosts = 512

    private let waiting = Mutex(Waiting())

    /// Adds a change.
    ///
    /// - Returns: Whether no other change waited, so this one needs a task.
    func add(_ change: RuntimeLivelinessChange) -> Bool {
        waiting.withLock { waiting in
            switch change {
            case .appeared(let host): waiting.hosts[host] = true
            case .disappeared(let host): waiting.hosts[host] = false
            case .unknown:
                waiting.hosts.removeAll()
                waiting.isIncomplete = true
            }
            if waiting.hosts.count > Self.maximumHosts {
                waiting.hosts.removeAll()
                waiting.isIncomplete = true
            }
            defer { waiting.hasTask = true }
            return !waiting.hasTask
        }
    }

    var isEmpty: Bool { waiting.withLock { !$0.hasTask } }

    func take() -> Waiting {
        waiting.withLock { waiting in
            defer { waiting = Waiting() }
            return waiting
        }
    }
}

// Hosts that the transport reports as gone (ADR 0024).
extension ProtocolExecutor {
    /// How long a token must be away before the host counts as gone. A replaced
    /// connection of a living host took up to 1.8 seconds in our measurements.
    static let absenceLimitMS: UInt64 = 2_500

    func installLiveliness() async {
        guard presencePolicy == .enabled,
              let transport = transport as? any RuntimeLivelinessReportingTransport else { return }
        let host = RuntimeHostStart(sourceID: definition.sourceID, ownerEpoch: UInt32(presenceEpoch))
        await transport.setLiveliness(of: host) { [weak self, livelinessChanges] change in
            guard livelinessChanges.add(change) else { return }
            Task { await self?.handleLivelinessChanges() }
        }
    }

    /// Notes which hosts are away. Without a session of its own, a runtime does
    /// not judge others.
    private func handleLivelinessChanges() {
        let changes = livelinessChanges.take()
        guard state == .running || state == .starting else { return }
        if changes.isIncomplete { absentHosts.removeAll() }
        let nowMS = presenceClock.nowMS()
        for (host, isAlive) in changes.hosts where host.sourceID != definition.sourceID {
            if isAlive {
                absentHosts.removeValue(forKey: host)
            } else if absentHosts[host] != nil || absentHosts.count < definition.capacities.protocolMaximumObjects {
                // Without room, the leases of this host still end its presence.
                absentHosts[host] = nowMS
            }
        }
    }

    /// Returns the hosts that were away for long enough, and forgets them.
    func takeLostHosts(nowMS: UInt64) -> [RuntimeHostStart] {
        guard !absentHosts.isEmpty else { return [] }
        let lost = absentHosts.filter { nowMS >= $0.value + Self.absenceLimitMS }.map(\.key)
        for host in lost { absentHosts.removeValue(forKey: host) }
        return lost
    }
}
