// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire
import Testing
@testable import Axoloty

extension ProtocolTraceTests {
    @Test("Tracking pressure and G8 with 1.9 admission", .timeLimit(.minutes(1)))
    func trackingFlagTrial() async throws {
        try await TrackingTrial(name: "flag", flag: { $0.isTracked }, read: nil).compare()
    }
}
