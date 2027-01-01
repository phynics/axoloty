// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// What ``AxolotyRuntime/withRunning(reconnect:_:)`` and
/// ``AxolotyRuntime/start(reconnect:)`` do when a running runtime loses its
/// connection.
///
/// The policy does not cover the first connection or a terminal failure.
/// `withRunning` throws both. `start(reconnect:)` throws the first, and a later
/// terminal failure shows in ``AxolotyRuntime/states()``.
public struct RuntimeReconnectPolicy: Sendable, Equatable {
    struct Backoff: Sendable, Equatable {
        let initial: Duration
        let maximum: Duration
    }

    let backoff: Backoff?

    /// Leaves the runtime in ``RuntimeState/reconnecting``. The application
    /// must call ``AxolotyRuntime/reconnect()``.
    public static let manual = Self(backoff: nil)

    /// Reconnects until it succeeds, and waits longer after each failed attempt.
    ///
    /// The wait doubles up to `maximum` and starts again from `initial` after
    /// the runtime is running. Each wait is shortened by a random part of up to
    /// one half, so many clients do not reconnect at the same moment.
    ///
    /// - Parameters:
    ///   - initial: The wait before the first attempt, at least one millisecond.
    ///   - maximum: The longest wait, at least `initial`.
    /// - Returns: The policy.
    public static func backoff(
        initial: Duration = .milliseconds(500), maximum: Duration = .seconds(30)
    ) -> Self {
        let initial = max(initial, .milliseconds(1))
        return Self(backoff: Backoff(initial: initial, maximum: max(initial, maximum)))
    }
}

/// The waits of the automatic reconnect. Tests replace them.
struct RuntimeReconnectTiming: Sendable {
    /// How long a transport with recovery notifications may recover by itself.
    var recoveryGracePeriod: Duration = .seconds(10)
    var jitter: @Sendable (Duration) -> Duration = { $0 * Double.random(in: 0.5...1) }
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
}

/// The automatic reconnect of one runtime.
struct RuntimeAutomaticReconnect {
    let backoff: RuntimeReconnectPolicy.Backoff
    let timing: RuntimeReconnectTiming
    var nextWait: Duration
    /// The wait before the next attempt. Leaving `.reconnecting` cancels it.
    var timer: Task<Void, Never>?

    init?(policy: RuntimeReconnectPolicy, timing: RuntimeReconnectTiming) {
        guard let backoff = policy.backoff else { return nil }
        self.backoff = backoff
        self.timing = timing
        nextWait = backoff.initial
    }

    mutating func takeNextWait() -> Duration {
        defer { nextWait = min(nextWait * 2, backoff.maximum) }
        return timing.jitter(nextWait)
    }
}

extension ProtocolExecutor {
    /// Follows a lifecycle transition: only `.reconnecting` has a timer.
    func updateAutomaticReconnect() {
        automaticReconnect?.timer?.cancel()
        automaticReconnect?.timer = nil
        guard state == .reconnecting, var retry = automaticReconnect else { return }
        retry.nextWait = retry.backoff.initial
        let grace = transport.capabilities.contains(.recoveryNotifications)
            ? retry.timing.recoveryGracePeriod : .zero
        let wait = max(grace, retry.takeNextWait())
        automaticReconnect = retry
        scheduleAutomaticReconnect(after: wait)
    }

    private func scheduleAutomaticReconnect(after wait: Duration) {
        guard let sleep = automaticReconnect?.timing.sleep else { return }
        automaticReconnect?.timer = Task { [weak self] in
            guard (try? await sleep(wait)) != nil else { return }
            await self?.reconnectAutomatically()
        }
    }

    private func reconnectAutomatically() async {
        // A cancelled timer belongs to a loss that has ended.
        guard !Task.isCancelled, state == .reconnecting else { return }
        automaticReconnect?.timer = nil
        // An explicit reconnect or a transport recovery that still runs goes first.
        if !isRestoringSession { await reconnect(cause: .transportFailure) }
        // A new loss during the attempt has its own timer.
        guard state == .reconnecting, automaticReconnect?.timer == nil,
              let wait = automaticReconnect?.takeNextWait() else { return }
        scheduleAutomaticReconnect(after: wait)
    }
}
