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
