// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Axoloty
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyTestBroker
@testable import AxolotyWire
import Foundation
import Testing
@testable import AxolotyMQTT
@testable import AxolotyZenoh
@testable import AxolotyZenohCore

@Suite("Zenoh and MQTT carrier-switching proof")
struct CarrierSwitchingProofTests {
    enum Carrier: String, CaseIterable, Sendable {
        case mqtt
        case zenoh

        var expectedProfile: WireProfile {
            switch self {
            case .mqtt: return .coaty3JSON
            case .zenoh: return .axoloty1CBOR
            }
        }
    }

    @Test("identical application workflow runs over MQTTBinding and ZenohBinding via WireCodec without envelope conversion", arguments: Carrier.allCases)
    func carrierSwitchingApplicationWorkflow(carrier: Carrier) async throws {
        let harness = try await CarrierHarness(carrier: carrier)
        defer { Task { await harness.shutdown() } }

        let namespace = "carrier-proof-\(carrier.rawValue)"
        let readerID = try #require(UUID16(parsing: "10000000-0000-4000-8000-000000000001"))
        let insideID = try #require(UUID16(parsing: "10000000-0000-4000-8000-000000000002"))
        let outsideID = try #require(UUID16(parsing: "10000000-0000-4000-8000-000000000003"))
        let insideObjectID = try #require(UUID16(parsing: "20000000-0000-4000-8000-000000000011"))
        let outsideObjectID = try #require(UUID16(parsing: "20000000-0000-4000-8000-000000000012"))
        let insideObjectText = "20000000-0000-4000-8000-000000000011"

        #expect(readerID != .zero && insideID != .zero && outsideID != .zero)
        #expect(Set([readerID, insideID, outsideID]).count == 3)

        let readerTransport = try harness.makeTransport()
        let insideTransport = try harness.makeTransport()
        let outsideTransport = try harness.makeTransport()
        #expect(readerTransport.wireProfile == carrier.expectedProfile)
        #expect(insideTransport.wireProfile == carrier.expectedProfile)
        #expect(outsideTransport.wireProfile == carrier.expectedProfile)

        let codec = WireCodec(profile: readerTransport.wireProfile)
        let discoveryAllID = try #require(UUID16(parsing: "30000000-0000-4000-8000-000000000001"))
        let discoveryByID = try #require(UUID16(parsing: "30000000-0000-4000-8000-000000000002"))
        let callID = try #require(UUID16(parsing: "30000000-0000-4000-8000-000000000003"))

        var readerBuilder = try RuntimeBuilder(sourceID: readerID, namespace: namespace)
        let advertisements = try readerBuilder.events(
            matching: .advertise(objectType: ThermometerSchema.objectType),
            buffering: .fail(capacity: 8)
        )
        let resolvesAll = try readerBuilder.events(
            matching: .correlatedResponse(capability: .resolve, correlationID: discoveryAllID),
            buffering: .fail(capacity: 8)
        )
        let resolvesByID = try readerBuilder.events(
            matching: .correlatedResponse(capability: .resolve, correlationID: discoveryByID),
            buffering: .fail(capacity: 4)
        )
        let returns = try readerBuilder.events(
            matching: .correlatedResponse(capability: .returnEvent, correlationID: callID),
            buffering: .fail(capacity: 4)
        )
        let telemetry = try readerBuilder.events(
            matching: .channel(identifier: ThermometerSchema.telemetryChannel),
            buffering: .fail(capacity: 4)
        )
        let reader = AxolotyRuntime(definition: try readerBuilder.finish(), transport: readerTransport)

        let insideSensor = ThermometerRecord(
            objectID: insideObjectID,
            name: "inside",
            calibrationOffset: -2,
            note: "calibrated",
            vendorZone: "wing-a"
        )
        let outsideSensor = ThermometerRecord(
            objectID: outsideObjectID,
            name: "outside",
            calibrationOffset: 3,
            note: nil,
            vendorZone: "roof-b"
        )

        let insideProvider = try makeProvider(
            sourceID: insideID,
            namespace: namespace,
            record: insideSensor,
            baseCelsius: 24,
            objectIDText: insideObjectText,
            transport: insideTransport
        )
        let outsideProvider = try makeProvider(
            sourceID: outsideID,
            namespace: namespace,
            record: outsideSensor,
            baseCelsius: 5,
            objectIDText: "20000000-0000-4000-8000-000000000012",
            transport: outsideTransport
        )

        try await reader.start()
        try await insideProvider.start()
        try await outsideProvider.start()
        defer {
            Task {
                await reader.close()
                await insideProvider.close()
                await outsideProvider.close()
            }
        }

        // 1. Advertise from two unique non-zero providers using WireCodec(profile: binding.wireProfile).
        let insideAdv = try ThermometerSchema.encodeAdvertise(insideSensor, codec: codec)
        let outsideAdv = try ThermometerSchema.encodeAdvertise(outsideSensor, codec: codec)
        #expect(await insideProvider.publish(.advertise(insideAdv)) == .accepted)
        #expect(await outsideProvider.publish(.advertise(outsideAdv)) == .accepted)

        let advertised = try await collectDistinct(
            from: advertisements,
            expectedSources: [insideID, outsideID],
            correlationID: nil
        )
        #expect(try ThermometerSchema.decodeAdvertise(advertised[insideID]!, codec: codec) == insideSensor)
        #expect(try ThermometerSchema.decodeAdvertise(advertised[outsideID]!, codec: codec) == outsideSensor)

        // 2. Discover by objectTypes -> Resolve from both providers.
        let discoverAllPayload = try ThermometerSchema.encodeDiscoverByType(codec: codec)
        #expect(await reader.request(.discover(
            correlationID: discoveryAllID,
            payload: discoverAllPayload,
            timeoutMS: 10_000
        )) == .accepted)
        let resolvedAll = try await collectDistinct(
            from: resolvesAll,
            expectedSources: [insideID, outsideID],
            correlationID: discoveryAllID
        )
        #expect(await reader.cancel(correlationID: discoveryAllID))
        #expect(try ThermometerSchema.decodeResolve(resolvedAll[insideID]!, codec: codec) == insideSensor)
        #expect(try ThermometerSchema.decodeResolve(resolvedAll[outsideID]!, codec: codec) == outsideSensor)

        // 3. Discover by objectId text (per docs/wire-value-mapping.md: Discover.objectId is text, not tag 37).
        let discoverByIDPayload = try ThermometerSchema.encodeDiscoverByObjectIDText(insideObjectText, codec: codec)
        #expect(await reader.request(.discover(
            correlationID: discoveryByID,
            payload: discoverByIDPayload,
            timeoutMS: 10_000
        )) == .accepted)
        let resolvedByID = try await collectDistinct(
            from: resolvesByID,
            expectedSources: [insideID],
            correlationID: discoveryByID
        )
        #expect(await reader.cancel(correlationID: discoveryByID))
        #expect(try ThermometerSchema.decodeResolve(resolvedByID[insideID]!, codec: codec) == insideSensor)

        // 4. Call -> Return from both providers with real payload assertions.
        let callPayload = try ThermometerSchema.encodeCall(delta: 4, codec: codec)
        #expect(await reader.request(.call(
            correlationID: callID,
            operation: ThermometerSchema.readOperation,
            payload: callPayload,
            timeoutMS: 10_000
        )) == .accepted)
        let returned = try await collectDistinct(
            from: returns,
            expectedSources: [insideID, outsideID],
            correlationID: callID
        )
        #expect(await reader.cancel(correlationID: callID))
        #expect((await reader.diagnosticsSnapshot()).pendingRequests == 0)
        // Inside: 24 + calibrationOffset(-2) + delta(4) = 26; Outside: 5 + 3 + 4 = 12.
        #expect(try ThermometerSchema.decodeReturn(returned[insideID]!, codec: codec) == 26)
        #expect(try ThermometerSchema.decodeReturn(returned[outsideID]!, codec: codec) == 12)

        // 5. Channel publication carrying exact 64-bit integer beyond IEEE-754 double precision and null vs absent field.
        let highPrecision: Int64 = (1 << 60) + 1
        let telemetryPayload = try ThermometerSchema.encodeTelemetry(
            sensorID: insideObjectID,
            preciseCounter: Int(highPrecision),
            explicitNullNote: true,
            codec: codec
        )
        #expect(await insideProvider.publish(.channel(
            identifier: ThermometerSchema.telemetryChannel,
            payload: telemetryPayload
        )) == .accepted)
        let telemetryEvents = try await collectDistinct(
            from: telemetry,
            expectedSources: [insideID],
            correlationID: nil
        )
        let decodedTelemetry = try ThermometerSchema.decodeTelemetry(telemetryEvents[insideID]!, codec: codec)
        #expect(decodedTelemetry.sensorID == insideObjectID)
        #expect(decodedTelemetry.preciseCounter == Int(highPrecision))
        #expect(decodedTelemetry.sawExplicitNullNote)

        // 6. Verify actual wire bytes on each carrier without app-owned JSON<->CBOR envelope conversion.
        let frames = harness.capturedFrames()
        #expect(!frames.isEmpty)
        let insideSourceText = "10000000-0000-4000-8000-000000000002"
        let outsideSourceText = "10000000-0000-4000-8000-000000000003"
        switch carrier {
        case .mqtt:
            #expect(frames.allSatisfy { $0.route.hasPrefix("coaty/3/\(namespace)/") })
            for (source, objectText) in [(insideSourceText, insideObjectText), (outsideSourceText, "20000000-0000-4000-8000-000000000012")] {
                let advFrame = try #require(frames.first { frame in
                    frame.route.contains("/ADV") && frame.route.hasSuffix("/\(source)")
                })
                let advText = String(decoding: advFrame.payload, as: UTF8.self)
                #expect(advText.contains("\"\(objectText)\""))
            }
            let dscByIDFrame = try #require(frames.first { frame in
                frame.route.contains("/DSC/") && containsSubsequence(frame.payload, Array(insideObjectText.utf8))
            })
            let dscByIDText = String(decoding: dscByIDFrame.payload, as: UTF8.self)
            #expect(dscByIDText.contains("\"objectId\":\"\(insideObjectText)\""))
        case .zenoh:
            #expect(frames.allSatisfy { $0.route.hasPrefix("axoloty/1/\(namespace)/") })
            for source in [insideSourceText, outsideSourceText] {
                let advFrame = try #require(frames.first { frame in
                    frame.route.contains("/ADV") && frame.route.hasSuffix("/\(source)")
                })
                // Deterministic CBOR encodes objectId using tag 37 (0xD8 0x25 0x50).
                #expect(containsSubsequence(advFrame.payload, [0xD8, 0x25, 0x50]))
            }
            // Discover.objectId stays CBOR text string (major type 3), never tag 37.
            let dscByIDFrame = try #require(frames.first { frame in
                frame.route.contains("/DSC/") && containsSubsequence(frame.payload, Array(insideObjectText.utf8))
            })
            #expect(!containsSubsequence(dscByIDFrame.payload, [0xD8, 0x25, 0x50]))
        }

        await reader.close()
        await insideProvider.close()
        await outsideProvider.close()
    }

    @Test("application code written on contracts runs over both carriers", arguments: Carrier.allCases)
    func carrierSwitchingContracts(carrier: Carrier) async throws {
        let harness = try await CarrierHarness(carrier: carrier)
        defer { Task { await harness.shutdown() } }
        try await runContractWorkflow(
            namespace: "carrier-contracts-\(carrier.rawValue)",
            reader: try harness.makeTransport(),
            provider: try harness.makeTransport()
        )
    }

    /// The whole application: it names no profile and builds no event envelope.
    ///
    /// The call runs first. Its reply proves that both runtimes receive from each
    /// other, so the single publications after it cannot outrun a subscription.
    /// A carrier that sets up subscriptions asynchronously needs more than one
    /// `callAttempts`.
    func runContractWorkflow(
        namespace: String,
        reader readerTransport: some AxolotyRuntimeTransport,
        provider providerTransport: some AxolotyRuntimeTransport,
        callAttempts: Int = 1
    ) async throws {
        let thermometers = try RuntimeObjectContract(
            objectType: ThermometerSchema.objectType, object: ThermometerSchema.objectCodec
        )
        let read = try RuntimeCallContract(
            operation: ThermometerSchema.readOperation,
            parameters: ThermometerSchema.integerCodec("delta"),
            output: ThermometerSchema.integerCodec("celsius")
        )
        let telemetry = try RuntimeChannelContract(
            identifier: ThermometerSchema.telemetryChannel,
            object: ThermometerSchema.objectCodec,
            privateData: ThermometerSchema.integerCodec("preciseCounter")
        )
        let providerID = try #require(UUID16(parsing: "10000000-0000-4000-8000-000000000002"))
        let record = ThermometerRecord(
            objectID: try #require(UUID16(parsing: "20000000-0000-4000-8000-000000000011")),
            name: "inside", calibrationOffset: -2, note: "calibrated", vendorZone: "wing-a"
        )
        let preciseCounter = Int((Int64(1) << 60) + 1)

        let reader = AxolotyRuntime(
            definition: try RuntimeBuilder(
                sourceID: try #require(UUID16(parsing: "10000000-0000-4000-8000-000000000001")),
                namespace: namespace
            ).finish(),
            transport: readerTransport
        )
        var builder = try RuntimeBuilder(sourceID: providerID, namespace: namespace)
        try builder.respond(to: read) { call in .response(24 + record.calibrationOffset + call.parameters) }
        let provider = AxolotyRuntime(definition: try builder.finish(), transport: providerTransport)

        try await reader.withRunning { reader in
            try await reader.observe(thermometers, overflow: .lossSensitive(capacity: 4)) { advertised in
                try await reader.observe(telemetry, overflow: .lossSensitive(capacity: 4)) { samples in
                    try await provider.withRunning { provider in
                        let celsius = try await Self.firstReply(
                            to: read.request(4), from: reader, attempts: callAttempts
                        )
                        #expect(celsius.value == 26)
                        #expect(celsius.context.sourceID == providerID)

                        try await provider.publish(thermometers.advertisement(record)).requireAdmission()
                        let found = try await Self.firstEvent(of: advertised)
                        #expect(found.context.sourceID == providerID)
                        #expect(try found.get() == record)

                        try await provider.publish(telemetry.publication(record, privateData: preciseCounter))
                            .requireAdmission()
                        let sample = try await Self.firstEvent(of: samples).get()
                        #expect(sample.object == record)
                        #expect(sample.privateData == preciseCounter)
                    }
                }
            }
        }
    }

    private static func firstReply<Value: Sendable>(
        to request: RuntimeScopedRequest<Value>, from runtime: AxolotyRuntime, attempts: Int
    ) async throws -> (value: Value, context: RuntimeEventContext) {
        for _ in 1..<attempts {
            do {
                return try await runtime.first(request, deadline: .now + .seconds(1))
            } catch RuntimeRequestError.deadlineExpired {
                continue
            }
        }
        return try await runtime.first(request, deadline: .now + .seconds(5))
    }

    private static func firstEvent<Value: Sendable>(
        of events: RuntimeTypedEventStream<Value>
    ) async throws -> RuntimeTypedEvent<Value> {
        try await withThrowingTaskGroup(of: RuntimeTypedEvent<Value>?.self) { group in
            group.addTask {
                var iterator = events.makeAsyncIterator()
                return await iterator.next()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                return nil
            }
            defer { group.cancelAll() }
            guard let event = try await group.next() ?? nil else {
                throw CarrierProofError.timeout("waiting for a typed event")
            }
            return event
        }
    }

    // MARK: - Cross-Profile Value Mapping Edge Cases

    @Test("cross-profile value mapping enforces UUID text vs tag-37, exact integers, null vs absent, unknown retention, and binary rejection")
    func crossProfileValueMappingEdgeCases() throws {
        let uuid = try #require(UUID16(parsing: "55555555-5555-4555-8555-555555555555"))
        let uuidText = "55555555-5555-4555-8555-555555555555"
        let exactBeyondDouble = Int((Int64(1) << 60) + 1)
        let exactNegativeBeyondDouble = Int(-((Int64(1) << 60) + 1))

        for profile in [WireProfile.coaty3JSON, .axoloty1CBOR] {
            let codec = WireCodec(profile: profile)

            // 1. UUIDs (hyphenated text in JSON vs tag-37 in CBOR) vs Discover.objectId text.
            let objBytes = try encodeWith(codec: codec) { writer throws(WireEncodeError) in
                try writer.beginObject()
                try writer.writeUUIDField("objectId", uuid)
                try writer.writeComma()
                try writer.writeIntField("bigPos", exactBeyondDouble)
                try writer.writeComma()
                try writer.writeIntField("bigNeg", exactNegativeBeyondDouble)
                try writer.writeComma()
                try writer.writeIntField("minInt", Int.min)
                try writer.writeComma()
                try writer.writeNullField("explicitNull")
                try writer.writeComma()
                try writeStringMember(&writer, key: "retainedExtra", value: "keep-me")
                try writer.endObject()
            }

            if profile == .coaty3JSON {
                let json = String(decoding: objBytes, as: UTF8.self)
                #expect(json.contains("\"\(uuidText)\""))
                #expect(json.contains("1152921504606846977"))
                #expect(json.contains("-1152921504606846977"))
            } else {
                #expect(containsSubsequence(objBytes, [0xD8, 0x25, 0x50]))
            }

            // Verify readUUID, exact integers, null vs absent, and retained unknown field.
            try objBytes.withUnsafeBufferPointer { buffer in
                let reader = codec.reader(bytes: buffer.baseAddress!, length: buffer.count)
                try reader.validate()
                #expect(reader.readUUID("objectId") == uuid)
                #expect(reader.readInt("bigPos") == exactBeyondDouble)
                #expect(reader.readInt("bigNeg") == exactNegativeBeyondDouble)
                #expect(reader.readInt("minInt") == Int.min)
                #expect(reader.readField("explicitNull") != nil)
                #expect(reader.readOptionalRaw("explicitNull") == nil)
                #expect(reader.readField("absentField") == nil)
                #expect(reader.readOptionalRaw("absentField") == nil)

                var seenNull = false
                var seenAbsent = false
                var seenRetainedExtra = false
                try reader.withObjectFields { field in
                    if field.keyEquals("explicitNull"), field.kind == .null { seenNull = true }
                    if field.keyEquals("absentField") { seenAbsent = true }
                    if field.keyEquals("retainedExtra"), field.kind == .string { seenRetainedExtra = true }
                }
                #expect(seenNull)
                #expect(!seenAbsent)
                #expect(seenRetainedExtra)
            }

            // DiscoverWireData keeps objectId as text in both profiles (never tag-37).
            let discoverBytes = try encodeWith(codec: codec) { writer throws(WireEncodeError) in
                try writer.beginObject()
                try writeStringMember(&writer, key: "objectId", value: uuidText)
                try writer.endObject()
            }
            try discoverBytes.withUnsafeBufferPointer { buffer in
                let reader = codec.reader(bytes: buffer.baseAddress!, length: buffer.count)
                let decoded = try DiscoverWireData(from: reader)
                #expect(decoded.objectId?.asString() == uuidText)
            }

            // Unknown fields inside an Advertise object survive OwnedWireEvent round-trip in the same profile.
            let ownedAdv = try OwnedAdvertiseWireData(profile: profile, object: objBytes, privateData: nil)
            let reencoded = try encodeOwnedEvent(.advertise(ownedAdv), codec: codec)
            let decodedOwned = try reencoded.withUnsafeBufferPointer { buffer -> OwnedAdvertiseWireData in
                let reader = codec.reader(bytes: buffer.baseAddress!, length: buffer.count)
                let borrowed = try AdvertiseWireData(from: reader)
                return try OwnedAdvertiseWireData(
                    profile: profile,
                    object: borrowed.object.ownedBytes(),
                    privateData: nil
                )
            }
            #expect(decodedOwned.object == objBytes)

            // Cross-profile encode is rejected with WireEncodeError.profileMismatch.
            let opposite: WireProfile = profile == .coaty3JSON ? .axoloty1CBOR : .coaty3JSON
            #expect(throws: WireEncodeError.profileMismatch) {
                _ = try encodeOwnedEvent(.advertise(ownedAdv), codec: WireCodec(profile: opposite))
            }
        }

        // Discover.objectId encoded with CBOR tag-37 instead of text string is rejected as typeMismatch.
        let tag37Discover = try encodeWith(codec: WireCodec(profile: .axoloty1CBOR)) { writer throws(WireEncodeError) in
            try writer.beginObject()
            try writer.writeUUIDField("objectId", uuid)
            try writer.endObject()
        }
        #expect(throws: WireDecodeError.self) {
            try tag37Discover.withUnsafeBufferPointer { buffer in
                let reader = WireCodec(profile: .axoloty1CBOR).reader(bytes: buffer.baseAddress!, length: buffer.count)
                _ = try DiscoverWireData(from: reader)
            }
        }

        // Explicit binary / CBOR-only rejection in JSON without schema.
        let jsonCodec = WireCodec(profile: .coaty3JSON)
        let cborCodec = WireCodec(profile: .axoloty1CBOR)
        let binaryBytes: [UInt8] = [0xDE, 0xAD, 0xBE, 0xEF]

        #expect(throws: WireEncodeError.invalidValue) {
            _ = try encodeWith(codec: jsonCodec) { writer throws(WireEncodeError) in
                try writer.beginObject()
                try binaryBytes.withUnsafeBufferPointer { buffer throws(WireEncodeError) in
                    try writer.writeByteStringField("blob", ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
                }
                try writer.endObject()
            }
        }
        #expect(throws: WireEncodeError.invalidValue) {
            _ = try encodeWith(codec: jsonCodec) { writer throws(WireEncodeError) in
                try writer.beginObject()
                try writer.writeFloatField("nan", .nan)
                try writer.endObject()
            }
        }
        #expect(throws: WireEncodeError.invalidValue) {
            _ = try encodeWith(codec: jsonCodec) { writer throws(WireEncodeError) in
                try writer.beginObject()
                try writer.writeTagField("ts", 1)
                try writer.writeInt(123)
                try writer.endObject()
            }
        }

        // CBOR accepts byte string, float, and tag items; raw CBOR bytes cannot enter JSON OwnedIoValueWireData.
        let cborIoPayload = try encodeWith(codec: cborCodec) { writer throws(WireEncodeError) in
            try writer.beginObject()
            try binaryBytes.withUnsafeBufferPointer { buffer throws(WireEncodeError) in
                try writer.writeByteStringField("payload", ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
            }
            try writer.endObject()
        }
        try cborIoPayload.withUnsafeBufferPointer { buffer in
            let reader = cborCodec.reader(bytes: buffer.baseAddress!, length: buffer.count)
            let io = try IoValueWireData(from: reader)
            #expect(io.byteStringPayload?.ownedBytes() == binaryBytes)
            let rawItem = io.payload.ownedBytes()
            #expect(throws: WireDecodeError.self) {
                _ = try OwnedIoValueWireData(profile: .coaty3JSON, payload: rawItem)
            }
        }

        // Fractional numbers are rejected by readInt on both profiles.
        let jsonFraction = Array(#"{"val":1.5}"#.utf8)
        jsonFraction.withUnsafeBufferPointer { buffer in
            let reader = jsonCodec.reader(bytes: buffer.baseAddress!, length: buffer.count)
            #expect(reader.readInt("val") == nil)
        }
        let cborFraction = try encodeWith(codec: cborCodec) { writer throws(WireEncodeError) in
            try writer.beginObject()
            try writer.writeFloatField("val", 1.5)
            try writer.endObject()
        }
        cborFraction.withUnsafeBufferPointer { buffer in
            let reader = cborCodec.reader(bytes: buffer.baseAddress!, length: buffer.count)
            #expect(reader.readInt("val") == nil)
            #expect(reader.readFloat("val") == 1.5)
        }
    }

    // MARK: - Provider and Stream Helpers

    private func makeProvider(
        sourceID: UUID16,
        namespace: String,
        record: ThermometerRecord,
        baseCelsius: Int,
        objectIDText: String,
        transport: any AxolotyRuntimeTransport
    ) throws -> AxolotyRuntime {
        let codec = WireCodec(profile: transport.wireProfile)
        var builder = try RuntimeBuilder(sourceID: sourceID, namespace: namespace)
        let resolvePayload = try ThermometerSchema.encodeResolve(record, codec: codec)

        _ = try builder.respond(to: .discover) { invocation in
            guard case let .deliver(delivery) = invocation.action else { return .noResponse }
            let matched = try delivery.payload.withUnsafeBufferPointer { buffer -> Bool in
                guard let base = buffer.baseAddress else { return false }
                let reader = codec.reader(bytes: base, length: buffer.count)
                let discover = try DiscoverWireData(from: reader)
                if let objectId = discover.objectId {
                    return objectId.asString() == objectIDText
                }
                if let objectTypes = discover.objectTypes {
                    return ThermometerSchema.arrayContainsString(
                        objectTypes,
                        target: ThermometerSchema.objectType,
                        codec: codec
                    )
                }
                return false
            }
            return matched ? .response(resolvePayload) : .noResponse
        }

        _ = try builder.respond(to: .call(operation: ThermometerSchema.readOperation)) { invocation in
            guard case let .deliver(delivery) = invocation.action else { return .noResponse }
            let delta = try ThermometerSchema.decodeCallDelta(delivery.payload, codec: codec)
            let reply = try ThermometerSchema.encodeReturn(
                celsius: baseCelsius + record.calibrationOffset + delta,
                codec: codec
            )
            return .response(reply)
        }

        return AxolotyRuntime(definition: try builder.finish(), transport: transport)
    }

    private func collectDistinct(
        from stream: RuntimeEventStream,
        expectedSources: Set<UUID16>,
        correlationID: UUID16?,
        timeout: Duration = .seconds(5)
    ) async throws -> [UUID16: [UInt8]] {
        let result = await withTaskGroup(of: Result<[UUID16: [UInt8]], CarrierProofError>.self) { group in
            group.addTask {
                var collected: [UUID16: [UInt8]] = [:]
                for await event in stream {
                    if Task.isCancelled { return .failure(.timeout("cancelled")) }
                    guard event.context.provenance == .transport,
                          event.context.correlationID == correlationID,
                          expectedSources.contains(event.context.sourceID) else {
                        continue
                    }
                    collected[event.context.sourceID] = event.value
                    if collected.count == expectedSources.count {
                        return .success(collected)
                    }
                }
                return .failure(.streamEnded)
            }
            group.addTask {
                do { try await Task.sleep(for: timeout) } catch { return .failure(.timeout("cancelled")) }
                return .failure(.timeout("waiting for \(expectedSources.count) transport deliveries"))
            }
            defer { group.cancelAll() }
            return await group.next() ?? .failure(.streamEnded)
        }
        return try result.get()
    }
}

