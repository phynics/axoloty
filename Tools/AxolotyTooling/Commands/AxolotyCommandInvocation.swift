// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

// swiftlint:disable cyclomatic_complexity function_body_length

/// A parsed command invocation owned by the command dispatcher.
enum AxolotyCommandInvocation: Equatable, Sendable {
    case help
    case version
    case unsupported
    case repositoryValidation(arguments: [String])
    case testOne(filter: String, repetition: AxolotyTestRepetition?)
    case testTier(name: String, ci: Bool, requested: [String]?)
    case explain(tier: String, ci: Bool)
    case checkPlan
    case check(requested: [String]?)
    case build
    case testTooling
    case verify(ci: Bool)
    case wireVerify
    case wireCapture
    case zenohLive
    case zenohOffline
    case zenohAPIBaseline(AxolotyZenohAPIBaseline.Mode)
    case embeddedConsumerPrepare(arguments: [String])
    case release(ReleaseCommand)
}

/// The concrete parser for the stable `axoloty-tool` command surface.
struct AxolotyCommandParser: Sendable {
    let environment: [String: String]

    func parse(_ arguments: [String]) -> AxolotyCommandInvocation {
        if arguments == ["zenoh", "live"] {
            return .zenohLive
        }
        if arguments == ["zenoh", "offline"] {
            return .zenohOffline
        }
        if arguments.count == 3, arguments[0] == "zenoh", arguments[1] == "api-baseline",
           let mode = AxolotyZenohAPIBaseline.Mode(rawValue: arguments[2]) {
            return .zenohAPIBaseline(mode)
        }
        if arguments.first == "repository", arguments.dropFirst().first == "validate" {
            return .repositoryValidation(arguments: Array(arguments.dropFirst(2)))
        }
        if arguments.first == "test-one" {
            return testOneInvocation(arguments)
        }
        if arguments.first == "test-tier", arguments.count > 1 {
            return testTierInvocation(arguments)
        }
        if arguments.count == 2, arguments[0] == "explain" {
            return .explain(tier: arguments[1], ci: false)
        }
        if arguments.count == 3, arguments[0] == "explain", arguments[1] == "--ci" {
            return .explain(tier: arguments[2], ci: true)
        }
        if arguments.count >= 3,
           arguments[0] == "embedded",
           arguments[1] == "consumer",
           arguments[2] == "prepare" {
            return .embeddedConsumerPrepare(arguments: Array(arguments.dropFirst(3)))
        }

        switch arguments {
        case [], ["help"], ["--help"], ["-h"]:
            return .help
        case ["version"], ["--version"]:
            return .version
        case ["check", "--plan"]:
            return .checkPlan
        case ["check"]:
            return .check(requested: nil)
        case ["verify"]:
            return .verify(ci: false)
        case ["verify", "--ci"]:
            return .verify(ci: true)
        case ["test-tier"]:
            return .testTier(name: environment["TIER"] ?? "", ci: false, requested: nil)
        case ["explain"]:
            return .explain(tier: environment["TIER"] ?? "", ci: false)
        case ["build"]:
            return .build
        case ["test", "tooling"]:
            return .testTooling
        case ["wire", "verify"]:
            return .wireVerify
        case ["wire", "capture"]:
            return .wireCapture
        case ["release", "checkpoint"]:
            return .release(.checkpoint)
        default:
            return .unsupported
        }
    }

    private func testOneInvocation(_ arguments: [String]) -> AxolotyCommandInvocation {
        var filter = environment["FILTER"] ?? ""
        var sawFilter = false
        var maximumRepetitions: Int?
        var repeatUntil: AxolotyTestRepeatCondition?
        var index = 1
        while index < arguments.count {
            guard index + 1 < arguments.count else { return .unsupported }
            let value = arguments[index + 1]
            switch arguments[index] {
            case "--filter":
                guard !sawFilter else { return .unsupported }
                filter = value
                sawFilter = true
            case "--maximum-repetitions":
                guard maximumRepetitions == nil,
                      let parsed = Int(value), parsed > 0 else { return .unsupported }
                maximumRepetitions = parsed
            case "--repeat-until":
                guard repeatUntil == nil,
                      let parsed = AxolotyTestRepeatCondition(rawValue: value) else { return .unsupported }
                repeatUntil = parsed
            default:
                return .unsupported
            }
            index += 2
        }
        guard repeatUntil == nil || maximumRepetitions != nil else { return .unsupported }
        let repetition = maximumRepetitions.map { maximum in
            AxolotyTestRepetition(maximumRepetitions: maximum, repeatUntil: repeatUntil)
        }
        return .testOne(filter: filter, repetition: repetition)
    }

    private func testTierInvocation(_ arguments: [String]) -> AxolotyCommandInvocation {
        var index = 1
        var ci = false
        if arguments.indices.contains(index), arguments[index] == "--ci" {
            ci = true
            index += 1
        }
        guard arguments.indices.contains(index) else { return .unsupported }
        let name = arguments[index]
        index += 1
        var requested: [String]?
        while index < arguments.count {
            guard arguments[index] == "--node",
                  index + 1 < arguments.count,
                  requested == nil,
                  Self.isNodeIdentifier(arguments[index + 1]) else { return .unsupported }
            requested = [arguments[index + 1]]
            index += 2
        }
        return .testTier(name: name, ci: ci, requested: requested)
    }

    private static func isNodeIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0))
        }
    }
}

// swiftlint:enable cyclomatic_complexity function_body_length
