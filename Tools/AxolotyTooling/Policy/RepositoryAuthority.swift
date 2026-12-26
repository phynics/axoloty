// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// A repository-authority validation finding.
public struct AxolotyRepositoryAuthorityFinding: Codable, Equatable, Sendable {
    /// The stable validation rule identifier.
    public let rule: String
    /// The repository-relative path associated with the finding, when known.
    public let path: String?
    /// The actionable diagnostic.
    public let message: String

    /// Creates a validation finding.
    public init(rule: String, path: String? = nil, message: String) {
        self.rule = rule
        self.path = path
        self.message = message
    }
}

/// The machine-readable result of repository-authority validation.
public struct AxolotyRepositoryAuthorityReport: Codable, Equatable, Sendable {
    /// The report schema version.
    public let schemaVersion: Int
    /// The checked repository version, when it could be read.
    public let version: String?
    /// `passed` when no findings exist, otherwise `failed`.
    public let status: String
    /// All validation findings in stable rule/path order.
    public let findings: [AxolotyRepositoryAuthorityFinding]

    /// Creates a validation report.
    public init(
        schemaVersion: Int = 1,
        version: String?,
        status: String,
        findings: [AxolotyRepositoryAuthorityFinding]
    ) {
        self.schemaVersion = schemaVersion
        self.version = version
        self.status = status
        self.findings = findings
    }
}

// swiftlint:disable type_body_length
/// Validates the repository's current-version and documentation authority rules.
public struct AxolotyRepositoryAuthorityValidator: Sendable {
    /// The invariant identifier that no exception may waive.
    public static let nonWaivableInvariant = "INV-001"

    private let root: URL
    private let now: Date

    /// Creates a validator rooted at a repository checkout.
    ///
    /// - Parameters:
    ///   - root: The checkout root to inspect.
    ///   - now: The clock used for expiry checks, injectable for deterministic tests.
    public init(root: URL, now: Date = Date()) {
        self.root = root.standardizedFileURL
        self.now = now
    }

    /// Validates the repository without changing any files.
    public func validate() -> AxolotyRepositoryAuthorityReport {
        var findings: [AxolotyRepositoryAuthorityFinding] = []
        let version = readVersion(findings: &findings)
        if let version {
            validateVersionClaims(version, findings: &findings)
        }
        validateDocuments(findings: &findings)
        validateAgents(findings: &findings)
        let invariants = validateArchitecture(findings: &findings)
        validateExceptions(invariants: invariants, findings: &findings)
        validateModulePolicy(findings: &findings)
        findings.sort {
            ($0.path ?? "", $0.rule, $0.message) < ($1.path ?? "", $1.rule, $1.message)
        }
        return AxolotyRepositoryAuthorityReport(
            version: version,
            status: findings.isEmpty ? "passed" : "failed",
            findings: findings
        )
    }