// MARK: - Profile-Neutral Schema & Codec

private enum CarrierProofError: Error {
    case malformedPayload
    case timeout(String)
    case streamEnded
}

private struct ThermometerRecord: Equatable, Sendable {
    let objectID: UUID16
    let name: String
    let calibrationOffset: Int
    let note: String?
    let vendorZone: String
}

private struct TelemetryRecord: Equatable, Sendable {
    let sensorID: UUID16
    let preciseCounter: Int
    let sawExplicitNullNote: Bool
}

private enum ThermometerSchema {
    static let objectType = "com.example.Thermometer"
    static let readOperation = "thermometer.read"
    static let telemetryChannel = "thermometer.telemetry"

    static let objectCodec = RuntimeValueCodec<ThermometerRecord>(
        encode: { record, writer in
            let bytes = try encodeSensorObject(record, codec: WireCodec(profile: writer.profile))
            try bytes.withUnsafeBufferPointer { buffer in
                try writer.writeRawValue(ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
            }
        },
        decode: { bytes, codec in try decodeSensorObject(bytes.ownedBytes(), codec: codec) }
    )

    static func integerCodec(_ key: StaticString) -> RuntimeValueCodec<Int> {
        .object(
            encode: { value, writer in
                try writer.beginObject()
                try writer.writeIntField(key, value)
                try writer.endObject()
            },
            decode: { reader, _ in
                guard let value = reader.readInt(key) else { throw CarrierProofError.malformedPayload }
                return value
            }
        )
    }

    static func encodeSensorObject(_ record: ThermometerRecord, codec: WireCodec) throws -> [UInt8] {
        try encodeWith(codec: codec) { writer throws(WireEncodeError) in
            try writer.beginObject()
            try writeStringMember(&writer, key: "coreType", value: "CoatyObject")
            try writer.writeComma()
            try writeStringMember(&writer, key: "objectType", value: objectType)
            try writer.writeComma()
            try writer.writeUUIDField("objectId", record.objectID)
            try writer.writeComma()
            try writeStringMember(&writer, key: "name", value: record.name)
            try writer.writeComma()
            try writer.writeIntField("calibrationOffset", record.calibrationOffset)
            if let note = record.note {
                try writer.writeComma()
                try writeStringMember(&writer, key: "note", value: note)
            }
            try writer.writeComma()
            try writeStringMember(&writer, key: "vendorZone", value: record.vendorZone)
            try writer.endObject()
        }
    }

    static func decodeSensorObject(_ bytes: [UInt8], codec: WireCodec) throws -> ThermometerRecord {
        try bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { throw CarrierProofError.malformedPayload }
            let reader = codec.reader(bytes: base, length: buffer.count)
            try reader.validate()
            guard let objectID = reader.readUUID("objectId"),
                  let name = decodeStringField("name", from: reader, codec: codec),
                  let offset = reader.readInt("calibrationOffset"),
                  let zone = decodeStringField("vendorZone", from: reader, codec: codec) else {
                throw CarrierProofError.malformedPayload
            }
            let note = decodeStringField("note", from: reader, codec: codec)
            return ThermometerRecord(
                objectID: objectID,
                name: name,
                calibrationOffset: offset,
                note: note,
                vendorZone: zone
            )
        }
    }

