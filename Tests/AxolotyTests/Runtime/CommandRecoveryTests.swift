// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire
import Foundation
import Synchronization
import Testing

private let profiles: [WireProfile] = [.coaty3JSON, .axoloty1CBOR]
private let typeName = "com.example.Switch"
private let operation = "switch.set"
private let switchID = UUID16(parsing: "11111111-1111-4111-8111-111111111111")!
private let firstID = UUID16(parsing: "00000000-0000-4000-8000-00000000000a")!
private let secondID = UUID16(parsing: "00000000-0000-4000-8000-00000000000b")!

private let switchCodec = RuntimeValueCodec<UUID16>.object(
    encode: { id, writer in
        try writer.beginObject()
        try RuntimeWirePayload.writeStringField(&writer, "coreType", "CoatyObject")
        try writer.writeComma()
        try RuntimeWirePayload.writeStringField(&writer, "name", "probe")
        try writer.writeComma()
        try writer.writeUUIDField("objectId", id)
        try writer.writeComma()
        try RuntimeWirePayload.writeStringField(&writer, "objectType", typeName)
        try writer.endObject()
    },
    decode: { reader, _ in
        guard let id = reader.readUUID("objectId") else {
            throw RuntimeContractError.undecodable(reason: "missing switch ID")
        }
        return id
    }
)

private enum Command: CaseIterable, Sendable {
    case call, update

    var event: String { self == .call ? "CLL" : "UPD" }
    var answer: String { self == .call ? "RTN" : "CPL" }
    var copies: Int { self == .call ? 1 : 2 }

    func payload(_ wire: WireCodec) throws -> [UInt8] {
        switch self {
        case .call: try RuntimeContractWire.callPayload(switchID, using: switchCodec, wire: wire)
        case .update: try RuntimeContractWire.updatePayload(switchID, using: switchCodec, objectType: typeName, wire: wire)
        }
    }
}

private enum Fault: CaseIterable, Sendable {
    case refused, lostReplies, onlySecond, remoteError, malformed, cancelBeforeReply, cancelInAcceptance
}

