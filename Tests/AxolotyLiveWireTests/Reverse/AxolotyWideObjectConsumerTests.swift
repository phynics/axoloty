// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
import Synchronization
import Testing

/// Answers a CoatyJS Call whose parameters and result have 100 fields each.
@MainActor
struct AxolotyWideObjectConsumerTests {
    @Test(.enabled(if: scenarioIsEnabled))
    func exchangesObjectsWithManyFields() async throws {
        let environment = ModernConsumerSupport.environment()
        var builder = try RuntimeBuilder(
            identity: ModernConsumerSupport.identity(name: "axoloty-modern-wide-responder"),
            namespace: ModernConsumerSupport.namespace(environment: environment)
        )
        let contract = try RuntimeCallContract<[String: Int], [String: Int]>(
            operation: "wire-wide-operation", parameters: .json(), output: .json()
        )
        let received = Mutex<[String: Int]?>(nil)
        try builder.respond(to: contract) { call in
            received.withLock { $0 = call.parameters }
            return .response(call.parameters.mapValues { $0 + 1 })
        }
        let runtime = AxolotyRuntime(
            definition: try builder.finish(),
            transport: try ModernConsumerSupport.binding(environment: environment)
        )
        do {
            try await runtime.start()
            try ModernConsumerSupport.signalReadiness(environment: environment)
            let deadline = ContinuousClock.now.advanced(by: .seconds(120))
            while received.withLock({ $0 }) == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            let parameters = try #require(received.withLock { $0 })
            #expect(parameters == Dictionary(uniqueKeysWithValues: (0..<100).map { ("p\($0)", $0) }))
            // A graceful stop would cancel a reply that is not sent yet.
            try await Task.sleep(for: .seconds(2))
            ModernConsumerSupport.emit("{\"state\":\"ack\",\"scenario\":\"wide-object\",\"response\":\"return\"}")
            await runtime.stop()
        } catch {
            await runtime.stop()
            throw error
        }
    }
}

private let scenarioIsEnabled =
    ProcessInfo.processInfo.environment["WIRE_JS_TO_MODERN_LIVE"] == "1" &&
    ProcessInfo.processInfo.environment["WIRE_SCENARIO"] == "wide-object"