    static func encodeAdvertise(_ record: ThermometerRecord, codec: WireCodec) throws -> [UInt8] {
        let object = try encodeSensorObject(record, codec: codec)
        let owned = try OwnedAdvertiseWireData(codec: codec, object: object, privateData: nil)
        return try encodeOwnedEvent(.advertise(owned), codec: codec)
    }

    static func decodeAdvertise(_ bytes: [UInt8], codec: WireCodec) throws -> ThermometerRecord {
        let objectBytes = try bytes.withUnsafeBufferPointer { buffer -> [UInt8] in
            guard let base = buffer.baseAddress else { throw CarrierProofError.malformedPayload }
            let reader = codec.reader(bytes: base, length: buffer.count)
            return try AdvertiseWireData(from: reader).object.ownedBytes()
        }
        return try decodeSensorObject(objectBytes, codec: codec)
    }

    static func encodeDiscoverByType(codec: WireCodec) throws -> [UInt8] {
        let typesArray = try encodeWith(codec: codec) { writer throws(WireEncodeError) in
            try writer.beginArray()
            try writeStringElement(&writer, value: objectType)
            try writer.endArray()
        }
        let owned = try OwnedDiscoverWireData(
            codec: codec,
            externalId: nil,
            objectId: nil,
            objectTypes: typesArray,
            coreTypes: nil
        )
        return try encodeOwnedEvent(.discover(owned), codec: codec)
    }

