// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import AxolotyTooling
import Foundation
import Testing

/// The repository root, resolved from this file rather than the working
/// directory.
///
/// These tests run from the Tools package, whose working directory is `Tools/`
/// rather than the checkout root. Anchoring on `#filePath` keeps them correct
/// wherever they are invoked from.
private func repositoryRoot(_ file: StaticString = #filePath) -> URL {
    URL(fileURLWithPath: "\(file)")
        .deletingLastPathComponent()   // Policy
        .deletingLastPathComponent()   // AxolotyToolingTests
        .deletingLastPathComponent()   // Tools
        .deletingLastPathComponent()   // checkout root
}

@Test
func repositoryAuthorityPassesForCheckout() throws {
    let root = repositoryRoot()
    let report = AxolotyRepositoryAuthorityValidator(root: root).validate()

    #expect(report.status == "passed", "\(report.findings)")

    // Read the checkout's real VERSION file rather than hardcoding it, so
    // this assertion cannot drift out of sync with the next version bump.
    // `RepositoryAuthority` does not govern this test file itself (it also
    // holds unrelated synthetic version fixtures elsewhere), so nothing else
    // catches that drift.
    let checkoutVersion = try String(contentsOf: root.appendingPathComponent("VERSION"), encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(report.version == checkoutVersion)
}

@Test
func repositoryAuthorityCommandSupportsHumanAndJSONOutput() throws {
    let root = repositoryRoot()
    let dispatcher = AxolotyCommandDispatcher(
        repositoryRoot: root,
        installSignalHandler: false
    )

    let human = dispatcher.run(arguments: ["repository", "validate"])
    #expect(human.exitCode == 0)
    #expect(human.standardOutput == "repository authority: passed\n")

    let json = dispatcher.run(arguments: ["repository", "validate", "--format", "json"])
    #expect(json.exitCode == 0)
    let report = try JSONDecoder().decode(
        AxolotyRepositoryAuthorityReport.self,
        from: Data(json.standardOutput.utf8)
    )
    #expect(report.status == "passed")
    #expect(report.findings.isEmpty)

    let embeddedContract = dispatcher.run(arguments: [
        "repository", "validate", "--embedded-consumer-contract", "--format", "json",
    ])
    #expect(embeddedContract.exitCode == 0)
    let embeddedReport = try JSONDecoder().decode(
        AxolotyRepositoryAuthorityReport.self,
        from: Data(embeddedContract.standardOutput.utf8)
    )
    #expect(embeddedReport.status == "passed", "\(embeddedReport.findings)")
}

@Test
func repositoryAuthorityRejectsVersionDriftAndNonWaivableExceptions() throws {
    let fixture = try makeAuthorityFixture(
        makefileVersion: "0.5.0",
        exception: """
        {"schemaVersion":1,"exceptions":[{"id":"E-1","invariant":"INV-001","paths":["Tools/X.swift"],"reason":"probe","ownerIssue":"#629","owner":"team","compensatingTests":["probe"],"introducedDate":"2026-08-20","expiry":{"kind":"release","value":"0.6.0"},"removalCondition":"remove after G1"}]}
        """
    )
    defer { try? FileManager.default.removeItem(at: fixture) }

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()
    #expect(report.status == "failed")
    #expect(report.findings.contains { $0.rule == "version.claim" && $0.path == "Makefile" })
    #expect(report.findings.contains { $0.rule == "exceptions.non-waivable" })
}

@Test
func repositoryAuthorityIgnoresHistoricalVersionClaims() throws {
    let fixture = try makeAuthorityFixture()
    defer { try? FileManager.default.removeItem(at: fixture) }
    let historical = fixture.appendingPathComponent("docs/releases/0.4.md")
    try FileManager.default.createDirectory(at: historical.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("# Axoloty 0.4.0 release notes\n".utf8).write(to: historical)

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()
    #expect(report.status == "passed")
}

@Test
func repositoryAuthorityIgnoresGeneratedDependencyDocumentation() throws {
    let fixture = try makeAuthorityFixture()
    defer { try? FileManager.default.removeItem(at: fixture) }
    let dependencyReadme = fixture.appendingPathComponent(
        "Tests/ReferenceAgent/node_modules/example/README.md"
    )
    try FileManager.default.createDirectory(
        at: dependencyReadme.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try "[missing](not-present.md)\n".write(
        to: dependencyReadme,
        atomically: true,
        encoding: .utf8
    )
    let worktreeReadme = fixture.appendingPathComponent(
        ".worktree/other-checkout/README.md"
    )
    try FileManager.default.createDirectory(
        at: worktreeReadme.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try "[missing](not-present.md)\n".write(
        to: worktreeReadme,
        atomically: true,
        encoding: .utf8
    )

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()
    #expect(report.status == "passed", "\(report.findings)")
}

@Test
func repositoryAuthorityCountsOnlyInvariantDeclarations() throws {
    let fixture = try makeAuthorityFixture()
    defer { try? FileManager.default.removeItem(at: fixture) }
    let architecture = fixture.appendingPathComponent("ARCHITECTURE.md")
    try """
    # Architecture

    ## Architectural invariants
    - `INV-001` shared production processor (non-waivable)
    - `INV-002` bounded state

    The shared rule is identified by `INV-001` in this explanation and cannot
    be waived.
    """.write(to: architecture, atomically: true, encoding: .utf8)

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()
    #expect(!report.findings.contains { $0.rule == "architecture.invariants" })
}

@Test
func repositoryAuthorityAcceptsFullSemanticVersions() throws {
    let fixture = try makeAuthorityFixture(version: "1.2.3-rc.1+build.7")
    defer { try? FileManager.default.removeItem(at: fixture) }

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()
    #expect(report.status == "passed")
    #expect(report.version == "1.2.3-rc.1+build.7")
}

@Test
func repositoryAuthorityRejectsMalformedExceptionValuesAndMissingTargets() throws {
    let exception = """
    {"schemaVersion":1,"exceptions":[
      {"id":"E-1","invariant":"INV-002","paths":["/absolute.swift"],"reason":" ","ownerIssue":"","owner":7,"compensatingTests":["Tests/Missing.swift"],"introducedDate":"not-a-date","expiry":{"kind":"date","value":"not-a-date"},"removalCondition":""},
      "not-an-object"
    ]}
    """
    let fixture = try makeAuthorityFixture(exception: exception)
    defer { try? FileManager.default.removeItem(at: fixture) }

    let rules = Set(AxolotyRepositoryAuthorityValidator(root: fixture).validate().findings.map(\.rule))
    #expect(rules.isSuperset(of: [
        "exceptions.paths", "exceptions.tests", "exceptions.value", "exceptions.issue",
        "exceptions.introduced-date", "exceptions.expiry", "exceptions.schema",
    ]))
}

@Test
func repositoryAuthorityRejectsWrongLedgerCollectionTypes() throws {
    let fixture = try makeAuthorityFixture(exception: #"{"schemaVersion":1,"exceptions":{}}"#)
    defer { try? FileManager.default.removeItem(at: fixture) }

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()
    #expect(report.findings.contains { $0.rule == "exceptions.schema" })
}

@Test
func repositoryAuthorityChecksDocCVersionArticlesAndMarkdownAnchors() throws {
    let fixture = try makeAuthorityFixture()
    defer { try? FileManager.default.removeItem(at: fixture) }
    try """
    # Getting Started
    .package(url: "https://example.invalid", from: "0.5.0")
    [Missing heading](../../README.md#does-not-exist)
    <doc:Missing-article>
    """.write(
        to: fixture.appendingPathComponent("Source/Axoloty.docc/GettingStarted.md"),
        atomically: true,
        encoding: .utf8
    )

    let rules = Set(AxolotyRepositoryAuthorityValidator(root: fixture).validate().findings.map(\.rule))
    #expect(rules.contains("version.claim"))
    #expect(rules.contains("links.anchor"))
    #expect(rules.contains("links.docc.resolve"))
}

@Test
func repositoryAuthorityRejectsVolatileRootGuidance() throws {
    let fixture = try makeAuthorityFixture()
    defer { try? FileManager.default.removeItem(at: fixture) }
    let rootAgents = fixture.appendingPathComponent("AGENTS.md")
    try (try String(contentsOf: rootAgents, encoding: .utf8) + "Use /dev/ttyACM0 for release 0.6.0.\n")
        .write(to: rootAgents, atomically: true, encoding: .utf8)
    let rules = Set(AxolotyRepositoryAuthorityValidator(root: fixture).validate().findings.map(\.rule))
    #expect(rules.contains("agents.release-number"))
    #expect(rules.contains("agents.volatile"))
}

@Test
func repositoryAuthorityChecksEveryCurrentVersionClaim() throws {
    let fixture = try makeAuthorityFixture()
    defer { try? FileManager.default.removeItem(at: fixture) }
    try (try String(contentsOf: fixture.appendingPathComponent("README.md"), encoding: .utf8) +
        ".package(url: \"https://example.invalid/second\", from: \"0.5.0\")\n")
        .write(to: fixture.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
    try "# Roadmap\ncurrent released version (`0.5.0`)\n".write(
        to: fixture.appendingPathComponent("docs/ROADMAP.md"), atomically: true, encoding: .utf8
    )

    let paths = Set(AxolotyRepositoryAuthorityValidator(root: fixture).validate().findings
        .filter { $0.rule == "version.claim" }.compactMap(\.path))
    #expect(paths.isSuperset(of: ["README.md", "docs/ROADMAP.md"]))
}

@Test
func repositoryAuthorityRequiresFilesTestsAndKnownOwnerIssues() throws {
    let exception = """
    {"schemaVersion":1,"exceptions":[
      {"id":"E-1","invariant":"INV-002","paths":["Tools"],"reason":"probe","ownerIssue":"#999999","owner":"team","compensatingTests":["README.md"],"introducedDate":"2026-08-20","expiry":{"kind":"release","value":"0.6.0"},"removalCondition":"remove after probe"}
    ]}
    """
    let fixture = try makeAuthorityFixture(exception: exception)
    defer { try? FileManager.default.removeItem(at: fixture) }

    let rules = Set(AxolotyRepositoryAuthorityValidator(root: fixture).validate().findings.map(\.rule))
    #expect(rules.isSuperset(of: ["exceptions.paths", "exceptions.tests", "exceptions.issue"]))
}

@Test
func repositoryAuthorityAcceptsWellFormedException() throws {
    let exception = """
    {"schemaVersion":1,"exceptions":[
      {"id":"E-1","invariant":"INV-002","paths":["Tools/X.swift"],"reason":"probe","ownerIssue":"#629","owner":"team","compensatingTests":["Tests/ProbeTests.swift#boundedProbe"],"introducedDate":"2026-08-20","expiry":{"kind":"release","value":"0.6.0"},"removalCondition":"remove after probe"}
    ]}
    """
    let fixture = try makeAuthorityFixture(exception: exception)
    defer { try? FileManager.default.removeItem(at: fixture) }
    try Data("struct X {}\n".utf8).write(to: fixture.appendingPathComponent("Tools/X.swift"))
    try Data("func boundedProbe() {}\n".utf8).write(to: fixture.appendingPathComponent("Tests/ProbeTests.swift"))

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()
    #expect(report.status == "passed", "\(report.findings)")
}

@Test
func repositoryAuthorityRejectsSiblingPrefixLinkEscape() throws {
    let fixture = try makeAuthorityFixture()
    let sibling = URL(fileURLWithPath: fixture.path + "-sibling")
    defer {
        try? FileManager.default.removeItem(at: fixture)
        try? FileManager.default.removeItem(at: sibling)
    }
    try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
    try Data("# Outside\n".utf8).write(to: sibling.appendingPathComponent("outside.md"))
    let target = "../" + sibling.lastPathComponent + "/outside.md"
    try (try String(contentsOf: fixture.appendingPathComponent("README.md"), encoding: .utf8) +
        "[outside](\(target))\n")
        .write(to: fixture.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()
    #expect(report.findings.contains { $0.rule == "links.scope" })
}

/// The policy must fail closed: a forbidden import is a finding, not a warning.
@Test
func modulePolicyRejectsAForbiddenImport() throws {
    let fixture = try makeAuthorityFixture(sources: [
        "Packages/FixtureWire/Sources/Wire.swift": "import AllowedModule\nimport Foundation\n",
    ])
    defer { try? FileManager.default.removeItem(at: fixture) }

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()

    #expect(report.status == "failed")
    #expect(report.findings.contains {
        $0.rule == "modules.forbidden"
            && $0.path == "Packages/FixtureWire/Sources/Wire.swift"
            && $0.message.contains("Foundation")
    })
}

/// An import that is neither allowed nor forbidden is still a finding. A policy
/// that only listed prohibitions would silently accept a new dependency.
@Test
func modulePolicyRejectsAnUndeclaredImport() throws {
    let fixture = try makeAuthorityFixture(sources: [
        "Packages/FixtureWire/Sources/Wire.swift": "import AllowedModule\nimport SomethingNew\n",
    ])
    defer { try? FileManager.default.removeItem(at: fixture) }

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()

    #expect(report.status == "failed")
    #expect(report.findings.contains { $0.rule == "modules.undeclared" && $0.message.contains("SomethingNew") })
}

/// An allowed import nothing uses is the same class of boundary drift as an
/// undeclared one: it grants access nothing needs, which is exactly how a
/// real dependency (`AxolotyCoatyModels` allowing `AxolotyWire` when only
/// `AxolotyObjectModel` was ever imported) went unnoticed until this rule
/// existed.
@Test
func modulePolicyRejectsAnUnusedAllowedImport() throws {
    let fixture = try makeAuthorityFixture(modulePolicy: """
    {"schemaVersion":1,"roles":{"portable":"p"},"platformClasses":{"portable":"p"},
     "forbiddenEverywhere":[],
     "targets":[{"name":"FixtureWire","role":"portable","platformClass":"portable",
       "path":"Packages/FixtureWire/Sources",
       "allowedImports":["AllowedModule","NeverImported"],"forbiddenImports":[]}]}
    """, sources: ["Packages/FixtureWire/Sources/Wire.swift": "import AllowedModule\n"])
    defer { try? FileManager.default.removeItem(at: fixture) }

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()

    #expect(report.status == "failed")
    #expect(report.findings.contains {
        $0.rule == "modules.unused"
            && $0.path == "Packages/FixtureWire/Sources"
            && $0.message.contains("NeverImported")
    })
    #expect(!report.findings.contains { $0.message.contains("AllowedModule") })
}