/// Each handler records its own invocations. An append is a non-idempotent
/// effect, even if the caller never sees the answer. A refusal makes no edit.
private actor ProviderLog {
    private(set) var calls: [UUID16] = []
    private(set) var edits: [[UInt8]] = []

    func handle(_ invocation: RuntimeInvocation, command: Command, fault: Fault) throws -> RuntimeHandlerResult {
        guard case .deliver(let delivery) = invocation.action,
              let id = delivery.routingKey.correlationID else {
            Issue.record("Missing request delivery")
            return .noResponse
        }
        calls.append(id)
        if fault == .remoteError { return .remoteError(code: 41, message: "refused") }
        edits.append(delivery.payload)
        let wire = invocation.codec
        if fault == .malformed {
            // A valid envelope with an object that the result codec must refuse.
            let key = command == .call ? "result" : "object"
            let bytes = wire.profile == .coaty3JSON
                ? Array(#"{"\#(key)":{}}"#.utf8)
                : [0xA1, 0x66] + Array(key.utf8) + [0xA0]
            return .response(bytes)
        }
        if command == .update { return .response(delivery.payload) }
        return .response(try RuntimeContractWire.returnPayload(switchID, using: switchCodec, wire: wire))
    }
}

private struct Peer: Sendable {
    let runtime: AxolotyRuntime
    let transport: TestTransport
    let log: ProviderLog

    init(_ id: UUID16, _ profile: WireProfile, serving command: Command? = nil, fault: Fault = .onlySecond) throws {
        let log = ProviderLog()
        self.log = log
        var builder = try RuntimeBuilder(sourceID: id, namespace: "commands")
        if let command {
            let selector: RuntimeResponderSelector = command == .call ? .call(operation: operation) : .update
            try builder.respond(to: selector) { invocation in
                try await log.handle(invocation, command: command, fault: fault)
            }
        }
        transport = TestTransport(wireProfile: profile)
        runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
    }

    func waitFor(_ event: String, count: Int = 1) async throws -> [RuntimeOutboundMessage] {
        try await waitUntil("\(count) \(event) handoffs") {
            await transport.publications().filter { routeEventType($0.route) == event }.count >= count
        }
        return await transport.publications().filter { routeEventType($0.route) == event }
    }

    func receive(_ message: RuntimeOutboundMessage) async -> RuntimeReceipt {
        await runtime.receive(.profile(route: message.route, payload: message.payload, nowMS: monotonicNowMS()))
    }

    /// Drain through a later handoff on the same FIFO, without a quiet-time guess.
    func barrier() async throws {
        let empty = try RuntimeWirePayload.emptyObject(profile: transport.wireProfile)
        try await runtime.publish(.channel(identifier: "barrier", payload: empty)).requireAdmission()
        _ = try await waitFor("CHN")
    }
}

private func exercise<Reply: Sendable & Equatable>(
    _ command: Command, request: RuntimeScopedRequest<Reply>, expected: Reply,
    profile: WireProfile, fault: Fault
) async throws {
    let caller = try Peer(.zero, profile)
    let first = try Peer(firstID, profile, serving: command)
    let second = try Peer(secondID, profile, serving: command, fault: fault)
    defer {
        await caller.runtime.close()
        await first.runtime.close()
        await second.runtime.close()
    }
    try await first.runtime.start()
    try await second.runtime.start()
    let deadline = ContinuousClock.now.advanced(by: .seconds(20))
    if fault == .refused {
        // A valid command at a stopped caller must never enter the send queue.
        do {
            _ = try await caller.runtime.collect(request, limit: 1, deadline: deadline)
            Issue.record("Stopped caller admitted a command")
        } catch {
            guard case .notAdmitted(let failure) = error else { throw error }
            #expect(failure.receipt == .rejected(.notRunning(.stopped)))
        }
        try await caller.runtime.start()
        try await caller.barrier()
        #expect(await caller.transport.sentCount() == 1)
        for provider in [first, second] {
            #expect(await provider.log.calls.isEmpty)
            #expect(await provider.log.edits.isEmpty)
        }
        return
    }

    try await caller.runtime.start()
    let seen = Mutex<[UUID16]>([])
    let result = Task {
        try await caller.runtime.collect(request, limit: 1, accepting: { event in
            seen.withLock { $0.append(event.context.sourceID) }
            guard event.context.sourceID == secondID else { return false }
            if fault == .cancelInAcceptance { withUnsafeCurrentTask { $0?.cancel() } }
            return true
        }, deadline: deadline)
    }
    defer { result.cancel() }

    let sent = try await caller.waitFor(command.event, count: command.copies)
    try #require(sent.count == command.copies)
    let ids = try sent.map { message in
        try #require(UUID16(parsing: String(message.route.split(separator: "/").last ?? "")))
    }
    #expect(Set(ids).count == command.copies)
    #expect(Set(await caller.runtime.conformanceObservation().state.pendingCorrelationIDs) == Set(ids))
    let payload = try command.payload(WireCodec(profile: profile))
    #expect(sent.allSatisfy { $0.payload == payload })

    // Deliver both routes before releasing any reply. Each provider finishes
    // one invocation before receiving the next, even with a concurrency of one.
    for (index, message) in sent.enumerated() {
        for provider in [first, second] {
            try #require(await provider.receive(message) == .accepted)
            _ = try await provider.waitFor(command.answer, count: index + 1)
        }
    }
    let repliesA = await first.transport.publications()
    let repliesB = await second.transport.publications()
    for replies in [repliesA, repliesB] {
        try #require(replies.count == command.copies)
        #expect(replies.map { $0.route.split(separator: "/").last } == sent.map { $0.route.split(separator: "/").last })
    }
    let applied = sent.map(\.payload)
    func checkProviders() async {
        #expect(await first.log.calls == ids)
        #expect(await second.log.calls == ids)
        #expect(await first.log.edits == applied)
        #expect(await second.log.edits == (fault == .remoteError ? [] : applied))
    }
    await checkProviders()

    switch fault {
    case .lostReplies:
        await caller.runtime.reconnect()
    case .cancelBeforeReply:
        result.cancel()
    default:
        try #require(await caller.receive(repliesA[0]) == .accepted)
        try #require(await caller.receive(repliesB[command.copies - 1]) == .accepted)
    }
    let collected = try await result.value
    #expect(collected.droppedReplies == 0)
    if fault == .lostReplies || fault == .cancelBeforeReply {
        #expect(collected.completion == (fault == .lostReplies ? .disconnected : .cancelled))
        #expect(collected.replies.isEmpty)
        #expect(seen.withLock { $0.isEmpty })
    } else {
        #expect(collected.completion == .limitReached)
        try #require(collected.replies.count == 1)
        let winner = collected.replies[0]
        #expect(winner.context.sourceID == secondID)
        #expect(seen.withLock { $0 } == [firstID, secondID])
        switch (fault, winner.result) {
        case (.remoteError, .failure(.remote(code: 41, message: "refused"))),
             (.malformed, .failure(.undecodable)): break
        case (.onlySecond, .success(let value)), (.cancelInAcceptance, .success(let value)):
            #expect(value == expected)
        default: Issue.record("Unexpected reply \(winner.result) for \(fault)")
        }
    }

    #expect(await caller.runtime.conformanceObservation().state.pendingCorrelationIDs.isEmpty)
    #expect(await caller.runtime.diagnosticsSnapshot().pendingRequests == 0)
    if fault != .lostReplies { await caller.runtime.reconnect() }
    try await caller.barrier()
    #expect(await caller.transport.startCount() == 2)
    // Replaying even one copy fails this check. Forward any extra commands as
    // well, so a transport replay is visible in both providers' effect logs.
    let all = await caller.transport.publications().filter { routeEventType($0.route) == command.event }
    #expect(all == sent)
    for (index, extra) in all.dropFirst(sent.count).enumerated() {
        for provider in [first, second] {
            _ = await provider.receive(extra)
            _ = try await provider.waitFor(command.answer, count: sent.count + index + 1)
        }
    }
    await checkProviders()
    for late in repliesA + repliesB {
        #expect(await caller.receive(late) == .rejected(.protocol(.correlationMismatch)))
    }
}

extension AxolotyRuntimeTests {
    @Test("Call effects survive a lost answer without reconnect replay", arguments: profiles, Fault.allCases)
    private func commandRecoveryCall(profile: WireProfile, fault: Fault) async throws {
        let contract = try RuntimeCallContract(operation: operation, parameters: switchCodec, output: switchCodec)
        try await exercise(.call, request: contract.request(switchID), expected: switchID, profile: profile, fault: fault)
    }

    @Test("Both original Update routes can act at each provider", arguments: profiles, Fault.allCases)
    private func commandRecoveryUpdate(profile: WireProfile, fault: Fault) async throws {
        let contract = try RuntimeObjectContract(objectType: typeName, object: switchCodec)
        try await exercise(.update, request: contract.update(switchID), expected: switchID, profile: profile, fault: fault)
    }
}

// MARK: - Bidirectional offline exchange

/// Every revision must both emit and consume these exact frames. No route
/// rewriting or correlation substitution is needed between the three builds.
private struct CommandCapture {
    let request: RuntimeOutboundMessage
    let reply: RuntimeOutboundMessage

    static func frames(_ command: Command, _ profile: WireProfile) throws -> [Self] {
        let prefix = profile == .coaty3JSON ? "coaty/3/commands" : "axoloty/1/commands"
        let source = "00000000-0000-0000-0000-000000000000"
        let responder = "00000000-0000-4000-8000-00000000000a"
        let primary = "22222222-2222-4222-8222-222222222222"
        let paired = "a2222222-2222-4222-8222-222222222222"
        func envelope(_ member: String) throws -> [UInt8] {
            if profile == .coaty3JSON {
                let object = #"{"coreType":"CoatyObject","name":"probe","objectId":"11111111-1111-4111-8111-111111111111","objectType":"com.example.Switch"}"#
                return Array(#"{"\#(member)":\#(object)}"#.utf8)
            }
            let object = try #require(Data(base64Encoded:
                "pGRuYW1lZXByb2JlaGNvcmVUeXBla0NvYXR5T2JqZWN0aG9iamVjdElk2CVQERERERERQRGBEREREREREWpvYmplY3RUeXBlcmNvbS5leGFtcGxlLlN3aXRjaA=="
            ))
            return [0xA1, 0x60 + UInt8(member.utf8.count)] + Array(member.utf8) + Array(object)
        }
        let routes = command == .call ? [("CLL:switch.set", primary)] : [
            ("UPD:CoatyObject", primary), ("UPD::com.example.Switch", paired),
        ]
        return try routes.map { event, correlation in
            Self(
                request: try RuntimeOutboundMessage(
                    route: "\(prefix)/\(event)/\(source)/\(correlation)",
                    payload: envelope(command == .call ? "parameters" : "object")
                ),
                reply: try RuntimeOutboundMessage(
                    route: "\(prefix)/\(command.answer)/\(responder)/\(correlation)",
                    payload: envelope(command == .call ? "result" : "object")
                )
            )
        }
    }
}