    static func encodeDiscoverByObjectIDText(_ text: String, codec: WireCodec) throws -> [UInt8] {
        let owned = try OwnedDiscoverWireData(
            codec: codec,
            externalId: nil,
            objectId: Array(text.utf8),
            objectTypes: nil,
            coreTypes: nil
        )
        return try encodeOwnedEvent(.discover(owned), codec: codec)
    }

    static func encodeResolve(_ record: ThermometerRecord, codec: WireCodec) throws -> [UInt8] {
        let object = try encodeSensorObject(record, codec: codec)
        let owned = try OwnedResolveWireData(
            codec: codec,
            object: object,
            relatedObjects: nil,
            privateData: nil
        )
        return try encodeOwnedEvent(.resolve(owned), codec: codec)
    }

    static func decodeResolve(_ bytes: [UInt8], codec: WireCodec) throws -> ThermometerRecord {
        let objectBytes = try bytes.withUnsafeBufferPointer { buffer -> [UInt8] in
            guard let base = buffer.baseAddress else { throw CarrierProofError.malformedPayload }
            let reader = codec.reader(bytes: base, length: buffer.count)
            return try ResolveWireData(from: reader).object.ownedBytes()
        }
        return try decodeSensorObject(objectBytes, codec: codec)
    }

    static func encodeCall(delta: Int, codec: WireCodec) throws -> [UInt8] {
        let parameters = try encodeWith(codec: codec) { writer throws(WireEncodeError) in
            try writer.beginObject()
            try writer.writeIntField("delta", delta)
            try writer.endObject()
        }
        let owned = try OwnedCallWireData(codec: codec, parameters: parameters, filter: nil)
        return try encodeOwnedEvent(.call(owned), codec: codec)
    }

