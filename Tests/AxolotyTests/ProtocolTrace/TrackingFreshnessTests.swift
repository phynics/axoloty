// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire
import Testing
@_spi(AxolotyExperimental) @testable import Axoloty

// Host-only oracle for one fixed key. Only the input script knows when a
// genuine Advertise committed. The projection gets a bit, never this time.
private struct TrialRenewals {
    var last: Int?

    func recent(at time: Int) -> Bool {
        guard let last else { return false }
        return (0...20_000).contains(time - last)
    }
}

private struct TrialProtection {
    enum Status { case active, removed, inconclusive }

    private(set) var until = 45_000  // Direct initial delivery at 0.
    private var previous = 0
    private var status = Status.active

    mutating func delivered(at time: Int) {
        until = max(until, time + 45_000)
    }

    // nil means no usable read. An absent row is a valid observation.
    mutating func apply(
        managed: Bool?, recent: Bool, requested: Int, sampled: Int,
        sweepDelay: Int = 0, observationDelay: Int = 0, applicationDelay: Int = 0
    ) -> Status {
        guard status == .active else { return status }
        guard let managed, (0...1_000).contains(sampled - requested),
              (0...1_000).contains(sampled - previous),
              sweepDelay + observationDelay + applicationDelay <= 10_000 else {
            status = .inconclusive
            return status
        }
        previous = sampled
        if managed && recent { until = max(until, requested + 25_000) }
        if !managed && sampled >= until { status = .removed }
        return status
    }
}

extension ProtocolTraceTests {
    @Test("G8 with a test-only bit for genuine committed renewals", arguments: [false, true])
    func trackingFreshness(healthy: Bool) async throws {
        let clock = PresenceTestClock()
        let builder = try presenceBuilder(capacities: RuntimeCapacities(protocolMaximumObjects: 1))
        let host = AxolotyRuntime(
            definition: try builder.finish(), transport: TestTransport(wireProfile: .axoloty1CBOR),
            presence: RuntimePresenceEnvironment(clock: clock.clock)
        )
        try await host.start()
        let peer = try #require(UUID16(parsing: "11111111-1111-4111-8111-100000000000"))
        let frame = try presenceAdvertiseFrame(peer, leaseMS: 45_000)
        var renewals = TrialRenewals()
        var protection = TrialProtection()
        var removal: Int?
        var times = Set(stride(from: 0, through: 55_000, by: 1_000))
        let commits: Set<Int> = [5_010, 15_010, 25_010, 35_010, 45_010]
        times.formUnion(commits)
        times.formUnion([44_975, 45_015, 45_025, 55_001, 55_010])
        for time in times.sorted() {
            try await clock.tick(at: UInt64(time + 25))
            if time == 0 || (healthy && (commits.contains(time) || time == 55_010)) {
                try #require(await host.receive(frame) == .accepted)
                renewals.last = time
                if time == 55_010 { protection.delivered(at: time) }
            }
            if time == 45_015 {
                let object = try presenceObject(trialObject)
                try #require(await host.advertise(objectID: trialObject, object: object, leaseMS: 45_000) == .accepted)
            }
            let rows = try #require(await host.peerTrackingSnapshot()).objects
            let managed = rows.contains { $0.sourceID == peer && $0.objectID == peer && $0.hasPresenceLease }
            #expect(managed == (time < 45_015))
            let bit = managed && renewals.recent(at: time)
            let status = protection.apply(managed: managed, recent: bit, requested: time, sampled: time)
            #expect(status != .inconclusive)
            if status == .removed && removal == nil { removal = time }
            if healthy { #expect(status == .active) }
        }
        #expect(removal == (healthy ? nil : 45_015))
        #expect(protection.until == (healthy ? 100_010 : 45_000))
        await host.close()
    }

    @Test("G8 varies sweep, request and sample phases independently")
    func trackingFreshnessPhases() {
        var pairs = 0
        for sweep in 4...49 {
            for offset in 2...(sweep - 2) {
                pairs += 1
                let displacement = 45_001 + offset
                let response = 55_000 + offset
                #expect(displacement < 45_000 + sweep)
                #expect(response > 55_001)
                for lag in [0, 500, 999] {
                    for delay in [0, 1_000] {
                        let lastSample = displacement - 1 - lag
                        var lost = TrialProtection()
                        var live = TrialProtection()
                        var time = lastSample % 1_000
                        while time <= lastSample {
                            let request = max(0, time - delay)
                            let first = 5_000 + offset
                            let commit = time < first ? 0 : first + ((time - first) / 10_000) * 10_000
                            _ = live.apply(managed: true, recent: TrialRenewals(last: commit).recent(at: time),
                                           requested: request, sampled: time)
                            _ = lost.apply(managed: true, recent: TrialRenewals(last: 0).recent(at: time),
                                           requested: request, sampled: time)
                            time += 1_000
                        }
                        let absent = lost.apply(managed: false, recent: false, requested: time - delay, sampled: time,
                                                sweepDelay: sweep, observationDelay: 1_000, applicationDelay: 1_000)
                        #expect(absent == .removed)
                        #expect(time + 1_000 <= 55_001)
                        #expect(lost.until == 45_000)
                        #expect(live.until >= displacement + 23_000)
                        while time <= response + 1_000 {
                            let state = live.apply(managed: false, recent: false, requested: time - delay, sampled: time)
                            #expect(state == .active)
                            time += 1_000
                        }
                    }
                }
            }
        }
        #expect(pairs == 1_081)
    }

    @Test("Unavailable, late or interrupted observations cannot certify the bound")
    func trackingFreshnessLimits() {
        var atLimit = TrialProtection()
        #expect(atLimit.apply(managed: true, recent: true, requested: 0, sampled: 1_000,
                              sweepDelay: 8_000, observationDelay: 1_000, applicationDelay: 1_000) == .active)
        for (row, query, sample, delay) in [(nil as Bool?, 0, 0, 0), (true, 0, 500, 10_001),
                                             (true, 1, 1_001, 0), (true, -1, 1_000, 0)] {
            var protection = TrialProtection()
            let state = protection.apply(managed: row, recent: false, requested: query, sampled: sample, sweepDelay: delay)
            #expect(state == .inconclusive)
            #expect(protection.apply(managed: true, recent: true, requested: 0, sampled: 0) == .inconclusive)
        }
        let resumed = TrialRenewals()
        #expect(!resumed.recent(at: 0))
    }
}
