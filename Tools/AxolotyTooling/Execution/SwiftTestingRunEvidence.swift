// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// Finds out from console output whether a `swift test` command ran a test.
///
/// In Swift 6.4, `swift test` can lose console lines. One of the two lines of a
/// test is therefore enough. See "Counting tests" in `docs/testing.md`.
enum SwiftTestingRunEvidence {
    /// Checks for the "started" or "passed" line of at least one test.
    ///
    /// The lines of a whole run or a suite do not count, because they also
    /// appear when every test was skipped.
    static func showsTestThatRan(in output: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("◇ Test "), line.hasSuffix(" started.") {
                return !line.hasPrefix("◇ Test run ")
            }
            return line.hasPrefix("✔ Test ") && line.contains(" passed after ")
                && !line.hasPrefix("✔ Test run ")
        }
    }
}