/// Attributed imports must be seen. `@preconcurrency import MQTTNIO` and
/// `@_spi(...) import AxolotyProtocol` both appear in this repository, and a
/// scanner that only matched bare `import` lines would report a clean tree.
@Test
func modulePolicySeesAttributedImports() throws {
    let fixture = try makeAuthorityFixture(sources: [
        "Packages/FixtureWire/Sources/Wire.swift": """
        import AllowedModule
        @preconcurrency import NIO
        @_spi(SomeSPI) import SomethingNew
        @preconcurrency @_spi(Other) import Foundation
        """,
    ])
    defer { try? FileManager.default.removeItem(at: fixture) }

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()

    #expect(report.findings.contains { $0.rule == "modules.forbidden" && $0.message.contains("NIO") })
    #expect(report.findings.contains { $0.rule == "modules.undeclared" && $0.message.contains("SomethingNew") })
    #expect(report.findings.contains { $0.rule == "modules.forbidden" && $0.message.contains("Foundation") })
}

/// An access level on an import must not hide it. `internal import
/// AxolotyZenohCore` appears in this repository, and a forbidden module stays
/// forbidden when its import is private.
@Test(arguments: ["public", "package", "internal", "fileprivate", "private"])
func modulePolicySeesImportsWithAnAccessLevel(level: String) throws {
    let fixture = try makeAuthorityFixture(sources: [
        "Packages/FixtureWire/Sources/Wire.swift": """
        \(level) import AllowedModule
        \(level) import Foundation
        @preconcurrency \(level) import SomethingNew
        """,
    ])
    defer { try? FileManager.default.removeItem(at: fixture) }

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()

    #expect(!report.findings.contains { $0.message.contains("AllowedModule") })
    #expect(report.findings.contains { $0.rule == "modules.forbidden" && $0.message.contains("Foundation") })
    #expect(report.findings.contains { $0.rule == "modules.undeclared" && $0.message.contains("SomethingNew") })
}