    static func decodeCallDelta(_ bytes: [UInt8], codec: WireCodec) throws -> Int {
        let paramBytes = try bytes.withUnsafeBufferPointer { buffer -> [UInt8] in
            guard let base = buffer.baseAddress else { throw CarrierProofError.malformedPayload }
            let reader = codec.reader(bytes: base, length: buffer.count)
            guard let params = try CallWireData(from: reader).parameters else {
                throw CarrierProofError.malformedPayload
            }
            return params.ownedBytes()
        }
        return try paramBytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { throw CarrierProofError.malformedPayload }
            let reader = codec.reader(bytes: base, length: buffer.count)
            try reader.validate()
            guard let delta = reader.readInt("delta") else { throw CarrierProofError.malformedPayload }
            return delta
        }
    }

    static func encodeReturn(celsius: Int, codec: WireCodec) throws -> [UInt8] {
        let result = try encodeWith(codec: codec) { writer throws(WireEncodeError) in
            try writer.beginObject()
            try writer.writeIntField("celsius", celsius)
            try writer.endObject()
        }
        let owned = try OwnedReturnWireData(codec: codec, result: result, executionInfo: nil, error: nil)
        return try encodeOwnedEvent(.returnEvent(owned), codec: codec)
    }

    static func decodeReturn(_ bytes: [UInt8], codec: WireCodec) throws -> Int {
        let resultBytes = try bytes.withUnsafeBufferPointer { buffer -> [UInt8] in
            guard let base = buffer.baseAddress else { throw CarrierProofError.malformedPayload }
            let reader = codec.reader(bytes: base, length: buffer.count)
            guard let result = try ReturnWireData(from: reader).result else {
                throw CarrierProofError.malformedPayload
            }
            return result.ownedBytes()
        }
        return try resultBytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { throw CarrierProofError.malformedPayload }
            let reader = codec.reader(bytes: base, length: buffer.count)
            try reader.validate()
            guard let celsius = reader.readInt("celsius") else { throw CarrierProofError.malformedPayload }
            return celsius
        }
    }

    static func encodeTelemetry(
        sensorID: UUID16,
        preciseCounter: Int,
        explicitNullNote: Bool,
        codec: WireCodec
    ) throws -> [UInt8] {
        let privateData = try encodeWith(codec: codec) { writer throws(WireEncodeError) in
            try writer.beginObject()
            try writer.writeUUIDField("sensorId", sensorID)
            try writer.writeComma()
            try writer.writeIntField("preciseCounter", preciseCounter)
            if explicitNullNote {
                try writer.writeComma()
                try writer.writeNullField("note")
            }
            try writer.endObject()
        }
        let owned = try OwnedChannelWireData(codec: codec, object: nil, objects: nil, privateData: privateData)
        return try encodeOwnedEvent(.channel(owned), codec: codec)
    }

    static func decodeTelemetry(_ bytes: [UInt8], codec: WireCodec) throws -> TelemetryRecord {
        let privateBytes = try bytes.withUnsafeBufferPointer { buffer -> [UInt8] in
            guard let base = buffer.baseAddress else { throw CarrierProofError.malformedPayload }
            let reader = codec.reader(bytes: base, length: buffer.count)
            guard let pd = try ChannelWireData(from: reader).privateData else {
                throw CarrierProofError.malformedPayload
            }
            return pd.ownedBytes()
        }
        return try privateBytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { throw CarrierProofError.malformedPayload }
            let reader = codec.reader(bytes: base, length: buffer.count)
            try reader.validate()
            guard let sensorID = reader.readUUID("sensorId"),
                  let preciseCounter = reader.readInt("preciseCounter") else {
                throw CarrierProofError.malformedPayload
            }
            var sawNull = false
            try reader.withObjectFields { field in
                if field.keyEquals("note"), field.kind == .null { sawNull = true }
            }
            return TelemetryRecord(
                sensorID: sensorID,
                preciseCounter: preciseCounter,
                sawExplicitNullNote: sawNull
            )
        }
    }

    static func arrayContainsString(_ arrayBytes: ByteSlice, target: String, codec: WireCodec) -> Bool {
        let owned = arrayBytes.ownedBytes()
        switch codec.profile {
        case .coaty3JSON:
            return String(decoding: owned, as: UTF8.self).contains("\"\(target)\"")
        case .axoloty1CBOR:
            return owned.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return false }
                var reader = CBORReader(bytes: base, length: buffer.count)
                guard let count = try? reader.readArrayHeader() else { return false }
                for _ in 0..<count {
                    if let slice = try? reader.readTextString(), slice.asString() == target {
                        return true
                    }
                }
                return false
            }
        }
    }

    private static func decodeStringField(_ key: StaticString, from reader: WireReader, codec: WireCodec) -> String? {
        guard let slice = reader.readString(key) else { return nil }
        var decoded = InlineArray<256, UInt8>(repeating: 0)
        guard let length = try? codec.copyDecodedString(slice, into: &decoded) else { return nil }
        return withUnsafeBytes(of: decoded) { raw in
            String(decoding: UnsafeBufferPointer(start: raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: length), as: UTF8.self)
        }
    }
}

