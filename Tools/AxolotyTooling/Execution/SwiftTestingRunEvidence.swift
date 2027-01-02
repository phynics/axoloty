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
            // Xcode prints SF Symbols and two spaces instead of the portable glyphs.
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard fields.count == 2 else { return false }
            let body = fields[1].trimmingCharacters(in: .whitespaces)
            guard body.hasPrefix("Test "), !body.hasPrefix("Test run ") else { return false }
            switch fields[0] {
            case "◇", "\u{1007C8}": return body.hasSuffix(" started.")
            case "✔", "\u{10105B}": return body.contains(" passed after ")
            default: return false
            }
        }
    }
}
