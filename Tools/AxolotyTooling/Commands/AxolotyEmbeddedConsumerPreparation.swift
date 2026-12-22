// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The stable preparation manifest consumed by an external Embedded Swift
/// firmware checkout.
struct AxolotyEmbeddedConsumerPreparationReport: Codable, Equatable, Sendable {
    struct Core: Codable, Equatable, Sendable {
        let sourceDir: String
        let sha: String
        let dirty: Bool
    }

    struct Swift: Codable, Equatable, Sendable {
        let toolsVersion: String
        let languageMode: Int
        let compilerFlags: [String]
    }

    struct PortablePackage: Codable, Equatable, Sendable {
        let name: String
        let sourcePath: String
    }

    struct JSONCore: Codable, Equatable, Sendable {
        let revision: String
        let sourceDir: String
    }

    struct StaticRuntimeMacro: Codable, Equatable, Sendable {
        let executable: String
        let pluginModule: String
        let scratchDir: String
    }

    struct ZenohCore: Codable, Equatable, Sendable {
        let module: String
        let sourceDir: String
        let facadeModule: String
        let facadeHeader: String
        let facadeHeaderSHA256: String
        let moduleMap: String
    }

    let schemaVersion: Int
    let status: String
    let contractSHA256: String
    /// Contract wire profiles selected for this consumer preparation.
    let selectedWireProfiles: [String]
    let core: Core
    let swift: Swift
    let portablePackages: [PortablePackage]
    /// The resolved `_JSONCore` checkout.
    ///
    /// Present when the selected wire profiles include one that sets
    /// `requiresJSONCore`. A CBOR-only selection omits this field, so the
    /// report remains schema version 1.
    let jsonCore: JSONCore?
    let staticRuntimeMacro: StaticRuntimeMacro
    let zenohCore: ZenohCore
}

/// Implements `embedded consumer prepare` without knowing about firmware,
/// ESP-IDF, devices, or the repository's test-support scripts.
struct AxolotyEmbeddedConsumerPreparation: Sendable {
    private let environment: [String: String]
    private let commandRunner: any AxolotyCheckCommandRunning

    init(environment: [String: String], commandRunner: any AxolotyCheckCommandRunning) {
        self.environment = environment
        self.commandRunner = commandRunner
    }

    // swiftlint:disable function_body_length
    func run(arguments: [String]) -> AxolotyCommandResult {
        if arguments == ["--help"] || arguments == ["-h"] {
            return AxolotyCommandResult(
                standardOutput: "Usage: axoloty-tool embedded consumer prepare --scratch <absolute-path> --output <absolute-path> [--profile <wire-profile-id>]\n"
            )
        }
        guard let paths = parse(arguments) else {
            return AxolotyCommandResult(
                standardError: "error: usage: axoloty-tool embedded consumer prepare --scratch <absolute-path> --output <absolute-path> [--profile <wire-profile-id>]\n",
                exitCode: 64
            )
        }
        guard let source = environment["AXOLOTY_SOURCE_DIR"], !source.isEmpty,
              let coreURL = canonicalExistingDirectory(source) else {
            return failure("AXOLOTY_SOURCE_DIR must be an existing canonical Git checkout", code: 64)
        }
        guard let scratchURL = canonicalPotentialPath(paths.scratch),
              let outputURL = canonicalPotentialPath(paths.output),
              paths.scratch.hasPrefix("/"), paths.output.hasPrefix("/") else {
            return failure("scratch and output paths must be absolute", code: 64)
        }
        if FileManager.default.fileExists(atPath: outputURL.path) {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: outputURL.path, isDirectory: &isDirectory), isDirectory.boolValue {
                return failure("output must name a report file, not a directory", code: 64)
            }
        }
        guard isOutside(path: scratchURL, root: coreURL), isOutside(path: outputURL, root: coreURL) else {
            return failure("scratch and output paths must be outside AXOLOTY_SOURCE_DIR", code: 64)
        }
        guard let outputParent = existingParent(of: outputURL),
              let scratchParent = existingParent(of: scratchURL),
              isOutside(path: outputParent, root: coreURL),
              isOutside(path: scratchParent, root: coreURL) else {
            return failure("scratch and output parent directories must exist and remain outside AXOLOTY_SOURCE_DIR", code: 64)
        }
        guard executableAvailable("git") && executableAvailable("swift") else {
            return failure("swift and git are required", code: 69)
        }