extension AxolotyRuntimeTests {
    @Test("Fixed request and reply captures work in both directions", arguments: profiles, Command.allCases)
    private func commandRecoveryExchange(profile: WireProfile, command: Command) async throws {
        let caller = try Peer(.zero, profile)
        let provider = try Peer(firstID, profile, serving: command)
        let replacement = try Peer(.zero, profile)
        defer {
            await caller.runtime.close()
            await provider.runtime.close()
            await replacement.runtime.close()
        }
        let frames = try CommandCapture.frames(command, profile)
        let id = try #require(UUID16(parsing: "22222222-2222-4222-8222-222222222222"))
        let payload = try command.payload(WireCodec(profile: profile))
        func request(_ correlation: UUID16) -> RuntimeRequest {
            command == .call
                ? .call(correlationID: correlation, operation: operation, payload: payload, timeoutMS: 60_000)
                : .update(correlationID: correlation, payload: payload, timeoutMS: 60_000)
        }
        try await caller.runtime.start()
        try await provider.runtime.start()
        try await caller.runtime.request(request(id)).requireAdmission()
        try #require(try await caller.waitFor(command.event, count: command.copies) == frames.map(\.request))
        for (index, frame) in frames.enumerated() {
            try #require(await provider.receive(frame.request) == .accepted)
            let replies = try await provider.waitFor(command.answer, count: index + 1)
            try #require(replies[index] == frame.reply)
            try #require(await caller.receive(frame.reply) == .accepted)
        }
        #expect(await caller.runtime.cancel(correlationID: id))
        #expect(await caller.runtime.conformanceObservation().state.pendingCorrelationIDs.isEmpty)
        #expect(await provider.log.edits == frames.map(\.request.payload))

        // Leave a second admitted operation unanswered at shutdown. The
        // replacement has the same source ID but inherits no command queue.
        let pending = try #require(UUID16(parsing: "33333333-3333-4333-8333-333333333333"))
        try await caller.runtime.request(request(pending)).requireAdmission()
        let publications = try await caller.waitFor(command.event, count: 2 * command.copies)
        for (index, message) in publications.suffix(command.copies).enumerated() {
            try #require(await provider.receive(message) == .accepted)
            _ = try await provider.waitFor(command.answer, count: command.copies + index + 1)
        }
        let late = await provider.transport.publications().suffix(command.copies)
        try #require(await caller.runtime.diagnosticsSnapshot().pendingRequests == command.copies)
        await caller.runtime.close()
        try await replacement.runtime.start()
        for message in late {
            #expect(await replacement.receive(message) == .rejected(.protocol(.correlationMismatch)))
        }
        try await replacement.barrier()
        #expect(await replacement.transport.sentCount() == 1)
        #expect(await caller.transport.sentCount() == 2 * command.copies)
        #expect(await provider.log.calls.count == 2 * command.copies)
        #expect(await provider.log.edits.count == 2 * command.copies)
    }
}
