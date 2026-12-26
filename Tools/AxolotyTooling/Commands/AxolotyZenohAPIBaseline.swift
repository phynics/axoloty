// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// Inspects the public symbols of `AxolotyZenoh`, which only a build against the
/// pinned zenoh-c archive contains.
///
/// It shares the archive and the build directory of ``AxolotyZenohOfflineSuite``.
struct AxolotyZenohAPIBaseline {
    /// What to do with the symbols, as an argument of the check script.
    enum Mode: String, Sendable {
        /// Compares them with the checked-in inventory.
        case check
        /// Rewrites the checked-in inventory.
        case update
        /// Compares them with the inventory of the last release.
        case released
    }

    private let environment: [String: String]
    private let mode: Mode

    init(mode: Mode, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.mode = mode
        self.environment = environment
    }

    func run() -> AxolotyCommandResult {
        let toolchain = AxolotyZenohToolchain(environment: environment)
        let root = URL(fileURLWithPath: environment["WORKDIR"] ?? FileManager.default.currentDirectoryPath)
            .standardizedFileURL
        do {
            let zenohC = try toolchain.provisionZenohC(
                in: root.appending(path: AxolotyZenohOfflineSuite.zenohCDirectory)
            )
            try toolchain.runCommand(
                root.appending(path: "Tests/Support/checks/generate-core-api-baseline.sh").path,
                arguments: [mode.rawValue, "zenoh"],
                environment: zenohC.environment(extending: environment),
                streamsOutput: true
            )
            return AxolotyCommandResult(standardOutput: "PASS: AxolotyZenoh API \(mode.rawValue)\n")
        } catch {
            return AxolotyCommandResult(
                standardError: "FAIL: AxolotyZenoh API \(mode.rawValue): \(error.localizedDescription)\n",
                exitCode: 1
            )
        }
    }
}