/// Nested sources are covered. The host runtime keeps Executor, IO, and
/// Transport subdirectories, so a non-recursive scan would miss the transport.
@Test
func modulePolicyScansNestedSources() throws {
    let fixture = try makeAuthorityFixture(sources: [
        "Packages/FixtureWire/Sources/Nested/Deep.swift": "import Foundation\n",
    ])
    defer { try? FileManager.default.removeItem(at: fixture) }

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()

    #expect(report.findings.contains { $0.rule == "modules.forbidden" && $0.message.contains("Foundation") })
}

/// A policy that contradicts itself is a policy error, not a source error.
@Test
func modulePolicyRejectsContradictoryDeclarations() throws {
    let fixture = try makeAuthorityFixture(modulePolicy: """
    {"schemaVersion":1,"roles":{"portable":"p"},"platformClasses":{"portable":"p"},
     "forbiddenEverywhere":[],
     "targets":[{"name":"FixtureWire","role":"portable","platformClass":"portable",
       "path":"Packages/FixtureWire/Sources",
       "allowedImports":["Foundation"],"forbiddenImports":["Foundation"]}]}
    """, sources: ["Packages/FixtureWire/Sources/Wire.swift": "\n"])
    defer { try? FileManager.default.removeItem(at: fixture) }

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()

    #expect(report.findings.contains { $0.rule == "modules.contradiction" })
}

