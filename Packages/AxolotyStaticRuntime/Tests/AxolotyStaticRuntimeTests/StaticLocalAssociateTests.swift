// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyStackTestSupport
import Testing
import AxolotyObjectModel
import AxolotyProtocol
import AxolotyStaticRuntime
import AxolotyWire

private let localActor = "00000000-0000-4000-8000-0000000000f1"
private let peerSource = "00000000-0000-4000-8000-0000000000f2"
private let localSourceID = UUID16(parsing: "00000000-0000-4000-8000-0000000000f0")!

nonisolated(unsafe) private var associateEventCount = 0

private struct ExternalPrefixClassifier: ProtocolRouteClassifier {
    func classify(_ route: ByteSlice) -> ProtocolRouteClassification {
        route.byte(at: 0) == UInt8(ascii: "e") ? .external : .coaty
    }
}

private func associatePayload(route: String?) -> String {
    let field = route.map { #","associatingRoute":"\#($0)""# } ?? ""
    return #"{"ioSourceId":"\#(peerSource)","ioActorId":"\#(localActor)"\#(field)}"#
}

private func send<let capacity: Int>(
    associateWith route: String?, on runtime: inout StaticRuntime<capacity, 512>
) -> ProtocolProcessOutcome {
    withStaticInbound(topic: "context", payload: associatePayload(route: route)) { context, payload in
        runtime.send(
            .associate(sourceID: localSourceID, payload: payload, contextName: context),
            classifier: ExternalPrefixClassifier()
        )
    }
}

private func drainedKinds<let capacity: Int>(_ runtime: inout StaticRuntime<capacity, 512>) -> [String] {
    var kinds: [String] = []
    runtime.drain { action in
        switch action {
        case .publish: kinds.append("publish")
        case .deliver: kinds.append("deliver")
        case .associationChanged(let transition): kinds.append("\(transition.change)")
        case .externalRouteActivated: kinds.append("activate")
        case .externalRouteDeactivated: kinds.append("deactivate")
        }
    }
    return kinds
}

/// Returns the outcome when a broker sends the Associate back.
private func receiveEcho<let capacity: Int>(
    ofAssociateWith route: String?, on runtime: inout StaticRuntime<capacity, 512>
) throws -> ProtocolProcessOutcome {
    let topic: StaticString = "coaty/3/test/ASC:context/00000000-0000-4000-8000-0000000000f0"
    let view = TopicView(topicBytes: topic.utf8Start, length: topic.utf8CodeUnitCount)
    return try Array(associatePayload(route: route).utf8).withUnsafeBufferPointer { bytes in
        let payload = ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)
        let frame = try BorrowedProtocolFrame(topic: view, payload: payload)
        return runtime.receive(frame, nowMS: 1, classifier: ExternalPrefixClassifier())
    }
}

private func makeRuntime<let capacity: Int>() throws -> StaticRuntime<capacity, 512> {
    var runtime = try StaticRuntime<capacity, 512>(registryID: ObjectID(uuid: localSourceID))
    let advertise = #"{"object":{"objectId":"\#(localActor)","coreType":"IoActor","objectType":"coaty.IoActor","name":"actor"}}"#
    let outcome = withStaticInbound(topic: "unused", payload: advertise) { _, payload in
        runtime.send(.advertise(sourceID: localSourceID, payload: payload))
    }
    #expect(outcome == .accepted)
    runtime.drain { _ in }
    return runtime
}

@Suite("Static local Associate", LargeStack(), .serialized)
struct StaticLocalAssociateTests {
    @Test("a local Associate gives one event and one activation, and its echo gives nothing")
    func localAssociateGivesOneEvent() throws {
        associateEventCount = 0
        var runtime: StaticRuntime<2, 512> = try makeRuntime()
        _ = try runtime.register(
            selector: .capability(.associate),
            handler: ProtocolHandlerEntry(function: { _, _, _, _, _ in associateEventCount += 1 }, context: 0)
        )

        #expect(send(associateWith: "external/a", on: &runtime) == .accepted)
        #expect(drainedKinds(&runtime) == ["publish", "established", "activate"])
        #expect(associateEventCount == 1)
        let associated = runtime.state
        #expect(try receiveEcho(ofAssociateWith: "external/a", on: &runtime) == .ignored)
        #expect(runtime.actionCount == 0)
        #expect(runtime.state == associated)

        #expect(send(associateWith: nil, on: &runtime) == .accepted)
        #expect(drainedKinds(&runtime) == ["publish", "deactivate", "removed"])
        #expect(associateEventCount == 2)
        let disassociated = runtime.state
        #expect(try receiveEcho(ofAssociateWith: nil, on: &runtime) == .ignored)
        #expect(runtime.actionCount == 0)
        #expect(runtime.state == disassociated)
        #expect(associateEventCount == 2)
    }

    /// The runtime holds three actions with one slot. Replacing an external
    /// route by another needs four, so the caller removes the association first.
    @Test("one slot holds every local Associate except a change between external routes")
    func smallestRuntimeRejectsRouteReplacement() throws {
        let first = "external/" + String(repeating: "a", count: 240)
        let second = "external/" + String(repeating: "b", count: 240)
        var small: StaticRuntime<1, 512> = try makeRuntime()
        #expect(send(associateWith: first, on: &small) == .accepted)
        #expect(drainedKinds(&small) == ["publish", "established", "activate"])

        let state = small.state
        #expect(send(associateWith: second, on: &small) == .rejected(.capacityExceeded))
        #expect(small.actionCount == 0)
        #expect(small.state == state)

        #expect(send(associateWith: nil, on: &small) == .accepted)
        #expect(drainedKinds(&small) == ["publish", "deactivate", "removed"])
        #expect(send(associateWith: second, on: &small) == .accepted)
        #expect(drainedKinds(&small) == ["publish", "established", "activate"])

        var larger: StaticRuntime<2, 512> = try makeRuntime()
        #expect(send(associateWith: first, on: &larger) == .accepted)
        larger.drain { _ in }
        #expect(send(associateWith: second, on: &larger) == .accepted)
        #expect(drainedKinds(&larger) == ["publish", "deactivate", "updated", "activate"])
    }
}
