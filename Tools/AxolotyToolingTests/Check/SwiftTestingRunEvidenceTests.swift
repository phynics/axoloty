// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import AxolotyTooling
import Testing

@Test("a test ran if its started or its passed line is there", arguments: [
    ("◇ Test probe() started.", true),
    ("  ◇ Test probe() started.", true),
    ("✔ Test probe() passed after 0.001 seconds.", true),
    ("✔ Test runsOnce() passed after 0.001 seconds.", true),
    ("◇ Test case passing 1 argument value → 1 to probe(value:) started.", true),
    ("", false),
    ("◇ Test run started.", false),
    ("✔ Test run with 1 test in 1 suite passed after 0.001 seconds.", false),
    ("◇ Suite Probes started.\n✔ Suite Probes passed after 0.001 seconds.", false),
    ("➜ Test probe() skipped.", false),
])
func runEvidence(output: String, expected: Bool) {
    #expect(SwiftTestingRunEvidence.showsTestThatRan(in: output) == expected)
}