private func writeStringMember(
    _ writer: inout WireWriter,
    key: StaticString,
    value: String
) throws(WireEncodeError) {
    let utf8 = Array(value.utf8)
    var failure: WireEncodeError?
    utf8.withUnsafeBufferPointer { buffer in
        do throws(WireEncodeError) {
            let slice = buffer.baseAddress.map { ByteSlice(bytes: $0, length: buffer.count) } ?? .empty
            try writer.writeStringField(key, slice)
        } catch {
            failure = error
        }
    }
    if let failure { throw failure }
}

private func writeStringElement(
    _ writer: inout WireWriter,
    value: String
) throws(WireEncodeError) {
    let utf8 = Array(value.utf8)
    var failure: WireEncodeError?
    utf8.withUnsafeBufferPointer { buffer in
        do throws(WireEncodeError) {
            let slice = buffer.baseAddress.map { ByteSlice(bytes: $0, length: buffer.count) } ?? .empty
            try writer.writeEncodedStringValue(slice)
        } catch {
            failure = error
        }
    }
    if let failure { throw failure }
}

private func encodeWith(
    codec: WireCodec,
    capacity: Int = WireBufferConfig.maxPayloadSize,
    _ body: (inout WireWriter) throws(WireEncodeError) -> Void
) throws(WireEncodeError) -> [UInt8] {
    var buffer = [UInt8](repeating: 0, count: capacity)
    let count = try buffer.withUnsafeMutableBufferPointer { (ptr) throws(WireEncodeError) -> Int in
        var writer = codec.writer(buffer: ptr.baseAddress!, capacity: ptr.count)
        try body(&writer)
        return writer.position
    }
    return Array(buffer.prefix(count))
}

