// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire
import Testing

// Reference for facts the public scopes cannot supply. Stamps here come
// from the script at commit, never from the order of independently read queues.
private struct ReaderProjection {
    struct Key: Hashable {
        let source: UUID16
        let object: UUID16
    }

    struct Stamp {
        let generation: Int
        let ordinal: Int
        let round: Int
        let commit: UInt64
    }

    struct Entry {
        var revision = 0
        var advertised = false
        var tracked: Bool?
        var answer: [UInt8]?
        var reading: UInt64?
        var fencedRound: Int?
    }

    enum Output: Equatable {
        case changed(Int, [Key])
        case gap
    }

    let keyLimit: Int
    let changeLimit: Int
    let byteLimit: Int
    let workLimit: Int
    private(set) var entries: [Key: Entry] = [:]
    private(set) var generation = 0
    private(set) var ordinal = 0
    private(set) var round = 0
    private var end: UInt64 = 0
    private var unread: [Output] = []
    private var changes = 0
    private var failed = false
    private var applied = 0

    init(keys: Int = 4, changes: Int = 16, bytes: Int = 2_048, work: Int = 4) {
        keyLimit = keys
        changeLimit = changes
        byteLimit = bytes
        workLimit = work
    }

    mutating func start(at time: UInt64) {
        round += 1
        end = time + 5_000
        entries = entries.filter { $0.value.fencedRound == nil }
    }

    mutating func stamp(at time: UInt64) -> Stamp {
        ordinal += 1
        return Stamp(generation: generation, ordinal: ordinal, round: round, commit: time)
    }

    mutating func interrupt() {
        generation += 1
        end = 0
        entries.removeAll()
        if !failed {
            changes = 0
            unread.removeAll()
        }
    }

    // Single serial decoder. A payload can finish after the deadline.
    // Admission used the commit time, and a reset still wins during decode.
    mutating func answer(_ key: Key, raw: [UInt8], stamp: Stamp) {
        guard stamp.generation == generation, stamp.round == round, stamp.commit < end,
              entries[key]?.fencedRound != round, stamp.ordinal > applied else { return }
        var entry = entries[key] ?? Entry()
        entry.answer = raw
        publish([key], replacing: entry, stamp: stamp)
    }

    mutating func advertise(_ key: Key, matchesType: Bool = true, stamp: Stamp) {
        guard matchesType else {
            endKeys([key], stamp: stamp)
            return
        }
        publish([key], replacing: Entry(advertised: true, tracked: true), stamp: stamp)
    }

    mutating func endKeys(_ keys: [Key], stamp: Stamp, timerRevision: Int? = nil) {
        guard keys.count <= workLimit else { return gap() }
        var batch: [Key] = []
        for key in keys {
            guard let entry = entries[key], entry.fencedRound == nil,
                  timerRevision == nil || timerRevision == entry.revision else { continue }
            if !batch.contains(key) { batch.append(key) }
        }
        if !batch.isEmpty { publish(batch, replacing: Entry(fencedRound: round), stamp: stamp) }
    }

    mutating func reading(_ key: Key, receipt: UInt64, valid: Bool, stamp: Stamp) {
        guard valid, var entry = entries[key], entry.advertised else { return }
        entry.reading = receipt
        publish([key], replacing: entry, stamp: stamp)
    }

    func fresh(_ key: Key, at time: UInt64) -> Bool {
        guard let receipt = entries[key]?.reading, time >= receipt else { return false }
        return time - receipt < 6_000
    }

    mutating func next() -> Output? {
        guard !unread.isEmpty else { return nil }
        let output = unread.removeFirst()
        if case let .changed(_, batch) = output { changes -= batch.count }
        return output
    }

    private mutating func publish(_ keys: [Key], replacing value: Entry, stamp: Stamp) {
        guard !failed, stamp.generation == generation, stamp.ordinal > applied else { return }
        let added = keys.count { entries[$0] == nil }
        let held = entries.reduce(0) { $0 + (keys.contains($1.key) ? 0 : $1.value.answer?.count ?? 0) }
        guard added <= keyLimit - entries.count, keys.count <= changeLimit - changes,
              (value.answer?.count ?? 0) <= byteLimit - held else { return gap() }
        applied = stamp.ordinal
        var entry = value
        entry.revision = applied
        for key in keys { entries[key] = entry }
        changes += keys.count
        unread.append(.changed(applied, keys))
    }

