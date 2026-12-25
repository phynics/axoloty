// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire
import Foundation
import Testing
@testable import Axoloty

/// The cost of an object table of 256 rows on a host.
extension AxolotyRuntimeTests {
    /// The table is about 105 KB and is built on the stack of the caller. A
    /// secondary thread on macOS has 512 KB, and a debug build needs most of it.
    @Test("A runtime can be created on a thread with a small stack", arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func creationOnSmallStack(_ profile: WireProfile) async throws {
        let builder = try profile == .axoloty1CBOR
            ? RuntimeBuilder(sourceID: .zero, namespace: "stack", presence: RuntimePresenceConfiguration())
            : RuntimeBuilder(sourceID: .zero, namespace: "stack")
        let definition = try builder.finish()
        let (runtime, bytes) = await withCheckedContinuation { continuation in
            let thread = Thread {
                continuation.resume(returning: measuringStack {
                    AxolotyRuntime(definition: definition, transport: TestTransport(wireProfile: profile))
                })
            }
            thread.stackSize = 4 * 1024 * 1024
            thread.start()
        }
        print("object table: creation uses \(bytes) bytes of stack")
        #expect(bytes < 400 * 1024)
        try await runtime.start()
        #expect(await runtime.diagnosticsSnapshot().capabilities.maximumObjects == 256)
        await runtime.close()
    }

    /// The threads that run the actors have 512 KB on macOS. One copy of the
    /// table in a function takes 105 KB, or 209 KB in a debug build.
    @Test("A running runtime needs little stack")
    func sessionOnSmallStack() async throws {
        let sourceID = "00000000-0000-4000-8000-0000000000b1"
        let actorID = "00000000-0000-4000-8000-0000000000b2"
        let peer = "00000000-0000-4000-8000-0000000000c1"
        let object = "00000000-0000-4000-8000-0000000000c2"
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "io")
        let source = try builder.ioSource(metadata: runtimeIoSourceMetadata(sourceID), as: Bool.self)
        let actor = try builder.ioActor(metadata: runtimeIoActorMetadata(actorID), as: Bool.self) { _, _ in }
        let definition = try builder.finish()
        let runtime = AxolotyRuntime(definition: definition, transport: TestTransport())

        let executor = StackMeasuringExecutor()
        try await withTaskExecutorPreference(executor) {
            try await runtime.start()
            func receive(_ route: String, _ payload: String) async -> RuntimeReceipt {
                await runtime.receive(.profile(route: "coaty/3/io/\(route)", payload: Array(payload.utf8), nowMS: 1))
            }
            let states = try await runtime.io.associations(of: source)
            #expect(await receive("ASC:context/\(sourceID)", """
            {"ioSourceId":"\(sourceID)","ioActorId":"\(actorID)","associatingRoute":"coaty/3/io/IOV/\(sourceID)"}
            """) == .accepted)
            #expect(try await runtime.io.publish(true, from: source) == .published)
            #expect(try await runtime.io.state(of: actor).hasAssociations)
            #expect(await receive("IOV/\(sourceID)", "true") == .accepted)
            #expect(await receive("ADV:CoatyObject/\(peer)", """
            {"object":{"objectId":"\(object)","coreType":"CoatyObject","objectType":"com.example.Object","name":"a"}}
            """) == .accepted)
            #expect(await receive("DAD/\(peer)", #"{"objectIds":["\#(object)"]}"#) == .accepted)
            let requestIDs = try ["d1", "d2"].map { suffix in
                try #require(UUID16(parsing: "00000000-0000-4000-8000-0000000000\(suffix)"))
            }
            for id in requestIDs {
                let discover = RuntimeRequest.discover(
                    correlationID: id, payload: Array(#"{"objectTypes":["com.example.Object"]}"#.utf8), timeoutMS: 10
                )
                #expect(await runtime.request(discover, nowMS: 1) == .accepted)
            }
            #expect(await runtime.cancel(correlationID: requestIDs[0]))
            #expect(await runtime.expire(nowMS: 100))
            #expect(await runtime.conformanceObservation().state.activeObjectIDs.count == 2)
            await runtime.reconnect()
            #expect(await runtime.diagnosticsSnapshot().activeObjects == 2)
            _ = states
            await runtime.close()
        }
        let bytes = await executor.finish()
        print("object table: a session uses \(bytes) bytes of stack")
        #expect(bytes < 100 * 1024)
    }

    /// Prints the time of the steps that compare every object with every other
    /// one. It asserts no time.
    @Test func fullTableWithAssociations() async throws {
        let source = "00000000-0000-4000-8000-0000000000b1"
        // One frame that names 255 objects needs a hosted payload limit.
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "io", capacities: RuntimeCapacities(
            hosted: RuntimeHostedLimits(maximumPayloadBytes: 65_536), base: RuntimeCapacities()
        ))
        _ = try builder.ioSource(metadata: runtimeIoSourceMetadata(source), as: Bool.self)
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())
        try await runtime.start()
        let peer = "00000000-0000-4000-8000-0000000000c1"
        func object(_ index: Int) -> String { String(format: "00000000-0000-4000-9000-%012d", index) }

        // The source endpoint takes one row. The other 255 are actors of one peer.
        for index in 1...255 {
            let payload = """
            {"object":{"objectId":"\(object(index))","coreType":"IoActor","objectType":"coaty.IoActor","name":"a","valueType":"v"}}
            """
            try #require(await runtime.receive(.profile(
                route: "coaty/3/io/ADV:IoActor/\(peer)", payload: Array(payload.utf8), nowMS: 1
            )) == .accepted)
        }
        for index in 1...64 {
            let payload = #"{"ioSourceId":"\#(source)","ioActorId":"\#(object(index))","associatingRoute":"external/\#(index)"}"#
            try #require(await runtime.receive(.profile(
                route: "coaty/3/io/ASC:context/\(source)", payload: Array(payload.utf8), nowMS: 1
            )) == .accepted)
        }
        #expect(await runtime.diagnosticsSnapshot().activeObjects == 256)

        let withdrawn = (1...255).map { "\"\(object($0))\"" }.joined(separator: ",")
        let start = ContinuousClock.now
        #expect(await runtime.receive(.profile(
            route: "coaty/3/io/DAD/\(peer)", payload: Array(#"{"objectIds":[\#(withdrawn)]}"#.utf8), nowMS: 1
        )) == .accepted)
        print("object table: withdrawal of 255 objects and 64 associations=\(ContinuousClock.now - start)")
        #expect(await runtime.diagnosticsSnapshot().activeObjects == 1)
        #expect(await runtime.conformanceObservation().state.associationSourceIDs.isEmpty)
        await runtime.close()
    }
}

/// Fills the unused stack of the current thread, runs the body, and counts the
/// bytes that the body changed. The thread needs more than 3 MB of stack.
private func measuringStack<Value>(_ body: () -> Value) -> (Value, Int) {
    var marker: UInt8 = 0
    let top = withUnsafeMutablePointer(to: &marker) { UInt(bitPattern: $0) } - 16 * 1024
    let size = 3 * 1024 * 1024
    guard let bottom = UnsafeMutableRawPointer(bitPattern: top - UInt(size)) else {
        preconditionFailure("the stack is not at address zero")
    }
    memset(bottom, 0xA5, size)
    let value = body()
    let bytes = bottom.assumingMemoryBound(to: UInt8.self)
    var untouched = 0
    while untouched < size, bytes[untouched] == 0xA5 { untouched += 1 }
    return (value, size - untouched + 16 * 1024)
}

/// Runs all jobs on one thread and reports how much of its stack they used.
private final class StackMeasuringExecutor: TaskExecutor, @unchecked Sendable {
    private let lock = NSCondition()
    private var jobs: [UnownedJob] = []
    private var isFinished = false
    private var bytes: Int?

    init() {
        let thread = Thread { [self] in
            let (_, used) = measuringStack {
                while let job = next() { job.runSynchronously(on: asUnownedTaskExecutor()) }
            }
            lock.withLock {
                bytes = used
                lock.broadcast()
            }
        }
        thread.stackSize = 4 * 1024 * 1024
        thread.start()
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        lock.withLock {
            jobs.append(job)
            lock.broadcast()
        }
    }

    /// Ends the thread after the queued jobs.
    func finish() async -> Int {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread { [self] in
                let used = lock.withLock {
                    isFinished = true
                    lock.broadcast()
                    while bytes == nil { lock.wait() }
                    return bytes ?? 0
                }
                continuation.resume(returning: used)
            }
        }
    }

    private func next() -> UnownedJob? {
        lock.withLock {
            while jobs.isEmpty, !isFinished { lock.wait() }
            return jobs.isEmpty ? nil : jobs.removeFirst()
        }
    }
}