private func encodeOwnedEvent(_ event: OwnedWireEvent, codec: WireCodec) throws(WireEncodeError) -> [UInt8] {
    try encodeWith(codec: codec, capacity: codec.maximumPayloadBytes) { (writer) throws(WireEncodeError) in
        try event.encode(to: &writer)
    }
}

private func containsSubsequence(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
    guard !needle.isEmpty, haystack.count >= needle.count else { return false }
    for start in 0...(haystack.count - needle.count) where haystack[start..<(start + needle.count)].elementsEqual(needle) {
        return true
    }
    return false
}

// MARK: - Carrier Harness (MQTTBinding + ZenohBinding)

private struct CapturedCarrierFrame: Sendable {
    let route: String
    let payload: [UInt8]
}

private final class CarrierHarness: @unchecked Sendable {
    private let carrier: CarrierSwitchingProofTests.Carrier
    private let mqttBroker: TestMQTTBroker?
    private let mqttPort: Int
    private let zenohHub: InProcessZenohHub?

    init(carrier: CarrierSwitchingProofTests.Carrier) async throws {
        self.carrier = carrier
        switch carrier {
        case .mqtt:
            let broker = TestMQTTBroker(configuration: .init(excludesPublisherFromDelivery: true))
            self.mqttPort = try broker.start()
            self.mqttBroker = broker
            self.zenohHub = nil
        case .zenoh:
            self.mqttBroker = nil
            self.mqttPort = 0
            self.zenohHub = InProcessZenohHub()
        }
    }