/// A portable target that imports a host target contradicts its platform
/// class, because the imported implementation is host-only. `AxolotyZenohCore`
/// is the real instance of this edge, and the rule keeps its adapter/portable
/// classification from drifting to host without a declared interface.
@Test
func modulePolicyRejectsPortableTargetImportingHostTarget() throws {
    let fixture = try makeAuthorityFixture(modulePolicy: """
    {"schemaVersion":1,"roles":{"portable":"p"},
     "platformClasses":{"portable":"p","host":"h"},
     "forbiddenEverywhere":[],
     "targets":[
       {"name":"FixtureWire","role":"portable","platformClass":"portable",
        "path":"Packages/FixtureWire/Sources",
        "allowedImports":["AllowedModule","FixtureHost"],"forbiddenImports":[]},
       {"name":"FixtureHost","role":"adapter","platformClass":"host",
        "path":"Packages/FixtureHost/Sources",
        "allowedImports":[],"forbiddenImports":[]}]}
    """, sources: [
        "Packages/FixtureWire/Sources/Wire.swift": "import AllowedModule\nimport FixtureHost\n",
        "Packages/FixtureHost/Sources/Host.swift": "struct FixtureHostSource {}\n",
    ])
    defer { try? FileManager.default.removeItem(at: fixture) }

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()

    #expect(report.findings.contains {
        $0.rule == "modules.platform.import"
            && $0.message.contains("FixtureWire")
            && $0.message.contains("FixtureHost")
    })
}

