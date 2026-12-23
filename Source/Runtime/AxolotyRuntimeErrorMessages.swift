// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import ErrorKit

extension RuntimeAdmissionError: Throwable {
    /// What happened and what to do about it.
    public var userFriendlyMessage: String {
        switch receipt {
        case .accepted: "The runtime admitted the operation."
        case .ignored: "The operation was not sent, because it changes nothing in the runtime's current state."
        case .rejected(let rejection): rejection.explanation
        }
    }
}

extension RuntimePublicationError: Throwable {
    /// What happened and what to do about it.
    public var userFriendlyMessage: String {
        switch self {
        case .notEncodable(let reason): notEncodableExplanation(reason)
        case .notAdmitted(let error): error.userFriendlyMessage
        }
    }
}

extension RuntimeRequestError: Throwable {
    /// What happened and what to do about it.
    public var userFriendlyMessage: String {
        switch self {
        case .notEncodable(let reason):
            notEncodableExplanation(reason)
        case .invalidLimit(let maximum):
            "The reply limit is out of range; use a value from 1 to \(maximum)."
        case .notAdmitted(let error):
            error.userFriendlyMessage
        case .deadlineExpired:
            "No accepted reply arrived before the deadline; check that a responder runs in the same namespace."
        case .cancelled:
            "The request was cancelled before an accepted reply arrived; send it again if you still need the reply."
        case .disconnected:
            "The connection ended before an accepted reply arrived; if the request is safe to repeat, send it again when the runtime is running, or create a new runtime if this one has ended."
        case .replyFailed(let failure, _):
            failure.userFriendlyMessage
        }
    }
}

extension RuntimeTypedEventFailure: Throwable {
    /// What happened and what to do about it.
    public var userFriendlyMessage: String {
        switch self {
        case .undecodable(let reason):
            "The received value could not be decoded (\(reason)); check that both peers use the same contract."
        case .remote(let code, let message):
            "The peer reported an error (code: \(code.map(String.init) ?? "none"), message: \(message ?? "none")); check the request and the peer's log."
        }
    }
}

extension RuntimeObservationError: Throwable {
    /// What happened and what to do about it.
    public var userFriendlyMessage: String {
        switch self {
        case .notAdmitted(.capacityExceeded):
            "The observation capacity is out of range, or too many observations are open; use a capacity from 1 to RuntimeCapacities.stream, or close an observation."
        case .notAdmitted(let rejection):
            rejection.explanation
        case .overflowed(let capacity):
            "The observation fell behind and lost an event (capacity \(capacity)); read faster, use a larger capacity, or choose a lossy policy."
        }
    }
}

private func notEncodableExplanation(_ reason: String) -> String {
    "The value could not be encoded (\(reason)); check the value and its codec."
}

private extension RuntimeRejection {
    var explanation: String {
        switch self {
        case .notRunning(let state):
            "The runtime is \(state), not running; wait until it runs, or create a new runtime if this one has ended."
        case .protocol(.duplicate):
            "The object is already advertised, or the correlation ID is in use; publish a Deadvertise first, or use a new ID."
        case .protocol(.malformedFrame):
            "The protocol rejected the operation (malformedFrame); check its event family, name, correlation and payload. A Deadvertise can name only objects that this runtime advertises."
        case .malformedFrame(let code), .protocol(let code):
            "The protocol rejected the operation (\(code)); check its event family, name, correlation and payload."
        case .malformedPayload:
            "The payload is empty or not valid for its event family; check how it is encoded."
        case .invalidOperationName:
            "The operation or Channel name is missing or not valid; use 1 to 128 UTF-8 bytes without '/', '+' or '#'."
        case .capacityExceeded:
            "A runtime limit is reached, such as a full queue or the payload size; wait and try again, or send less. For payloads above 2,048 bytes use RuntimeHostedLimits."
        case .staleTransport:
            "The connection was replaced during the operation; try again."
        }
    }
}