    func makeTransport() throws -> any AxolotyRuntimeTransport {
        switch carrier {
        case .mqtt:
            let configuration = try MQTTBindingConfiguration(
                host: "127.0.0.1",
                port: UInt16(mqttPort),
                connectionTimeoutMS: 2_000,
                operationTimeoutMS: 2_000
            )
            return try MQTTBinding(configuration: configuration)
        case .zenoh:
            let session = InProcessZenohSession(hub: zenohHub!)
            let configuration = try ZenohBindingConfiguration(mode: .peer, multicastScoutingEnabled: false)
            return ZenohBinding(
                configuration: configuration,
                session: session,
                receivePumpIntervalNanoseconds: 2_000_000
            )
        }
    }

    func capturedFrames() -> [CapturedCarrierFrame] {
        switch carrier {
        case .mqtt:
            return mqttBroker?.publishedFrames().map { CapturedCarrierFrame(route: $0.topic, payload: $0.payload) } ?? []
        case .zenoh:
            return zenohHub?.capturedFrames() ?? []
        }
    }

    func shutdown() async {
        mqttBroker?.stop()
    }
}

private final class InProcessZenohHub: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [ObjectIdentifier: InProcessZenohSession] = [:]
    private var published: [CapturedCarrierFrame] = []

    func register(_ session: InProcessZenohSession) {
        lock.withLock { sessions[ObjectIdentifier(session)] = session }
    }

    func unregister(_ session: InProcessZenohSession) {
        lock.withLock { _ = sessions.removeValue(forKey: ObjectIdentifier(session)) }
    }

    func publish(route: [UInt8], payload: [UInt8], from sender: InProcessZenohSession) {
        let routeString = String(decoding: route, as: UTF8.self)
        let targets: [InProcessZenohSession] = lock.withLock {
            published.append(.init(route: routeString, payload: payload))
            return sessions.values.filter { $0 !== sender }
        }
        for target in targets {
            target.enqueueMatching(route: route, routeString: routeString, payload: payload)
        }
    }

    func capturedFrames() -> [CapturedCarrierFrame] {
        lock.withLock { published }
    }
}

private final class InProcessZenohSession: ZenohBindingSession, @unchecked Sendable {
    private let hub: InProcessZenohHub
    private let lock = NSLock()
    private var isOpen = false
    private var nextID = 0
    private var subscriptions: [Int: String] = [:]
    private var queues: [Int: [([UInt8], [UInt8])]] = [:]

    init(hub: InProcessZenohHub) {
        self.hub = hub
    }

    func open(
        endpoint: [UInt8],
        mode: ZenohBindingMode,
        multicastScoutingEnabled: Bool,
        maximumPayloadBytes: Int
    ) -> ZenohResult {
        _ = (endpoint, mode, multicastScoutingEnabled, maximumPayloadBytes)
        lock.withLock { isOpen = true }
        hub.register(self)
        return .success
    }

    func close() -> ZenohResult {
        lock.withLock {
            isOpen = false
            subscriptions.removeAll()
            queues.removeAll()
        }
        hub.unregister(self)
        return .success
    }

    func publish(route: [UInt8], payload: [UInt8]) -> ZenohResult {
        guard lock.withLock({ isOpen }) else { return .notOpen }
        hub.publish(route: route, payload: payload, from: self)
        return .success

    }

    func subscribe(route: [UInt8]) throws(AxolotyError) -> Int {
        let id: Int? = lock.withLock {
            guard isOpen else { return nil }
            nextID += 1
            subscriptions[nextID] = String(decoding: route, as: UTF8.self)
            return nextID
        }
        guard let id else {
            throw AxolotyError.runtime(code: .notStarted, reason: "session closed")
        }
        return id
    }

    func unsubscribe(_ subscription: Int) -> ZenohResult {
        lock.withLock {
            subscriptions.removeValue(forKey: subscription)
            queues.removeValue(forKey: subscription)
            return .success
        }
    }

    func poll(_ subscription: Int, into storage: inout ZenohFrameStorage) -> ZenohPollResult {
        lock.withLock {
            guard var items = queues[subscription], !items.isEmpty else {
                return .result(.queueEmpty)
            }
            let (key, payload) = items.removeFirst()
            queues[subscription] = items
            storage.storeMockFrame(key: key, payload: payload)
            return .frame(ZenohFrame(keyLength: key.count, payloadLength: payload.count))
        }
    }

    func connectedRouterCount() -> ZenohRouterCountResult { .count(0) }

    func enqueueMatching(route: [UInt8], routeString: String, payload: [UInt8]) {
        lock.withLock {
            guard isOpen else { return }
            for (id, filter) in subscriptions where Self.matches(filter: filter, route: routeString) {
                queues[id, default: []].append((route, payload))
            }
        }
    }

    private static func matches(filter: String, route: String) -> Bool {
        let filterLevels = filter.split(separator: "/", omittingEmptySubsequences: false)
        let routeLevels = route.split(separator: "/", omittingEmptySubsequences: false)
        guard filterLevels.count == routeLevels.count else { return false }
        return zip(filterLevels, routeLevels).allSatisfy { f, r in f == "*" || f == r }
    }
}
#endif