/// A host target may be imported by a portable target only when it declares
/// that its public interface is portable. The `CAxolotyZenoh` façade uses this
/// to keep `AxolotyZenohCore` portable while its implementation stays host.
@Test
func modulePolicyAllowsPortableTargetImportingDeclaredPortableInterface() throws {
    let fixture = try makeAuthorityFixture(modulePolicy: """
    {"schemaVersion":1,"roles":{"portable":"p"},
     "platformClasses":{"portable":"p","host":"h"},
     "forbiddenEverywhere":[],
     "targets":[
       {"name":"FixtureWire","role":"portable","platformClass":"portable",
        "path":"Packages/FixtureWire/Sources",
        "allowedImports":["AllowedModule","FixtureHost"],"forbiddenImports":[]},
       {"name":"FixtureHost","role":"adapter","platformClass":"host",
        "portableInterface":true,
        "path":"Packages/FixtureHost/Sources",
        "allowedImports":[],"forbiddenImports":[]}]}
    """, sources: [
        "Packages/FixtureWire/Sources/Wire.swift": "import AllowedModule\nimport FixtureHost\n",
        "Packages/FixtureHost/Sources/Host.swift": "struct FixtureHostSource {}\n",
    ])
    defer { try? FileManager.default.removeItem(at: fixture) }

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()

    #expect(!report.findings.contains { $0.rule == "modules.platform.import" })
}