        let contractURL = coreURL.appendingPathComponent(AxolotyEmbeddedConsumerContractValidator.defaultContractPath)
        guard let contractData = try? Data(contentsOf: contractURL) else {
            return failure("embedded consumer contract is missing or unreadable", code: 1)
        }
        let findings = AxolotyEmbeddedConsumerContractValidator(root: coreURL).validate()
        guard findings.isEmpty else {
            let detail = findings.map { finding in
                "\(finding.rule): \(finding.message)"
            }.joined(separator: "; ")
            return failure("embedded consumer contract failed validation: \(detail)", code: 1)
        }
        guard let contract = parseContract(contractData, selecting: paths.profile) else {
            if let profile = paths.profile {
                return failure("wire profile is not declared in the embedded consumer contract: \(profile)", code: 64)
            }
            return failure("embedded consumer contract has an unsupported shape", code: 1)
        }

        let gitRoot = runGit(["-C", coreURL.path, "rev-parse", "--show-toplevel"])
        guard gitRoot.exitCode == 0 else {
            // A failed git invocation is an environment problem, not a claim
            // about the selected checkout. Report what actually happened.
            return failure(
                "could not resolve the Core checkout root: \(bounded(gitRoot.standardError + gitRoot.standardOutput))",
                code: 1
            )
        }
        guard let resolvedGitRoot = canonicalExistingDirectory(gitRoot.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)),
              resolvedGitRoot == coreURL else {
            return failure("AXOLOTY_SOURCE_DIR must be the canonical Git checkout root", code: 64)
        }
        let shaResult = runGit(["-C", coreURL.path, "rev-parse", "--verify", "HEAD^{commit}"])
        guard shaResult.exitCode == 0 else {
            return failure("could not determine the Core commit", code: 1)
        }
        let sha = shaResult.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sha.count == 40, sha.allSatisfy({ $0.isHexDigit }) else {
            return failure("Core commit is not a 40-character SHA", code: 1)
        }
        let statusResult = runGit(["-C", coreURL.path, "status", "--porcelain", "--untracked-files=normal"])
        guard statusResult.exitCode == 0 else {
            return failure("could not determine Core dirty state", code: 1)
        }
        let dirty = !statusResult.standardOutput.isEmpty

        guard let zenohSourceDir = canonicalExistingDirectory(
            coreURL.appendingPathComponent(contract.zenohCore.sourcePath).path
        ), isWithin(path: zenohSourceDir, root: coreURL),
              let facadeHeader = canonicalExistingRegularFile(
                coreURL.appendingPathComponent(contract.zenohCore.facadeHeaderPath).path
              ), isWithin(path: facadeHeader, root: coreURL),
              let facadeHeaderData = try? Data(contentsOf: facadeHeader) else {
            return failure("Zenoh Core source or façade header is missing from the Core checkout", code: 1)
        }
        let facadeHeaderSHA256 = AxolotySHA256().hash(facadeHeaderData)

        do {
            try FileManager.default.createDirectory(at: scratchURL, withIntermediateDirectories: true)
        } catch {
            return failure("could not create caller-owned scratch directory: \(error.localizedDescription)", code: 1)
        }
        let lockPath = scratchURL.appendingPathComponent(".axoloty-consumer.lock")
        let lockDescriptor = open(lockPath.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard lockDescriptor >= 0, flock(lockDescriptor, LOCK_EX) == 0 else {
            if lockDescriptor >= 0 { close(lockDescriptor) }
            return failure("could not acquire preparation scratch lock", code: 1)
        }
        defer {
            _ = flock(lockDescriptor, LOCK_UN)
            close(lockDescriptor)
        }
        let facadeModuleDirectory = scratchURL.appendingPathComponent(
            contract.zenohCore.facadeModule,
            isDirectory: true
        )
        do {
            try FileManager.default.createDirectory(at: facadeModuleDirectory, withIntermediateDirectories: true)
        } catch {
            return failure(
                "could not create Zenoh façade module-map directory in caller-owned scratch: \(error.localizedDescription)",
                code: 1
            )
        }
        guard let canonicalFacadeModuleDirectory = canonicalExistingDirectory(facadeModuleDirectory.path),
              isWithin(path: canonicalFacadeModuleDirectory, root: scratchURL) else {
            return failure("Zenoh façade module-map directory must remain inside caller-owned scratch", code: 1)
        }
        let moduleMapURL = canonicalFacadeModuleDirectory.appendingPathComponent("module.modulemap")
        let moduleMap = Self.moduleMapContents(
            module: contract.zenohCore.facadeModule,
            headerPath: facadeHeader.path
        )
        do {
            try atomicReplace(Data(moduleMap.utf8), to: moduleMapURL)
        } catch {
            return failure(
                "could not write Zenoh façade module map in caller-owned scratch: \(error.localizedDescription)",
                code: 1
            )
        }
        guard let canonicalModuleMap = canonicalExistingRegularFile(moduleMapURL.path),
              isWithin(path: canonicalModuleMap, root: scratchURL) else {
            return failure("Zenoh façade module map must remain inside caller-owned scratch", code: 1)
        }
        let packagePath = coreURL.appendingPathComponent("Packages/AxolotyStaticRuntime").path
        let buildArguments = [
            "build", "--package-path", packagePath, "--scratch-path", scratchURL.path,
            "--disable-automatic-resolution", "--configuration", "debug",
            "--target", "AxolotyStaticRuntime",
        ]
        let build = commandRunner.run(AxolotyCommandPlan(
            executable: "swift",
            arguments: buildArguments,
            executionContext: .project,
            timeoutSeconds: 3_600
        ))
        guard build.exitCode == 0 else {
            return failure("failed to build AxolotyStaticRuntime macro: \(bounded(build.standardError + build.standardOutput))", code: 1)
        }
        let binArguments = [
            "build", "--package-path", packagePath, "--scratch-path", scratchURL.path,
            "--disable-automatic-resolution", "--configuration", "debug", "--show-bin-path",
        ]
        let bin = commandRunner.run(AxolotyCommandPlan(
            executable: "swift",
            arguments: binArguments,
            executionContext: .project,
            timeoutSeconds: 600
        ))
        guard bin.exitCode == 0 else {
            return failure("could not locate the static-runtime macro output: \(bounded(bin.standardError + bin.standardOutput))", code: 1)
        }
        let binOutput = bin.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        let binLines = binOutput.split(whereSeparator: { character in character == "\n" || character == "\r" })
        let binPath = binLines.last.map(String.init) ?? ""
        // SwiftPM's native build system names a macro executable
        // "<target>-tool". Swift Build, SwiftPM's default from Swift 6.4,
        // emits the bare target name. Accept either, preferring
        // the contract spelling, and report whichever resolved.
        let binURL = URL(fileURLWithPath: binPath)
        let resolvedMacro = Self.macroExecutableNames(for: contract.macroExecutable).lazy.compactMap { name in
            canonicalExistingFile(binURL.appendingPathComponent(name).path)
        }.first
        guard let macro = resolvedMacro, isOutside(path: macro, root: coreURL), isWithin(path: macro, root: scratchURL) else {
            return failure("static-runtime macro executable must be inside caller-owned scratch", code: 1)
        }
        let jsonURL = scratchURL.appendingPathComponent("checkouts/swift-json/Sources/_JSONCore")
        // A CBOR-only contract needs no JSON parser. Skip the checkout and
        // lock agreement entirely and omit `jsonCore` from the report, so
        // preparation succeeds without `_JSONCore`.
        var resolvedJSONCore: AxolotyEmbeddedConsumerPreparationReport.JSONCore?
        if let jsonRevision = contract.jsonRevision {
            guard let jsonCore = canonicalExistingDirectory(jsonURL.path), isWithin(path: jsonCore, root: scratchURL) else {
                return failure("resolved swift-json _JSONCore source is missing under scratch", code: 1)
            }
            let jsonCheckout = scratchURL.appendingPathComponent("checkouts/swift-json")
            let jsonSHAResult = runGit(["-C", jsonCheckout.path, "rev-parse", "--verify", "HEAD^{commit}"])
            let jsonSHA = jsonSHAResult.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            guard jsonSHAResult.exitCode == 0, jsonSHA == jsonRevision,
                  let lockRevision = lockedRevision(coreURL: coreURL), lockRevision == jsonRevision else {
                return failure("resolved swift-json revision does not match the embedded consumer contract", code: 1)
            }
            resolvedJSONCore = .init(revision: jsonRevision, sourceDir: jsonCore.path)
        }

        let finalSHAResult = runGit(["-C", coreURL.path, "rev-parse", "--verify", "HEAD^{commit}"])
        let finalStatusResult = runGit(["-C", coreURL.path, "status", "--porcelain", "--untracked-files=normal"])
        guard finalSHAResult.exitCode == 0, finalStatusResult.exitCode == 0,
              finalSHAResult.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines) == sha,
              (!finalStatusResult.standardOutput.isEmpty) == dirty else {
            return failure("Core checkout changed during preparation", code: 1)
        }
        guard let finalFacadeHeader = canonicalExistingRegularFile(
            coreURL.appendingPathComponent(contract.zenohCore.facadeHeaderPath).path
        ), finalFacadeHeader == facadeHeader,
              let finalFacadeHeaderData = try? Data(contentsOf: finalFacadeHeader),
              AxolotySHA256().hash(finalFacadeHeaderData) == facadeHeaderSHA256 else {
            return failure("Zenoh façade header changed during preparation", code: 1)
        }

        let report = AxolotyEmbeddedConsumerPreparationReport(
            schemaVersion: 1,
            status: "prepared",
            contractSHA256: AxolotySHA256().hash(contractData),
            selectedWireProfiles: contract.wireProfiles.map(\.id),
            core: .init(sourceDir: coreURL.path, sha: sha, dirty: dirty),
            swift: .init(
                toolsVersion: contract.swiftToolsVersion,
                languageMode: contract.swiftLanguageMode,
                compilerFlags: contract.compilerFlags
            ),
            portablePackages: contract.packages.map { package in
                .init(
                    name: package.name,
                    sourcePath: coreURL.appendingPathComponent(package.sourcePath).path
                )
            },
            jsonCore: resolvedJSONCore,
            staticRuntimeMacro: .init(executable: macro.path, pluginModule: contract.pluginModule, scratchDir: scratchURL.path),
            zenohCore: .init(
                module: contract.zenohCore.module,
                sourceDir: zenohSourceDir.path,
                facadeModule: contract.zenohCore.facadeModule,
                facadeHeader: facadeHeader.path,
                facadeHeaderSHA256: facadeHeaderSHA256,
                moduleMap: canonicalModuleMap.path
            )
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(report)
            try atomicWrite(data, to: outputURL)
        } catch {
            return failure("could not atomically write preparation report: \(error.localizedDescription)", code: 70)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let output = (try? encoder.encode(report)).map { String(decoding: $0, as: UTF8.self) + "\n" } ?? ""
        return AxolotyCommandResult(standardOutput: output)
    }
    // swiftlint:enable function_body_length

    private struct Paths { let scratch: String; let output: String; let profile: String? }
    private struct Package { let name: String; let sourcePath: String }
    private struct WireProfile { let id: String; let requiresJSONCore: Bool }
    private struct ZenohCoreContract {
        let module: String
        let sourcePath: String
        let facadeModule: String
        let facadeHeaderPath: String
    }
    private struct Contract {
        let packages: [Package]
        let wireProfiles: [WireProfile]
        let zenohCore: ZenohCoreContract
        /// The locked `swift-json` revision, or `nil` for a CBOR-only contract.
        let jsonRevision: String?
        let swiftToolsVersion: String
        let swiftLanguageMode: Int
        let compilerFlags: [String]
        let macroExecutable: String
        let pluginModule: String
    }

    private func parse(_ arguments: [String]) -> Paths? {
        guard arguments.count == 4 || arguments.count == 6,
              arguments[0] == "--scratch", arguments[2] == "--output" else { return nil }
        guard arguments[1].hasPrefix("/"), arguments[3].hasPrefix("/") else { return nil }
        let profile: String?
        if arguments.count == 6 {
            guard arguments[4] == "--profile", !arguments[5].isEmpty else { return nil }
            profile = arguments[5]
        } else {
            profile = nil
        }
        return Paths(scratch: arguments[1], output: arguments[3], profile: profile)
    }

    /// Macro executable names to try, in preference order.
    ///
    /// SwiftPM's native build system emits `<target>-tool`, the spelling the
    /// contract declares. Swift Build, SwiftPM's default from Swift 6.4,
    /// emits the bare target name.
    static func macroExecutableNames(for contractName: String) -> [String] {
        let suffix = "-tool"
        guard contractName.hasSuffix(suffix) else { return [contractName] }
        return [contractName, String(contractName.dropLast(suffix.count))]
    }

    static func moduleMapContents(module: String, headerPath: String) -> String {
        let escapedHeaderPath = headerPath
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "module \(module) {\n    header \"\(escapedHeaderPath)\"\n    export *\n}\n"
    }

    private func parseContract(_ data: Data, selecting selectedProfile: String?) -> Contract? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let swift = root["swift"] as? [String: Any],
              let tools = swift["toolsVersion"] as? String,
              let language = swift["languageMode"] as? Int,
              let flags = swift["requiredCompilerFlags"] as? [String],
              let packages = root["portablePackages"] as? [[String: Any]], packages.count == 5,
              let zenoh = root["zenohCore"] as? [String: Any],
              let zenohModule = zenoh["module"] as? String,
              let zenohSourcePath = zenoh["sourcePath"] as? String,
              let facadeModule = zenoh["facadeModule"] as? String,
              let facadeHeaderPath = zenoh["facadeHeaderPath"] as? String,
              let wireProfiles = root["wireProfiles"] as? [[String: Any]],
              let macro = root["staticRuntimeMacro"] as? [String: Any],
              let executable = macro["executable"] as? String,
              let plugin = macro["pluginModule"] as? String else { return nil }
        let parsedProfiles = wireProfiles.compactMap { profile -> WireProfile? in
            guard let id = profile["id"] as? String,
                  let requiresJSONCore = profile["requiresJSONCore"] as? Bool else { return nil }
            return WireProfile(id: id, requiresJSONCore: requiresJSONCore)
        }
        guard parsedProfiles.count == wireProfiles.count,
              !parsedProfiles.isEmpty else { return nil }
        let selectedProfiles: [WireProfile]
        if let selectedProfile {
            guard let profile = parsedProfiles.first(where: { $0.id == selectedProfile }) else { return nil }
            selectedProfiles = [profile]
        } else {
            selectedProfiles = parsedProfiles
        }
        let requiresJSONCore = selectedProfiles.contains(where: \.requiresJSONCore)
        let jsonRevision: String?
        if requiresJSONCore {
            guard let json = root["jsonCore"] as? [String: Any],
                  let revision = json["revision"] as? String else { return nil }
            jsonRevision = revision
        } else {
            jsonRevision = nil
        }
        let parsed = packages.compactMap { object -> Package? in
            guard let name = object["package"] as? String, let source = object["sourcePath"] as? String else { return nil }
            return Package(name: name, sourcePath: source)
        }
        guard parsed.count == 5,
              parsed.map(\.name) == ["AxolotyWire", "AxolotyObjectModel", "AxolotyProtocol", "AxolotyCoatyModels", "AxolotyStaticRuntime"] else { return nil }
        return Contract(
            packages: parsed,
            wireProfiles: selectedProfiles,
            zenohCore: ZenohCoreContract(
                module: zenohModule,
                sourcePath: zenohSourcePath,
                facadeModule: facadeModule,
                facadeHeaderPath: facadeHeaderPath
            ),
            jsonRevision: jsonRevision,
            swiftToolsVersion: tools,
            swiftLanguageMode: language,
            compilerFlags: flags,
            macroExecutable: executable,
            pluginModule: plugin
        )
    }

    private func runGit(_ arguments: [String]) -> AxolotyCheckCommandResult {
        commandRunner.run(AxolotyCommandPlan(executable: "git", arguments: arguments, executionContext: .project, timeoutSeconds: 30))
    }

    private func lockedRevision(coreURL: URL) -> String? {
        let path = coreURL.appendingPathComponent("Packages/AxolotyStaticRuntime/Package.resolved")
        guard let data = try? Data(contentsOf: path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pins = object["pins"] as? [[String: Any]] else { return nil }
        return pins.first { ($0["identity"] as? String) == "swift-json" }?["state"].flatMap { ($0 as? [String: Any])?["revision"] as? String }
    }

    private func canonicalExistingDirectory(_ path: String) -> URL? {
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
    }

    private func canonicalExistingFile(_ path: String) -> URL? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
    }

    private func canonicalExistingRegularFile(_ path: String) -> URL? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return nil
        }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
    }

    private func canonicalPotentialPath(_ path: String) -> URL? {
        guard path.hasPrefix("/") else { return nil }
        let candidate = URL(fileURLWithPath: path).standardizedFileURL
        if FileManager.default.fileExists(atPath: candidate.path) {
            return candidate.resolvingSymlinksInPath().standardizedFileURL
        }
        var ancestor = candidate
        var suffix: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor.path) {
            suffix.insert(ancestor.lastPathComponent, at: 0)
            ancestor.deleteLastPathComponent()
            if ancestor.path == "/" { break }
        }
        guard let resolved = canonicalExistingDirectory(ancestor.path) else { return nil }
        return suffix.reduce(resolved) { $0.appendingPathComponent($1) }.standardizedFileURL
    }

    private func existingParent(of url: URL) -> URL? {
        canonicalExistingDirectory(url.deletingLastPathComponent().path)
    }

    private func isWithin(path: URL, root: URL) -> Bool {
        let child = path.standardizedFileURL.path
        let base = root.standardizedFileURL.path
        return child == base || child.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    private func isOutside(path: URL, root: URL) -> Bool { !isWithin(path: path, root: root) }

    private func executableAvailable(_ name: String) -> Bool {
        let paths = (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":")
        return paths.contains { FileManager.default.isExecutableFile(atPath: String($0) + "/" + name) }
    }

    private func atomicWrite(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        try data.write(to: temporary, options: .withoutOverwriting)
        if rename(temporary.path, url.path) != 0 {
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: temporary)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)
            } else {
                try? FileManager.default.removeItem(at: temporary)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)
            }
        }
    }

    private func atomicReplace(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(
            ".\(url.lastPathComponent).tmp-\(UUID().uuidString)"
        )
        do {
            try data.write(to: temporary, options: .withoutOverwriting)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        guard rename(temporary.path, url.path) == 0 else {
            let renameError = errno
            try? FileManager.default.removeItem(at: temporary)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(renameError), userInfo: nil)
        }
    }

    private func bounded(_ text: String) -> String {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.count > 400 ? String(clean.prefix(400)) + "…" : clean
    }

    private func failure(_ message: String, code: Int32) -> AxolotyCommandResult {
        AxolotyCommandResult(standardError: "error: \(message)\n", exitCode: code)
    }
}