    private mutating func gap() {
        guard !failed else { return }
        failed = true
        entries.removeAll()
        changes = 0
        unread = [.gap]
    }
}

private struct ReaderEpisode {
    // Retain only the two episodes exercised in this bounded script.
    private(set) var starts: [UInt64] = []
    private(set) var exhausted = 0
    private var pending = false
    private var lastReading: UInt64?
    private var stale = false
    private var attempts = 0
    private var due: UInt64 = 0

    mutating func trigger() { pending = true }

    mutating func read(at time: UInt64) {
        if stale { trigger() }
        stale = false
        lastReading = time
    }

    mutating func tick(_ time: UInt64) {
        if !stale, time - (lastReading ?? 0) >= 6_000 {
            stale = true
            trigger()
        }
        guard time >= due else { return }
        if attempts == 3 {
            exhausted += 1
            attempts = 0
        }
        guard attempts != 0 || pending else { return }
        // A trigger after an attempt starts can only be met by a later one.
        pending = false
        precondition(starts.count < 6)
        starts.append(time)
        due = time + 5_000
        attempts += 1
    }
}

extension AxolotyRuntimeTests {
    struct ReaderProjectionTests {
        private let first = UUID16(parsing: "11111111-1111-4111-8111-100000000000")!
        private let other = UUID16(parsing: "22222222-1111-4111-8111-100000000000")!
        private var key: ReaderProjection.Key { .init(source: first, object: first) }
        private var sibling: ReaderProjection.Key { .init(source: other, object: first) }