/// A missing or unreadable policy fails rather than silently skipping.
@Test
func modulePolicyMustBePresent() throws {
    let fixture = try makeAuthorityFixture(sources: ["Packages/FixtureWire/Sources/Wire.swift": "\n"])
    defer { try? FileManager.default.removeItem(at: fixture) }
    try FileManager.default.removeItem(at: fixture.appendingPathComponent("docs/module-policy.yml"))

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()

    #expect(report.status == "failed")
    #expect(report.findings.contains { $0.rule == "modules.read" })
}

/// Manifest coverage checks a declared target and rejects an inventory entry
/// that has neither a policy record nor a documented exemption.
@Test
func modulePolicyCoversSwiftPMManifestTargets() throws {
    let declaredFixture = try makeAuthorityFixture()
    defer { try? FileManager.default.removeItem(at: declaredFixture) }

    let declaredReport = AxolotyRepositoryAuthorityValidator(root: declaredFixture).validate()
    #expect(declaredReport.status == "passed", "\(declaredReport.findings)")

    let undeclaredFixture = try makeAuthorityFixture()
    defer { try? FileManager.default.removeItem(at: undeclaredFixture) }
    let rootManifest = undeclaredFixture.appendingPathComponent("Package.swift")
    try """
    let package = Package(
        targets: [
            .target(name: "FixtureWire"),
            .target(name: "UnlistedTarget")
        ]
    )
    // .target(name: "CommentedTarget") is not a manifest declaration.
    """.write(to: rootManifest, atomically: true, encoding: .utf8)
    try """
    let package = Package(
        targets: [.target(name: "ZenohUnlistedTarget")]
    )
    """.write(
        to: undeclaredFixture.appendingPathComponent("Packages/AxolotyZenoh/Package.swift"),
        atomically: true,
        encoding: .utf8
    )

    let undeclaredReport = AxolotyRepositoryAuthorityValidator(root: undeclaredFixture).validate()
    #expect(undeclaredReport.status == "failed")
    #expect(undeclaredReport.findings.contains {
        $0.rule == "modules.target.uncovered"
            && $0.path == "Package.swift"
            && $0.message.contains("UnlistedTarget")
    })
    #expect(undeclaredReport.findings.contains {
        $0.rule == "modules.target.uncovered"
            && $0.path == "Packages/AxolotyZenoh/Package.swift"
            && $0.message.contains("ZenohUnlistedTarget")
    })
    #expect(!undeclaredReport.findings.contains { $0.message.contains("CommentedTarget") })
}

