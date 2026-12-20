// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import Testing
@testable import AxolotyProtocolTraceTestSupport

@Suite("G6 profile trace corpus")
struct ProtocolTraceTests {
    @Test("the corpus covers every Coaty Core family with positive and malformed traces")
    func corpusCoverage() throws {
        let corpus = try ProtocolTraceCorpus.load()
        let positiveFamilies = Set(corpus.filter { $0.id.hasPrefix("positive-") }.compactMap { $0.steps.first?.input.family })
        let malformedFamilies = Set(corpus.filter { $0.id.hasPrefix("malformed-") }.compactMap { $0.steps.first?.input.family })

        #expect(TraceEventFamily.allCases.count == 13)
        #expect(positiveFamilies == ProtocolTraceCorpus.eventFamilies)
        #expect(malformedFamilies == ProtocolTraceCorpus.eventFamilies)
        #expect(corpus.count == 35)
        #expect(corpus.allSatisfy { $0.steps.first?.input.fixtureID.hasPrefix("protocol-trace/family-seeds.json#") == true })
        #expect(corpus.filter { $0.id.hasPrefix("malformed-") }.allSatisfy { $0.steps.first?.input.malformed == true })
        #expect(corpus.contains { trace in
            trace.id == "positive-external-route"
                && trace.steps.first?.input.isExternalRoute == nil
                && trace.steps.first?.input.routeClassification == .external
                && trace.steps.first?.input.associatingRoute == "external/wire-compat-v1/io-external-1"
        })
    }

    @Test("canonical serialization is stable and schema-shaped")
    func canonicalSerialization() throws {
        let corpus = try ProtocolTraceCorpus.load()
        let first = try ProtocolTraceCanonicalEncoding.data(for: corpus)
        let second = try ProtocolTraceCanonicalEncoding.data(for: corpus)
        #expect(first == second)

        let document = try #require(JSONSerialization.jsonObject(with: first) as? [[String: Any]])
        #expect(document.count == corpus.count)
        #expect(document.allSatisfy { ($0["schemaVersion"] as? Int) == ProtocolTrace.schemaVersion })
        #expect(document.allSatisfy { $0["initialState"] is [String: Any] })
        #expect(document.allSatisfy { $0["steps"] is [[String: Any]] })
    }

    @Test("host and static replay adapters produce identical observations")
    func hostAndStaticReplayEquality() async throws {
        let corpus = try ProtocolTraceCorpus.load()
        let host = try await replayAll(adapter: HostTraceReplayAdapter(), corpus: corpus)
        let `static` = try await replayAll(adapter: StaticTraceReplayAdapter(), corpus: corpus)
        #expect(host == `static`)
        #expect(host.count == corpus.count)
        #expect(host.allSatisfy { !$0.observations.isEmpty })
        #expect(host.first { $0.traceID == "multi-step-duplicate" }?.observations.count == 2)
    }

    @Test("bounded failures are explicit and state preserving")
    func boundedFailures() async throws {
        let corpus = try ProtocolTraceCorpus.load()
        let runs = try await replayAll(adapter: HostTraceReplayAdapter(), corpus: corpus)
        let byID = Dictionary(uniqueKeysWithValues: runs.map { ($0.traceID, $0) })
        let expected: [String: TraceRejectionCode] = [
            "negative-saturation": .saturated,
            "negative-duplicate": .duplicate,
            "negative-stale-correlation": .correlationMismatch,
            "negative-unsupported": .unsupported,
            "negative-deadline": .deadlineExpired,
            "negative-payload-limit": .payloadTooLarge,
            "negative-external-route": .externalRouteMismatch,
        ]

        for (traceID, code) in expected {
            let run = try #require(byID[traceID])
            let observation = try #require(run.observations.first)
            #expect(observation.rejection?.code == code)
            #expect(observation.actions.isEmpty)
            #expect(observation.nextState == corpus.first { $0.id == traceID }?.steps.first?.priorState)
        }
    }

    @Test("replay rejects a broken state chain")
    func brokenStateChainIsRejected() async throws {
        let original = try #require(try ProtocolTraceCorpus.load().first { $0.id == "positive-ADV" })
        let brokenStep = TraceStep(
            sequence: original.steps[0].sequence,
            timeMilliseconds: original.steps[0].timeMilliseconds,
            priorState: TraceState(activeObjectIDs: ["unexpected"]),
            capabilities: original.steps[0].capabilities,
            limits: original.steps[0].limits,
            input: original.steps[0].input,
            localOperation: original.steps[0].localOperation,
            expected: original.steps[0].expected
        )
        let broken = ProtocolTrace(
            id: original.id,
            description: original.description,
            initialState: original.initialState,
            steps: [brokenStep]
        )

        do {
            _ = try await HostTraceReplayAdapter().replay(broken)
            Issue.record("broken state chain unexpectedly replayed")
        } catch let error as TraceReplayError {
            #expect(error == .stateMismatch(traceID: original.id, sequence: 1))
        }
    }

    @Test("the checked-in JSON schema names the complete trace contract")
    func schemaContract() throws {
        let schemaURL = try #require(ProtocolTraceResources.schemaURL)
        let schema = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: schemaURL)) as? [String: Any])
        #expect(schema["$schema"] as? String == "https://json-schema.org/draft/2020-12/schema")
        #expect(schema["title"] as? String == "Axoloty G6 Profile Protocol Trace")
        #expect((schema["required"] as? [String]) == ["schemaVersion", "id", "description", "initialState", "setup", "steps"])
    }

    private func replayAll(adapter: any TraceReplayAdapter, corpus: [ProtocolTrace]) async throws -> [TraceRun] {
        var runs: [TraceRun] = []
        for trace in corpus { runs.append(try await adapter.replay(trace)) }
        return runs
    }
}