        @Test("W2 order survives a tied clock, an old timer and wrap", arguments: [UInt64(7), UInt64(UInt32.max) + 1])
        func tiedClock(time: UInt64) {
            for expireFirst in [false, true] {
                var reader = ReaderProjection()
                reader.advertise(key, stamp: reader.stamp(at: time - 1))
                let old = reader.entries[key]?.revision
                if expireFirst { reader.endKeys([key], stamp: reader.stamp(at: time), timerRevision: old) }
                reader.advertise(key, stamp: reader.stamp(at: time))
                if !expireFirst { reader.endKeys([key], stamp: reader.stamp(at: time), timerRevision: old) }
                #expect(reader.entries[key]?.advertised == true)
                reader.endKeys([key], stamp: reader.stamp(at: time))
                #expect(reader.entries[key]?.advertised == false)
                #expect(reader.next() == .changed(1, [key]))
                if expireFirst { #expect(reader.next() == .changed(2, [key])) }
                #expect(reader.next() == .changed(expireFirst ? 3 : 2, [key]))
                #expect(reader.next() == .changed(4, [key]))
            }
        }

        @Test("W3 and W6 commit deadline, delayed decode and reset")
        func committedAnswer() {
            for time: UInt64 in [4_999, 5_000, 5_001] {
                for interrupted in [true, false] {
                    var reader = ReaderProjection()
                    reader.start(at: 0)
                    let stamp = reader.stamp(at: time)
                    // Receipt was at 4,999 regardless of the executor delay.
                    // The scripted decoder only finishes at 5,001.
                    if interrupted {
                        reader.interrupt()
                        reader.start(at: 5_001)
                    }
                    reader.answer(key, raw: [1], stamp: stamp)
                    #expect((reader.entries[key] != nil) == (time < 5_000 && !interrupted))
                    #expect(reader.entries[key]?.tracked == nil)
                }
            }
        }

        @Test("W4 an end fences only a known key in its current round", arguments: [false, true])
        func withdrawal(replaced: Bool) {
            var reader = ReaderProjection()
            reader.start(at: 0)
            reader.endKeys([key], stamp: reader.stamp(at: 1))
            #expect(reader.entries.isEmpty)
            reader.advertise(key, stamp: reader.stamp(at: 2))
            if replaced {
                reader.advertise(key, matchesType: false, stamp: reader.stamp(at: 3))
            } else {
                reader.endKeys([key], stamp: reader.stamp(at: 3))
            }
            reader.answer(key, raw: [1], stamp: reader.stamp(at: 4))
            reader.answer(sibling, raw: [2], stamp: reader.stamp(at: 4))
            #expect(reader.entries[key]?.answer == nil)
            #expect(reader.entries[sibling]?.answer == [2])
            reader.start(at: 5_000)
            reader.answer(key, raw: [3], stamp: reader.stamp(at: 5_001))
            #expect(reader.entries[key]?.answer == [3])
            #expect(reader.entries[key]?.advertised == false)
        }

        @Test("W5 receipt age is independent of the answer and other sources")
        func staleReading() {
            var reader = ReaderProjection()
            reader.start(at: 0)
            reader.advertise(key, stamp: reader.stamp(at: 0))
            reader.advertise(sibling, stamp: reader.stamp(at: 0))
            let paused = reader.stamp(at: 0)
            reader.reading(key, receipt: 0, valid: true, stamp: paused)
            #expect(!reader.fresh(key, at: 8_000))
            reader.answer(key, raw: [1], stamp: reader.stamp(at: 4_000))
            reader.reading(sibling, receipt: 8_000, valid: true, stamp: reader.stamp(at: 8_000))
            reader.reading(.init(source: first, object: other), receipt: 8_000, valid: true, stamp: reader.stamp(at: 8_000))
            reader.reading(key, receipt: 8_000, valid: false, stamp: reader.stamp(at: 8_000))
            #expect(!reader.fresh(key, at: 8_000))
            #expect(!reader.fresh(key, at: UInt64(UInt32.max) + 1))
            #expect(reader.fresh(sibling, at: 8_000))
            var missing = ReaderEpisode()
            for time: UInt64 in [5_999, 6_000, 6_001] { missing.tick(time) }
            #expect(missing.starts == [6_000])
        }

        @Test("W7 coalesce triggers and retain the last one at exhaustion", arguments: [UInt64(14_999), 15_001])
        func recovery(at arrival: UInt64) {
            var episode = ReaderEpisode()
            episode.trigger()
            episode.trigger()
            for time: UInt64 in [0, 5_000, 6_000, 10_000] { episode.tick(time) }
            #expect(episode.starts == [0, 5_000, 10_000])
            if arrival < 15_000 { episode.read(at: arrival) }
            episode.tick(15_000)
            #expect(episode.exhausted == 1)
            if arrival > 15_000 { episode.read(at: arrival) }
            episode.tick(15_001)
            episode.read(at: 15_002)
            episode.tick(15_002)
            #expect(episode.starts == [0, 5_000, 10_000, max(arrival, 15_000)])
        }

        @Test("L1 batch admission is atomic and the terminal gap needs no new traffic")
        func batchLimits() {
            for limit in ["key", "bytes", "work", "changes"] {
                var reader = ReaderProjection(keys: limit == "key" ? 1 : 2, changes: 3, bytes: limit == "bytes" ? 1 : 2,
                                              work: limit == "work" ? 2 : 3)
                reader.start(at: 0)
                reader.answer(key, raw: [1], stamp: reader.stamp(at: 1))
                reader.answer(sibling, raw: [2], stamp: reader.stamp(at: 2))
                if limit == "work" { _ = reader.next() }
                reader.endKeys([key, key, sibling], stamp: reader.stamp(at: 3))
                #expect(reader.entries.isEmpty)
                #expect(reader.next() == .gap)
                #expect(reader.next() == nil)
            }
            print("reader layout coordinator=\(MemoryLayout<ReaderProjection>.stride) key=\(MemoryLayout<ReaderProjection.Key>.stride) "
                + "entry=\(MemoryLayout<ReaderProjection.Entry>.stride) output=\(MemoryLayout<ReaderProjection.Output>.stride)")
        }
    }
}