/// A declared target whose directory is gone is a finding, so a renamed or
/// deleted target cannot quietly drop out of policy coverage.
@Test
func modulePolicyRejectsAMissingTargetDirectory() throws {
    let fixture = try makeAuthorityFixture(modulePolicy: """
    {"schemaVersion":1,"roles":{"portable":"p"},"platformClasses":{"portable":"p"},
     "forbiddenEverywhere":[],
     "targets":[{"name":"Departed","role":"portable","platformClass":"portable",
       "path":"Packages/Departed/Sources","allowedImports":[],"forbiddenImports":[]}]}
    """)
    defer { try? FileManager.default.removeItem(at: fixture) }

    let report = AxolotyRepositoryAuthorityValidator(root: fixture).validate()

    #expect(report.status == "failed")
    #expect(report.findings.contains { $0.rule == "modules.path" })
}

private func makeAuthorityFixture(
    version: String = "0.5.1",
    makefileVersion: String? = nil,
    exception: String = "{\"schemaVersion\":1,\"exceptions\":[]}",
    modulePolicy: String = defaultFixtureModulePolicy,
    sources: [String: String] = [:]
) throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("axoloty-authority-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let files: [String: String] = [
        "Package.swift": "let package = Package(targets: [.target(name: \"FixtureWire\")])\n",
        "Packages/AxolotyZenoh/Package.swift": "let package = Package(targets: [])\n",
        "VERSION": version + "\n",
        "README.md": "# Axoloty\n.package(url: \"https://example.invalid\", from: \"\(version)\")\n",
        "Source/Axoloty.docc/GettingStarted.md": "# Getting Started\n.package(url: \"https://example.invalid\", from: \"\(version)\")\n",
        "Makefile": "AXOLOTY_CONSUMER_VERSION ?= \(makefileVersion ?? version)\n",
        "Tests/Support/checks/check-axoloty-semver-consumer.sh": "version=${AXOLOTY_CONSUMER_VERSION:-\(version)}\n",
        "Tools/AxolotyTooling/Commands/AxolotyCommandDispatcher.swift": "private static let version = \"\(version)\"\n",
        "Tools/AxolotyToolingTests/Commands/AxolotyCommandDispatcherTests.swift": "#expect(result.standardOutput == \"axoloty-tool \(version)\")\n",
        "Tools/AxolotyToolingTests/Commands/AxolotyServeRoutingTests.swift": "#expect(result.standardOutput == \"ax \(version)\")\n",
        "docs/API.md": "# Axoloty \(version) API documentation\n> Axoloty \(version) is current.\n",
        "docs/SUPPORT_MATRIX.md": "# Axoloty \(version) support matrix\nThis is the \(version) checkpoint.\n",
        "SECURITY.md": "# Security policy\n",
        "ARCHITECTURE.md": "# Architecture\n- `INV-001` shared production processor (non-waivable)\n- `INV-002` bounded state\n",
        "CONTEXT.md": "# Context\n",
        "docs/versioning.md": "# Versioning and deprecation policy\n",
        "docs/ROADMAP.md": "# Roadmap\ncurrent released version (`\(version)`)\n[Issue #629](https://github.com/phynics/axoloty/issues/629)\n",
        "docs/protocol/coaty-core-3.md": "# Profile\n",
        "AGENTS.md": "# Instructions\n## Documentation authority\n## Supported workflow\n## GitHub-centered work\n## Architectural invariants\n## Module ownership\n## Source conventions\n## Wire compatibility\n",
        "docs/architecture-exceptions.yml": exception,
        "docs/module-policy.yml": modulePolicy,
        "Packages/FixtureWire/Sources/Wire.swift": "import AllowedModule\n",
    ]
    let allFiles = files.merging(sources, uniquingKeysWith: { _, override in override })
    for (path, content) in allFiles {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }
    return root
}

/// One portable target that allows exactly one import. Negative tests vary the
/// sources rather than the policy, so each asserts the rule it names.
private let defaultFixtureModulePolicy = """
{"schemaVersion":1,
 "roles":{"portable":"p"},
 "platformClasses":{"portable":"p"},
 "forbiddenEverywhere":[],
 "targets":[{"name":"FixtureWire","role":"portable","platformClass":"portable",
   "path":"Packages/FixtureWire/Sources",
   "allowedImports":["AllowedModule"],
   "forbiddenImports":["Foundation","NIO"]}]}
"""