    private func readVersion(findings: inout [AxolotyRepositoryAuthorityFinding]) -> String? {
        let path = "VERSION"
        guard let text = read(path)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            findings.append(.init(rule: "version.present", path: path, message: "VERSION is missing or empty"))
            return nil
        }
        guard isSemver(text) else {
            findings.append(.init(rule: "version.semver", path: path, message: "VERSION must contain a release semantic version such as 0.6.0"))
            return nil
        }
        return text
    }

    private func validateVersionClaims(
        _ version: String,
        findings: inout [AxolotyRepositoryAuthorityFinding]
    ) {
        let semanticVersion = #"([0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?)"#
        let claims: [(String, String, Bool)] = [
            ("README.md", "from: \"" + semanticVersion + "\"", true),
            ("Source/Axoloty.docc/GettingStarted.md", "from: \"" + semanticVersion + "\"", true),
            ("Makefile", "AXOLOTY_CONSUMER_VERSION \\?= " + semanticVersion, false),
            ("Tests/Support/checks/check-axoloty-semver-consumer.sh", "version=.*:-" + semanticVersion + "\\}", false),
            ("Tools/AxolotyTooling/Commands/AxolotyCommandDispatcher.swift", "private static let version = \"" + semanticVersion + "\"", false),
            ("Tools/AxolotyToolingTests/Commands/AxolotyCommandDispatcherTests.swift", "axoloty-tool " + semanticVersion, true),
            ("Tools/AxolotyToolingTests/Commands/AxolotyServeRoutingTests.swift", "(?:ax|axoloty-tool) " + semanticVersion, true),
            ("docs/API.md", "Axoloty " + semanticVersion, true),
            ("docs/SUPPORT_MATRIX.md", "(?:Axoloty )?" + semanticVersion + " (?:support matrix|checkpoint)", true),
            ("docs/ROADMAP.md", "current released version \\(`" + semanticVersion + "`\\)", false),
        ]
        let repositoryDerivedClaims: [String: String] = [
            "Makefile": "AXOLOTY_CONSUMER_VERSION ?= $(shell tr -d '[:space:]' < VERSION)",
            "Tests/Support/checks/check-axoloty-semver-consumer.sh": "version=${AXOLOTY_CONSUMER_VERSION:-}",
            "Tools/AxolotyTooling/Commands/AxolotyCommandDispatcher.swift": "private let version: String",
        ]
        for (path, pattern, allMatches) in claims {
            guard let content = read(path) else {
                findings.append(.init(rule: "version.claim.present", path: path, message: "current-version consumer is missing"))
                continue
            }
            if let derived = repositoryDerivedClaims[path], content.contains(derived) {
                continue
            }
            let values = regexCaptures(pattern, in: content)
            if values.isEmpty {
                findings.append(.init(rule: "version.claim", path: path, message: "no current-version claim matched the authority rule"))
                continue
            }
            if allMatches && values.contains(where: { $0 != version }) {
                findings.append(.init(rule: "version.claim", path: path, message: "every current-version claim must equal VERSION " + version + "; found " + values.joined(separator: ", ")))
            } else if !allMatches && values[0] != version {
                findings.append(.init(rule: "version.claim", path: path, message: "current-version claim " + values[0] + " does not equal VERSION " + version))
            }
        }
    }

    private func validateDocuments(findings: inout [AxolotyRepositoryAuthorityFinding]) {
        let required = [
            "SECURITY.md", "ARCHITECTURE.md", "CONTEXT.md", "docs/ROADMAP.md",
            "docs/versioning.md", "docs/SUPPORT_MATRIX.md",
            "docs/protocol/coaty-core-3.md",
            "docs/architecture-exceptions.yml",
        ]
        for path in required where !fileExists(path) {
            findings.append(.init(rule: "documents.required", path: path, message: "required authority document is missing"))
        }
        for path in markdownPaths() {
            guard let content = read(path) else { continue }
            for target in markdownTargets(in: content) {
                if target.hasPrefix("http://") || target.hasPrefix("https://") || target.hasPrefix("mailto:") {
                    continue
                }
                let pieces = target.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
                let withoutFragment = String(pieces[0]).removingPercentEncoding ?? String(pieces[0])
                let fragment = pieces.count == 2 ? String(pieces[1]) : nil
                let base = root.appendingPathComponent(path).deletingLastPathComponent()
                let resolved = withoutFragment.isEmpty
                    ? root.appendingPathComponent(path)
                    : URL(fileURLWithPath: withoutFragment, relativeTo: base).standardizedFileURL
                guard isWithinRepository(resolved) else {
                    findings.append(.init(rule: "links.scope", path: path, message: "link escapes the repository: " + target))
                    continue
                }
                if !FileManager.default.fileExists(atPath: resolved.path) {
                    findings.append(.init(rule: "links.resolve", path: path, message: "link target does not exist: " + target))
                } else if let fragment, !fragment.isEmpty, resolved.pathExtension.lowercased() == "md",
                          let destination = try? String(contentsOf: resolved, encoding: .utf8),
                          !markdownAnchors(in: destination).contains(fragment.lowercased()) {
                    findings.append(.init(rule: "links.anchor", path: path, message: "link heading does not exist: " + target))
                }
            }
            if path.contains(".docc/") {
                for target in doccArticleTargets(in: content) where !doccArticleNames().contains(target) {
                    findings.append(.init(rule: "links.docc.resolve", path: path, message: "DocC article does not exist: <doc:" + target + ">"))
                }
            }
        }
    }

    private func validateAgents(findings: inout [AxolotyRepositoryAuthorityFinding]) {
        guard let rootAgents = read("AGENTS.md") else {
            findings.append(.init(rule: "agents.root", path: "AGENTS.md", message: "root AGENTS.md is missing"))
            return
        }
        for marker in [
            "## Documentation authority", "## Supported workflow", "## GitHub-centered work",
            "## Architectural invariants", "## Module ownership", "## Source conventions",
            "## Wire compatibility",
        ] {
            if !rootAgents.contains(marker) {
                findings.append(.init(rule: "agents.root", path: "AGENTS.md", message: "root AGENTS.md must contain " + marker))
            }
        }
        if !regexCaptures(#"\b(v?[0-9]+\.[0-9]+(?:\.[0-9]+)?)\b"#, in: rootAgents).isEmpty {
            findings.append(.init(rule: "agents.release-number", path: "AGENTS.md", message: "root AGENTS.md must not contain release numbers"))
        }
        let volatileDetails = [
            "/dev/", "/workspace", "/opt/", "/tmp/", ".cache/", ".swiftpm-cache",
            ".devcontainer", "BUILD_DIR", "SPM_CACHE", "CONTAINER_DEVICES", "image digest",
            "connect-timeout", "timeoutSeconds", "podman run", "docker run",
        ]
        for forbidden in volatileDetails where rootAgents.localizedCaseInsensitiveContains(forbidden) {
            findings.append(.init(rule: "agents.volatile", path: "AGENTS.md", message: "root AGENTS.md contains volatile operational detail: " + forbidden))
        }
    }

    private func validateArchitecture(findings: inout [AxolotyRepositoryAuthorityFinding]) -> Set<String> {
        guard let architecture = read("ARCHITECTURE.md") else { return [] }
        // Only declaration bullets establish invariant identifiers. References
        // in explanatory prose must not be mistaken for duplicate declarations.
        let ids = regexCaptures(#"^- `?(INV-[0-9]+)`?"#, in: architecture)
        let unique = Set(ids)
        if ids.count != unique.count {
            findings.append(.init(rule: "architecture.invariants", path: "ARCHITECTURE.md", message: "architecture invariant identifiers must be unique"))
        }
        if !ids.contains(Self.nonWaivableInvariant) || !architecture.contains("non-waivable") {
            findings.append(.init(rule: "architecture.invariants", path: "ARCHITECTURE.md", message: "INV-001 must be declared and marked non-waivable"))
        }
        return unique
    }

    /// Checks every target's imports against the declared module policy.
    ///
    /// The dependency direction in `ARCHITECTURE.md` is prose, and the
    /// forbidden-import lists it implies were previously duplicated across
    /// separate gate scripts. This reads one declaration instead, so a new
    /// target or a new forbidden import is a data change rather than a script
    /// change.
    private func validateModulePolicy(findings: inout [AxolotyRepositoryAuthorityFinding]) {
        let path = "docs/module-policy.yml"
        guard let data = readData(path) else {
            findings.append(.init(rule: "modules.read", path: path, message: "module policy is missing or unreadable"))
            return
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            findings.append(.init(rule: "modules.schema", path: path, message: "module policy must be JSON-compatible YAML"))
            return
        }
        guard object["schemaVersion"] as? Int == 1, let rawTargets = object["targets"] as? [Any] else {
            findings.append(.init(rule: "modules.schema", path: path, message: "module policy requires schemaVersion 1 and a targets array"))
            return
        }
        let roles = Set((object["roles"] as? [String: Any])?.keys.map { $0 } ?? [])
        let platformClasses = Set((object["platformClasses"] as? [String: Any])?.keys.map { $0 } ?? [])
        let forbiddenEverywhere = Set((object["forbiddenEverywhere"] as? [Any])?.compactMap { nonEmptyString($0) } ?? [])
        var names = Set<String>()
        var policyPaths: [String: String] = [:]
        var platformClassByName: [String: String] = [:]
        var allowedImportsByName: [String: Set<String>] = [:]
        var portableInterfaceNames = Set<String>()
        let exemptions = moduleTargetExemptions(object["targetExemptions"], path: path, findings: &findings)

        for (index, rawTarget) in rawTargets.enumerated() {
            let prefix = "targets[" + String(index) + "]"
            guard let target = rawTarget as? [String: Any] else {
                findings.append(.init(rule: "modules.schema", path: path, message: prefix + " must be an object"))
                continue
            }
            for key in ["name", "role", "platformClass", "path", "allowedImports", "forbiddenImports"] where target[key] == nil {
                findings.append(.init(rule: "modules.required", path: path, message: prefix + " is missing " + key))
            }
            guard let name = nonEmptyString(target["name"]), let relativePath = nonEmptyString(target["path"]) else {
                continue
            }
            if !names.insert(name).inserted {
                findings.append(.init(rule: "modules.duplicate", path: path, message: "duplicate target " + name))
            }
            policyPaths[name] = relativePath
            if let role = nonEmptyString(target["role"]), !roles.isEmpty, !roles.contains(role) {
                findings.append(.init(rule: "modules.role", path: path, message: name + " declares unknown role " + role))
            }
            if let platformClass = nonEmptyString(target["platformClass"]) {
                platformClassByName[name] = platformClass
                if !platformClasses.isEmpty, !platformClasses.contains(platformClass) {
                    findings.append(.init(rule: "modules.platform", path: path, message: name + " declares unknown platform class " + platformClass))
                }
            }
            if (target["portableInterface"] as? Bool) == true {
                portableInterfaceNames.insert(name)
            }

            let allowed = Set((target["allowedImports"] as? [Any])?.compactMap { nonEmptyString($0) } ?? [])
            allowedImportsByName[name] = allowed
            let forbidden = Set((target["forbiddenImports"] as? [Any])?.compactMap { nonEmptyString($0) } ?? [])
                .union(forbiddenEverywhere)
            for overlap in allowed.intersection(forbidden).sorted() {
                findings.append(.init(rule: "modules.contradiction", path: path, message: name + " both allows and forbids " + overlap))
            }

            let directory = root.appendingPathComponent(relativePath)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                findings.append(.init(rule: "modules.path", path: relativePath, message: name + " declares a path that is not a directory"))
                continue
            }
            var importedAnywhere = Set<String>()
            for source in swiftSources(under: directory).sorted(by: { $0.path < $1.path }) {
                let sourcePath = relativePath + "/" + source.lastPathComponent
                for module in importedModules(in: source).sorted() {
                    importedAnywhere.insert(module)
                    if forbidden.contains(module) {
                        findings.append(.init(rule: "modules.forbidden", path: sourcePath, message: name + " must not import " + module))
                    } else if !allowed.contains(module) {
                        findings.append(.init(rule: "modules.undeclared", path: sourcePath, message: name + " imports undeclared module " + module))
                    }
                }
            }
            // An allowed import that no source actually uses is the same class of
            // boundary drift as an undeclared one: it grants access nothing needs,
            // so a real dependency could hide behind it invisibly.
            for module in allowed.subtracting(importedAnywhere).sorted() {
                findings.append(.init(rule: "modules.unused", path: relativePath, message: name + " allows " + module + " but no source imports it"))
            }
        }
        validatePortableHostImports(
            path: path,
            platformClassByName: platformClassByName,
            allowedImportsByName: allowedImportsByName,
            portableInterfaceNames: portableInterfaceNames,
            findings: &findings
        )
        validateManifestTargetCoverage(
            policyNames: names,
            policyPaths: policyPaths,
            exemptions: exemptions,
            findings: &findings
        )
    }

    /// Rejects a portable target that reaches a host-only target through an
    /// allowed import.
    ///
    /// The platform class says a target compiles for host and Embedded Swift.
    /// A portable target that imports a host target contradicts that claim,
    /// because the imported implementation is host-only. The one sanctioned
    /// exception is a host target that declares `portableInterface`: its public
    /// ABI is portable even though its implementation is host-only. This keeps
    /// the `AxolotyZenohCore` adapter/portable classification honest instead of
    /// allowing it to drift silently.
    private func validatePortableHostImports(
        path: String,
        platformClassByName: [String: String],
        allowedImportsByName: [String: Set<String>],
        portableInterfaceNames: Set<String>,
        findings: inout [AxolotyRepositoryAuthorityFinding]
    ) {
        for name in platformClassByName.keys.sorted() where platformClassByName[name] == "portable" {
            for imported in (allowedImportsByName[name] ?? []).sorted() {
                guard let importedClass = platformClassByName[imported] else { continue }
                guard importedClass != "portable", !portableInterfaceNames.contains(imported) else { continue }
                findings.append(.init(
                    rule: "modules.platform.import",
                    path: path,
                    message: name + " is portable but imports " + imported + " (" + importedClass + ") with no portableInterface declaration"
                ))
            }
        }
    }

    /// Reads explicit non-module exceptions for targets in the two manifests
    /// governed by ADR 0007. Every exception is tied to one manifest and must
    /// remain live; system-library targets are included when a policy entry is
    /// appropriate, rather than being silently skipped by target type.
    private func moduleTargetExemptions(
        _ rawExemptions: Any?,
        path: String,
        findings: inout [AxolotyRepositoryAuthorityFinding]
    ) -> Set<String> {
        guard let rawExemptions else { return [] }
        guard let entries = rawExemptions as? [Any] else {
            findings.append(.init(rule: "modules.exemptions.schema", path: path, message: "targetExemptions must be an array"))
            return []
        }
        var exemptions = Set<String>()
        for (index, rawEntry) in entries.enumerated() {
            let prefix = "targetExemptions[" + String(index) + "]"
            guard let entry = rawEntry as? [String: Any],
                  let manifest = nonEmptyString(entry["manifest"]),
                  let name = nonEmptyString(entry["name"]),
                  nonEmptyString(entry["reason"]) != nil,
                  ["Package.swift", "Packages/AxolotyZenoh/Package.swift"].contains(manifest) else {
                findings.append(.init(rule: "modules.exemptions.schema", path: path, message: prefix + " requires a supported manifest, target name, and reason"))
                continue
            }
            let key = manifest + "::" + name
            if !exemptions.insert(key).inserted {
                findings.append(.init(rule: "modules.exemptions.duplicate", path: path, message: "duplicate target exemption " + key))
            }
        }
        return exemptions
    }

    /// Compares module-policy declarations with the root and Zenoh SwiftPM
    /// target inventories. Target names are read from literal `name:` arguments
    /// in the target declarations, so validation does not resolve dependencies,
    /// invoke a build, or require Zenoh's native package to be installed.
    private func validateManifestTargetCoverage(
        policyNames: Set<String>,
        policyPaths: [String: String],
        exemptions: Set<String>,
        findings: inout [AxolotyRepositoryAuthorityFinding]
    ) {
        let manifests = ["Package.swift", "Packages/AxolotyZenoh/Package.swift"]
        let targetPattern = #"\.(?:target|testTarget|executableTarget|systemLibrary|macro)\s*\(\s*name\s*:\s*"([^"]+)""#
        var inventory = Set<String>()

        for manifest in manifests {
            guard let source = read(manifest) else {
                findings.append(.init(rule: "modules.manifest", path: manifest, message: "SwiftPM manifest is missing or unreadable"))
                continue
            }
            let uncommentedSource = removingSwiftComments(from: source)
            for name in regexCaptures(targetPattern, in: uncommentedSource) {
                let key = manifest + "::" + name
                inventory.insert(key)
                let policyMatchesManifest = policyNames.contains(name)
                    && (manifest == "Package.swift" || policyPaths[name]?.hasPrefix("Packages/AxolotyZenoh/") == true)
                guard !policyMatchesManifest, !exemptions.contains(key) else { continue }
                findings.append(.init(
                    rule: "modules.target.uncovered",
                    path: manifest,
                    message: "SwiftPM target " + name + " has no module-policy entry or explicit targetExemptions entry"
                ))
            }
        }

        for (name, path) in policyPaths where path.hasPrefix("Packages/AxolotyZenoh/") {
            if !inventory.contains("Package.swift::" + name),
               !inventory.contains("Packages/AxolotyZenoh/Package.swift::" + name) {
                findings.append(.init(
                    rule: "modules.target.stale",
                    path: path,
                    message: "module-policy target " + name + " is not declared by the root or Zenoh manifest"
                ))
            }
        }

        for key in exemptions.subtracting(inventory).sorted() {
            findings.append(.init(
                rule: "modules.exemptions.stale",
                path: "docs/module-policy.yml",
                message: "target exemption does not match a target in its manifest: " + key
            ))
        }
    }

    /// Removes Swift line and nested block comments while preserving string
    /// contents, so commented-out target examples do not enter the inventory.
    private func removingSwiftComments(from source: String) -> String {
        let characters = Array(source)
        var output = ""
        var index = 0
        var blockDepth = 0
        var inString = false
        var escaped = false

        while index < characters.count {
            let character = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : "\0"
            if blockDepth > 0 {
                if character == "/", next == "*" {
                    blockDepth += 1
                    index += 2
                } else if character == "*", next == "/" {
                    blockDepth -= 1
                    index += 2
                } else {
                    if character == "\n" { output.append("\n") }
                    index += 1
                }
            } else if inString {
                output.append(character)
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
                index += 1
            } else if character == "/", next == "/" {
                while index < characters.count, characters[index] != "\n" { index += 1 }
            } else if character == "/", next == "*" {
                blockDepth = 1
                index += 2
            } else {
                output.append(character)
                if character == "\"" { inString = true }
                index += 1
            }
        }
        return output
    }

    /// Every Swift source under a target directory, recursively.
    private func swiftSources(under directory: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }

    /// The module names one source imports.
    ///
    /// An import may carry any number of leading attributes, may have an access
    /// level, and may name a declaration rather than a module. This repository
    /// has `@preconcurrency import MQTTNIO`,
    /// `@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol`, and
    /// `internal import AxolotyZenohCore`, so an import line does not always
    /// start with `import`.
    private func importedModules(in source: URL) -> Set<String> {
        guard let text = try? String(contentsOf: source, encoding: .utf8) else { return [] }
        var modules = Set<String>()
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            while let cut = importModifierEnd(of: line) {
                line = String(line[cut...]).trimmingCharacters(in: .whitespaces)
            }
            guard line.hasPrefix("import ") else { continue }
            var remainder = String(line.dropFirst("import ".count)).trimmingCharacters(in: .whitespaces)
            for kind in ["typealias ", "struct ", "class ", "enum ", "protocol ", "func ", "var ", "let "] where remainder.hasPrefix(kind) {
                remainder = String(remainder.dropFirst(kind.count))
                break
            }
            let module = remainder.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
            if !module.isEmpty { modules.insert(String(module)) }
        }
        return modules
    }

    /// The index just past one leading attribute or access level, or `nil` when
    /// the line starts with neither.
    private func importModifierEnd(of line: String) -> String.Index? {
        if line.hasPrefix("@") { return attributeEnd(of: line) }
        for level in ["public ", "package ", "internal ", "fileprivate ", "private "] where line.hasPrefix(level) {
            return line.index(line.startIndex, offsetBy: level.count)
        }
        return nil
    }

    /// The index just past one leading attribute, including any argument list.
    private func attributeEnd(of line: String) -> String.Index? {
        var index = line.index(after: line.startIndex)
        while index < line.endIndex, line[index].isLetter || line[index].isNumber || line[index] == "_" {
            index = line.index(after: index)
        }
        guard index < line.endIndex else { return nil }
        if line[index] == "(" {
            var depth = 0
            while index < line.endIndex {
                if line[index] == "(" { depth += 1 }
                if line[index] == ")" {
                    depth -= 1
                    if depth == 0 { return line.index(after: index) }
                }
                index = line.index(after: index)
            }
            return nil
        }
        return index
    }

    private func validateExceptions(
        invariants: Set<String>,
        findings: inout [AxolotyRepositoryAuthorityFinding]
    ) {
        let path = "docs/architecture-exceptions.yml"
        guard let data = readData(path) else {
            findings.append(.init(rule: "exceptions.read", path: path, message: "exception ledger is missing or unreadable"))
            return
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            findings.append(.init(rule: "exceptions.schema", path: path, message: "ledger must be JSON-compatible YAML"))
            return
        }
        guard object["schemaVersion"] as? Int == 1, let rawEntries = object["exceptions"] as? [Any] else {
            findings.append(.init(rule: "exceptions.schema", path: path, message: "ledger requires schemaVersion 1 and an exceptions array"))
            return
        }
        var ids = Set<String>()
        for (index, rawEntry) in rawEntries.enumerated() {
            let prefix = "exceptions[" + String(index) + "]"
            guard let entry = rawEntry as? [String: Any] else {
                findings.append(.init(rule: "exceptions.schema", path: path, message: prefix + " must be an object"))
                continue
            }
            let required = ["id", "invariant", "paths", "reason", "ownerIssue", "owner", "compensatingTests", "introducedDate", "expiry", "removalCondition"]
            for key in required where entry[key] == nil {
                findings.append(.init(rule: "exceptions.required", path: path, message: prefix + " is missing " + key))
            }
            guard let id = nonEmptyString(entry["id"]) else {
                findings.append(.init(rule: "exceptions.value", path: path, message: prefix + ".id must be a non-empty string"))
                continue
            }
            if !ids.insert(id).inserted {
                findings.append(.init(rule: "exceptions.unique", path: path, message: "duplicate exception id " + id))
            }
            if let invariant = nonEmptyString(entry["invariant"]), invariant == Self.nonWaivableInvariant {
                findings.append(.init(rule: "exceptions.non-waivable", path: path, message: id + " attempts to waive " + Self.nonWaivableInvariant + ", which is non-waivable"))
            } else if let invariant = nonEmptyString(entry["invariant"]), !invariants.contains(invariant) {
                findings.append(.init(rule: "exceptions.invariant", path: path, message: id + " names unknown invariant " + invariant))
            } else if nonEmptyString(entry["invariant"]) == nil {
                findings.append(.init(rule: "exceptions.value", path: path, message: id + ".invariant must be a non-empty string"))
            }
            if let paths = entry["paths"] as? [String] {
                if paths.isEmpty || paths.contains(where: { !isExactExistingRepositoryFile($0) }) {
                    findings.append(.init(rule: "exceptions.paths", path: path, message: id + " must name non-empty exact repository file paths without globs or parent traversal"))
                }
            } else {
                findings.append(.init(rule: "exceptions.paths", path: path, message: id + ".paths must be an array of exact repository paths"))
            }
            if let tests = entry["compensatingTests"] as? [String],
               !tests.isEmpty, tests.allSatisfy({ isCompensatingTestReference($0) }) {
                // Validated above; an optional fragment names a test within the file.
            } else {
                findings.append(.init(rule: "exceptions.tests", path: path, message: id + " must name existing compensating-test paths"))
            }
            for key in ["reason", "owner", "removalCondition"] where nonEmptyString(entry[key]) == nil {
                findings.append(.init(rule: "exceptions.value", path: path, message: id + "." + key + " must be a non-empty string"))
            }
            guard let ownerIssue = nonEmptyString(entry["ownerIssue"]), knownOwnerIssues().contains(ownerIssue) else {
                findings.append(.init(rule: "exceptions.issue", path: path, message: id + ".ownerIssue must identify an issue linked from current repository documentation"))
                validateIntroducedDate(entry["introducedDate"], id: id, path: path, findings: &findings)
                validateExpiry(entry["expiry"], id: id, path: path, findings: &findings)
                continue
            }
            validateIntroducedDate(entry["introducedDate"], id: id, path: path, findings: &findings)
            validateExpiry(entry["expiry"], id: id, path: path, findings: &findings)
        }
    }

    private func validateIntroducedDate(_ raw: Any?, id: String, path: String, findings: inout [AxolotyRepositoryAuthorityFinding]) {
        guard let value = nonEmptyString(raw), let date = repositoryDate(value) else {
            findings.append(.init(rule: "exceptions.introduced-date", path: path, message: id + " requires introducedDate in YYYY-MM-DD form"))
            return
        }
        if date > now {
            findings.append(.init(rule: "exceptions.introduced-date", path: path, message: id + " has a future introducedDate"))
        }
    }

    private func validateExpiry(
        _ raw: Any?,
        id: String,
        path: String,
        findings: inout [AxolotyRepositoryAuthorityFinding]
    ) {
        guard let expiry = raw as? [String: Any], let kind = expiry["kind"] as? String, let value = expiry["value"] as? String else {
            findings.append(.init(rule: "exceptions.expiry", path: path, message: id + " requires expiry {kind: date|release, value: ...}"))
            return
        }
        if kind == "date" {
            guard let date = repositoryDate(value) else {
                findings.append(.init(rule: "exceptions.expiry", path: path, message: id + " has an invalid YYYY-MM-DD expiry date"))
                return
            }
            if date < now {
                findings.append(.init(rule: "exceptions.expired", path: path, message: id + " is expired"))
            }
        } else if kind == "release" {
            let currentVersion = read("VERSION")?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isSemver(value), let current = currentVersion.flatMap(Semver.init) else {
                findings.append(.init(rule: "exceptions.expiry", path: path, message: id + " has an invalid release expiry"))
                return
            }
            if let expiryVersion = Semver(value), expiryVersion < current {
                findings.append(.init(rule: "exceptions.expired", path: path, message: id + " expired before current VERSION " + current.description))
            }
        } else {
            findings.append(.init(rule: "exceptions.expiry", path: path, message: id + " has unsupported expiry kind " + kind))
        }
    }

    private func read(_ path: String) -> String? {
        guard let data = readData(path) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func readData(_ path: String) -> Data? {
        try? Data(contentsOf: root.appendingPathComponent(path))
    }

    private func fileExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path)
    }

    private func nonEmptyString(_ raw: Any?) -> String? {
        guard let value = raw as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    private func isExactExistingRepositoryFile(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~"),
              !path.contains("*"), !path.contains("?"), !path.contains("["), !path.contains("\\") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return false }
        let resolved = root.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        return isWithinRepository(resolved) &&
            FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory) &&
            !isDirectory.boolValue
    }

    private func isCompensatingTestReference(_ reference: String) -> Bool {
        let pieces = reference.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(pieces[0])
        guard isExactExistingRepositoryFile(path) else { return false }
        let components = path.split(separator: "/").map(String.init)
        let isTestLocation = components.first == "Tests" || components.contains("Tests")
        let allowedExtensions = Set(["swift", "sh", "mjs", "js"])
        return isTestLocation && allowedExtensions.contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }

    private func knownOwnerIssues() -> Set<String> {
        let pattern = #"https://github\.com/phynics/axoloty/issues/([1-9][0-9]*)"#
        let planningDocuments = markdownPaths().filter {
            $0 == "ARCHITECTURE.md" || $0 == "docs/ROADMAP.md" || $0.hasPrefix("docs/adr/")
        }
        return Set(planningDocuments.flatMap { path in
            read(path).map { regexCaptures(pattern, in: $0).map { "#" + $0 } } ?? []
        })
    }

    private func isWithinRepository(_ url: URL) -> Bool {
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        return resolved == resolvedRoot || resolved.hasPrefix(resolvedRoot + "/")
    }

    private func repositoryDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        return formatter.date(from: value)
    }

    private func markdownPaths() -> [String] {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        let generatedDirectories: Set<String> = [
            ".build", ".git", ".swiftpm-cache", ".testing", ".worktree", "build", "node_modules"
        ]
        var paths: [String] = []
        for case let url as URL in enumerator {
            if generatedDirectories.contains(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
            let components = relative.split(separator: "/").map(String.init)
            guard url.pathExtension.lowercased() == "md",
                  !components.contains(where: generatedDirectories.contains),
                  !relative.hasPrefix("docs/releases/"),
                  !relative.hasPrefix("docs/migration/") else { continue }
            paths.append(relative)
        }
        return paths.sorted()
    }

    private func markdownTargets(in content: String) -> [String] {
        let pattern = #"\[[^\]]*\]\((?:<([^>]+)>|([^ )]+))(?: [^)]*)?\)"#
        let matches = regexMatchGroups(pattern, in: content)
        return matches.compactMap { groups in groups.dropFirst().compactMap { $0 }.first }
    }

    private func markdownAnchors(in content: String) -> Set<String> {
        let headings = regexCaptures(#"^#{1,6}\s+(.+?)\s*#*$"#, in: content)
        return Set(headings.map { heading in
            heading.lowercased()
                .replacingOccurrences(of: #"[`*_~]"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"[^a-z0-9 -]"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: " ", with: "-")
                .replacingOccurrences(of: #"-+"#, with: "-", options: .regularExpression)
        })
    }

    private func doccArticleTargets(in content: String) -> [String] {
        regexCaptures(#"<doc:([^>]+)>"#, in: content)
    }

    private func doccArticleNames() -> Set<String> {
        Set(markdownPaths().filter { $0.contains(".docc/") }.flatMap { path in
            let stem = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            return [stem, stem + "-article"]
        })
    }

    private func regexCaptures(_ pattern: String, in content: String) -> [String] {
        regexMatchGroups(pattern, in: content).compactMap { $0.dropFirst().first(where: { $0 != nil }) ?? nil }
    }

    private func regexMatchGroups(_ pattern: String, in content: String) -> [[String?]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else { return [] }
        let range = NSRange(content.startIndex..<content.endIndex, in: content)
        return regex.matches(in: content, range: range).map { match in
            (0..<match.numberOfRanges).map { index in
                let capture = match.range(at: index)
                guard capture.location != NSNotFound, let swiftRange = Range(capture, in: content) else { return nil }
                return String(content[swiftRange])
            }
        }
    }

    private func isSemver(_ value: String) -> Bool { Semver(value) != nil }
}
// swiftlint:enable type_body_length

private struct Semver: Comparable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int
    let prerelease: [String]
    let original: String

    init?(_ value: String) {
        let pattern = #"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-((?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..<value.endIndex, in: value)),
              match.range == NSRange(value.startIndex..<value.endIndex, in: value),
              let majorRange = Range(match.range(at: 1), in: value),
              let minorRange = Range(match.range(at: 2), in: value),
              let patchRange = Range(match.range(at: 3), in: value),
              let major = Int(value[majorRange]), let minor = Int(value[minorRange]), let patch = Int(value[patchRange]) else { return nil }
        self.major = major
        self.minor = minor
        self.patch = patch
        if match.range(at: 4).location == NSNotFound {
            prerelease = []
        } else if let prereleaseRange = Range(match.range(at: 4), in: value) {
            prerelease = value[prereleaseRange].split(separator: ".").map(String.init)
        } else {
            return nil
        }
        original = value
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        let lhsCore = (lhs.major, lhs.minor, lhs.patch)
        let rhsCore = (rhs.major, rhs.minor, rhs.patch)
        if lhsCore != rhsCore { return lhsCore < rhsCore }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }
        for (left, right) in zip(lhs.prerelease, rhs.prerelease) where left != right {
            if let leftNumber = Int(left), let rightNumber = Int(right) { return leftNumber < rightNumber }
            if Int(left) != nil { return true }
            if Int(right) != nil { return false }
            return left < right
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.major == rhs.major && lhs.minor == rhs.minor && lhs.patch == rhs.patch && lhs.prerelease == rhs.prerelease
    }

    var description: String { original }
}
