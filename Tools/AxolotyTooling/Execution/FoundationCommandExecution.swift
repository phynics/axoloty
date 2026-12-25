// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import Synchronization
import AxolotyProcessLauncher

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

#if canImport(Glibc)
private let lifecyclePollIn = Int16(Glibc.POLLIN)
private let lifecyclePollHup = Int16(Glibc.POLLHUP)
private let lifecyclePollErr = Int16(Glibc.POLLERR)
#else
private let lifecyclePollIn = Int16(Darwin.POLLIN)
private let lifecyclePollHup = Int16(Darwin.POLLHUP)
private let lifecyclePollErr = Int16(Darwin.POLLERR)
#endif

// swiftlint:disable type_body_length function_body_length function_parameter_count optional_data_string_conversion
final class FoundationCommandExecution: Sendable {
    /// The synthetic exit code reported when a Swift test command succeeded
    /// without running a non-skipped test. `test-one` uses it to decide whether
    /// to try the next package.
    static let emptyTestRunExitCode: Int32 = 65
    private let environment: [String: String]
    private let configuration: AxolotyCommandRunnerConfiguration
    private let cancellation: AxolotyCommandCancellation
    private let artifactStore: AxolotyCommandArtifactStore
    private let startReader: AxolotyCommandReaderStart
    private let readerShutdownGrace: TimeInterval = 2
    /// Held from the creation of the output pipes until this process has closed
    /// its write ends. Without it, a command that starts at the same time
    /// inherits a write end, and the output stays open until that command ends.
    private static let launchLock = NSLock()
    /// How long an ended command waits for readers that started late.
    private let lateReaderLimit: TimeInterval = 30

    init(
        environment: [String: String],
        configuration: AxolotyCommandRunnerConfiguration,
        cancellation: AxolotyCommandCancellation,
        artifactStore: AxolotyCommandArtifactStore,
        startReader: @escaping AxolotyCommandReaderStart = startReaderThread
    ) {
        self.environment = environment
        self.configuration = configuration
        self.cancellation = cancellation
        self.artifactStore = artifactStore
        self.startReader = startReader
    }

    func run(
        _ command: AxolotyCommandPlan,
        context: AxolotyCommandRunContext
    ) throws -> AxolotyCheckCommandResult {
        let startedAt = Date()
        let clock = ContinuousClock()
        let clockStartedAt = clock.now
        let timeout = command.timeoutSeconds ?? configuration.commandTimeout
        if let timeout,
           let reason = AxolotyCommandRunnerConfiguration.timeoutValidationReason(timeout) {
            let result = AxolotyCheckCommandResult(
                exitCode: 64,
                standardError: "invalid_lifecycle_configuration: option=commandTimeout reason=\(reason)\n"
            )
            return result
        }
        let deadline = timeout.map { startedAt.addingTimeInterval($0) }
        let clockDeadline = timeout.map {
            clockStartedAt.advanced(by: .nanoseconds(Int64($0 * 1_000_000_000)))
        }
        let artifact = try artifactStore.begin(
            command: command,
            context: context,
            startedAt: startedAt,
            deadline: deadline
        )
        let streamedStreams: Set<AxolotyCommandOutputStream>
        switch configuration.outputMode {
        case .raw:
            streamedStreams = [.standardOutput, .standardError]
        case .json:
            streamedStreams = [.standardError]
        case .progress:
            // Raw child output stays captured in artifacts; the progress
            // tracker owns live presentation.
            streamedStreams = []
        }
        let collector = AxolotyCommandOutputCollector(
            streamOutput: configuration.streamOutput,
            streamedStreams: streamedStreams
        )
        let tracker: AxolotyCommandProgressTracker?
        if configuration.outputMode == .progress {
            let renderer: AxolotyCommandProgressRendering = configuration.interactiveOutput
                ? AxolotyInteractiveProgressRenderer()
                : AxolotyContinuousProgressRenderer()
            let progressTracker = AxolotyCommandProgressTracker(
                node: context.node,
                stage: context.stage,
                command: command,
                renderer: renderer,
                emit: { live, plain in collector.emitProgressLocked(live, plain: plain) }
            )
            collector.setLineObserver { stream, line in
                progressTracker.consumeLine(line, stream: stream)
            }
            tracker = progressTracker
        } else {
            tracker = nil
        }

        if cancellation.isCancelled {
            tracker?.abandon()
            return cancelledBeforeStart(
                command: command,
                context: context,
                startedAt: startedAt,
                deadline: deadline,
                collector: collector,
                artifact: artifact
            )
        }

        let resources: CommandProcessResources
        do {
            resources = try launchProcess(command)
        } catch {
            let result = AxolotyCheckCommandResult(
                exitCode: 70,
                standardError: "unable to start command \(command.executable): \(error.localizedDescription)"
            )
            artifactStore.finish(
                artifact,
                startedAt: startedAt,
                finishedAt: Date(),
                result: result,
                standardOutput: Data(),
                standardError: Data(result.standardError.utf8),
                additionalEnvironment: environment.merging(command.environment) { _, value in value }
            )
            return result
        }

        let process = resources.process
        let processGroupID = resources.processGroupID
        let readers = startReaders(
            stdout: resources.stdout,
            stderr: resources.stderr,
            collector: collector
        )
        tracker?.start()

        let heartbeat = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        let heartbeatHandler: @Sendable () -> Void = { [context, collector, tracker] in
            if let tracker {
                tracker.fallback(elapsed: Date().timeIntervalSince(startedAt))
            } else {
                let snapshot = collector.diagnosticSnapshot()
                Self.emitHeartbeat(
                    context: context,
                    startedAt: startedAt,
                    lastTest: snapshot.lastTest,
                    outputBytes: snapshot.outputBytes,
                    collector: collector
                )
            }
        }
        heartbeat.setEventHandler(handler: heartbeatHandler)
        heartbeat.schedule(
            deadline: .now(),
            repeating: configuration.heartbeatInterval,
            leeway: .milliseconds(10)
        )
        heartbeat.resume()
        defer { heartbeat.cancel() }

        var interruption: AxolotyCommandLifecycleOutcome?
        while process.isRunning {
            if cancellation.isCancelled {
                interruption = .cancelled
                break
            }
            if let clockDeadline, clock.now >= clockDeadline {
                interruption = .timedOut
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }

        if let interruption {
            let termination = terminateAndReap(
                process: process,
                processGroupID: processGroupID,
                readers: readers
            )
            collector.finishLines()
            let elapsed = Date().timeIntervalSince(startedAt)
            tracker?.complete(
                success: false,
                elapsed: elapsed,
                reason: interruption.progressReason
            )
            let result = Self.interruptedResult(
                outcome: interruption,
                exitCode: interruption == .timedOut ? 124 : 130,
                context: context,
                startedAt: startedAt,
                deadline: deadline,
                collector: collector,
                artifact: artifact,
                escalatedToKill: termination.escalatedToKill
            )
            artifactStore.finish(
                artifact,
                startedAt: startedAt,
                finishedAt: Date(),
                result: result,
                standardOutput: Data(result.standardOutput.utf8),
                standardError: Data(result.standardError.utf8),
                progress: collector.progressData(),
                additionalEnvironment: environment.merging(command.environment) { _, value in value }
            )
            return result
        }

        _ = process.waitUntilExit(timeoutSeconds: readerShutdownGrace)
        return completeProcess(CommandExecutionState(
            process: process,
            processGroupID: processGroupID,
            readers: readers,
            deadline: deadline,
            cancellation: cancellation,
            collector: collector,
            command: command,
            context: context,
            startedAt: startedAt,
            tracker: tracker,
            artifact: artifact
        ))
    }

    private func completeProcess(_ state: CommandExecutionState) -> AxolotyCheckCommandResult {
        if let interruption = waitForReaders(state.readers, cancellation: state.cancellation) {
            let commandExitCode = state.process.terminationStatus
            let termination = terminateAndReap(
                process: state.process,
                processGroupID: state.processGroupID,
                readers: state.readers
            )
            state.collector.finishLines()
            state.tracker?.complete(
                success: false,
                elapsed: Date().timeIntervalSince(state.startedAt),
                reason: interruption.progressReason
            )
            let result = Self.interruptedResult(
                outcome: interruption,
                exitCode: interruption == .cancelled ? 130 : (commandExitCode == 0 ? 70 : commandExitCode),
                commandExitCode: commandExitCode,
                context: state.context,
                startedAt: state.startedAt,
                deadline: state.deadline,
                collector: state.collector,
                artifact: state.artifact,
                escalatedToKill: termination.escalatedToKill
            )
            finishArtifact(state, result: result)
            return result
        }
        state.collector.finishLines()
        let standardOutput = state.collector.data(for: .standardOutput)
        let standardError = state.collector.data(for: .standardError)
        let phaseTimings = AxolotyCommandPhaseTimingParser.parse(
            String(decoding: standardOutput + Data([10]) + standardError, as: UTF8.self)
        )
        let processExitCode = state.process.terminationStatus
        let emptyTestRun = processExitCode == 0
            && Self.isSwiftTestCommand(state.command)
            && Self.didRunZeroTests(standardOutput: standardOutput, standardError: standardError)
        let emptyTestDiagnostic = emptyTestRun
            ? "test command executed zero non-skipped tests; refusing to treat an empty test run as success\n"
            : ""
        let finishedAt = Date()
        let snapshot = state.collector.diagnosticSnapshot()
        let result = AxolotyCheckCommandResult(
            exitCode: emptyTestRun ? Self.emptyTestRunExitCode : processExitCode,
            standardOutput: String(decoding: standardOutput, as: UTF8.self),
            standardError: String(decoding: standardError, as: UTF8.self) + emptyTestDiagnostic,
            payload: .observation(AxolotyCommandObservation(
                elapsedSeconds: finishedAt.timeIntervalSince(state.startedAt),
                lastTest: snapshot.lastTest,
                outputBytes: snapshot.outputBytes,
                artifactPath: state.artifact.directory.path,
                failedTestNames: state.tracker?.failedTestNames() ?? [],
                compilationSeconds: phaseTimings.compilationSeconds,
                testSeconds: phaseTimings.testSeconds
            ))
        )
        state.tracker?.complete(
            success: result.exitCode == 0,
            elapsed: finishedAt.timeIntervalSince(state.startedAt)
        )
        if result.exitCode != 0, let tracker = state.tracker {
            Self.presentFailureDiagnostics(
                standardOutput: String(decoding: standardOutput, as: UTF8.self),
                standardError: String(decoding: standardError, as: UTF8.self),
                command: state.command,
                context: state.context,
                artifactDirectory: state.artifact.directory.path,
                tracker: tracker
            )
        }
        finishArtifact(
            state,
            result: result,
            finishedAt: finishedAt,
            standardOutput: standardOutput,
            standardError: standardError
        )
        return result
    }

    /// Parses and presents structured diagnostics for a failed command.
    ///
    /// Parsing is post-completion and advisory: any parsing outcome leaves
    /// the command result, artifacts, and lifecycle semantics untouched.
    private static func presentFailureDiagnostics(
        standardOutput: String,
        standardError: String,
        command: AxolotyCommandPlan,
        context: AxolotyCommandRunContext,
        artifactDirectory: String,
        tracker: AxolotyCommandProgressTracker
    ) {
        let presentationContext = AxolotyDiagnosticPresenter.Context(
            node: context.node,
            stage: context.stage,
            command: AxolotyCommandProgressTracker.commandDescription(command),
            artifactDirectory: artifactDirectory
        )
        let report = SwiftDiagnosticParser()
            .parse(standardOutput: standardOutput, standardError: standardError)
            .map { AxolotyDiagnosticSelection.apply($0) }
        let presented = report.map {
            AxolotyDiagnosticPresenter.present($0, context: presentationContext)
        } ?? AxolotyDiagnosticPresenter.presentUnparsed(
            standardError: standardError,
            context: presentationContext
        )
        tracker.emitFailureText(presented)
    }

    private static func isSwiftTestCommand(_ command: AxolotyCommandPlan) -> Bool {
        URL(fileURLWithPath: command.executable).lastPathComponent == "swift"
            && command.arguments.first == "test"
    }

    private static func didRunZeroTests(standardOutput: Data, standardError: Data) -> Bool {
        let output = String(decoding: standardOutput, as: UTF8.self)
        let error = String(decoding: standardError, as: UTF8.self)
        return error.contains("warning: No matching test cases were run")
            || output.contains("Test run with 0 tests in 0 suites")
            || (output.contains("➜ Test ")
                && output.contains(" skipped.")
                && !SwiftTestingRunEvidence.showsTestThatRan(in: output))
    }

    private func finishArtifact(
        _ state: CommandExecutionState,
        result: AxolotyCheckCommandResult,
        finishedAt: Date = Date(),
        standardOutput: Data? = nil,
        standardError: Data? = nil
    ) {
        artifactStore.finish(
            state.artifact,
            startedAt: state.startedAt,
            finishedAt: finishedAt,
            result: result,
            standardOutput: standardOutput ?? Data(result.standardOutput.utf8),
            standardError: standardError ?? Data(result.standardError.utf8),
            progress: state.collector.progressData(),
            additionalEnvironment: environment.merging(state.command.environment) { _, value in value }
        )
    }

    /// Waits until both readers have the complete output of an ended command.
    ///
    /// The deadline of the command no longer applies. A reader that started late
    /// gets more time, because its pipe still holds the output. A reader that
    /// finds an open pipe without data after the grace period shows that another
    /// process holds the pipe.
    private func waitForReaders(
        _ readers: CommandReaders,
        cancellation: AxolotyCommandCancellation
    ) -> AxolotyCommandLifecycleOutcome? {
        let clock = ContinuousClock()
        let ended = clock.now
        let graceEnd = ended.advanced(by: .seconds(readerShutdownGrace))
        let limit = ended.advanced(by: .seconds(lateReaderLimit))
        while !readers.wait(timeout: .now() + .milliseconds(20)) {
            if cancellation.isCancelled { return .cancelled }
            if readers.foundOpenPipeWithoutData(after: graceEnd) || clock.now >= limit {
                return .outputNotClosed
            }
        }
        return nil
    }

    private func terminateAndReap(
        process: FoundationProcessHandle,
        processGroupID: Int32?,
        readers: CommandReaders
    ) -> TerminationResult {
        sendSignal(SIGTERM, to: process, processGroupID: processGroupID)
        let clock = ContinuousClock()
        let graceDeadline = clock.now.advanced(
            by: .nanoseconds(Int64(configuration.terminationGracePeriod * 1_000_000_000))
        )
        var readersFinished = false
        while clock.now < graceDeadline {
            readersFinished = readers.wait(timeout: .now())
            if !process.isRunning && readersFinished { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        readersFinished = readersFinished || readers.wait(timeout: .now())
        let needsKill = process.isRunning || !readersFinished
        if needsKill {
            sendSignal(SIGKILL, to: process, processGroupID: processGroupID)
        }
        _ = process.waitUntilExit(timeoutSeconds: readerShutdownGrace)
        if !readersFinished {
            // Once the process group is dead, let pipe readers reach EOF so
            // TERM-trap output already in the kernel pipe is retained. Only
            // cancel a reader that remains blocked on a detached descendant.
            readersFinished = readers.wait(timeout: .now() + readerShutdownGrace)
        }
        if !readersFinished {
            readers.cancel()
            _ = readers.wait(timeout: .now() + .milliseconds(250))
        }
        if let processGroupID {
            _ = axoloty_reap_process_group(processGroupID)
        }
        return TerminationResult(escalatedToKill: needsKill, readersFinished: readersFinished)
    }

    private func cancelledBeforeStart(
        command: AxolotyCommandPlan,
        context: AxolotyCommandRunContext,
        startedAt: Date,
        deadline: Date?,
        collector: AxolotyCommandOutputCollector,
        artifact: AxolotyCommandArtifactStore.Artifact
    ) -> AxolotyCheckCommandResult {
        let result = Self.interruptedResult(
            outcome: .cancelled,
            exitCode: 130,
            context: context,
            startedAt: startedAt,
            deadline: deadline,
            collector: collector,
            artifact: artifact,
            escalatedToKill: false
        )
        artifactStore.finish(
            artifact,
            startedAt: startedAt,
            finishedAt: Date(),
            result: result,
            standardOutput: Data(result.standardOutput.utf8),
            standardError: Data(result.standardError.utf8),
            progress: collector.progressData(),
            additionalEnvironment: environment.merging(command.environment) { _, value in value }
        )
        return result
    }

    private static func interruptedResult(
        outcome: AxolotyCommandLifecycleOutcome,
        exitCode: Int32,
        commandExitCode: Int32 = 0,
        context: AxolotyCommandRunContext,
        startedAt: Date,
        deadline: Date?,
        collector: AxolotyCommandOutputCollector,
        artifact: AxolotyCommandArtifactStore.Artifact,
        escalatedToKill: Bool
    ) -> AxolotyCheckCommandResult {
        let finishedAt = Date()
        let snapshot = collector.diagnosticSnapshot()
        let lifecycle = AxolotyCommandLifecycle(
            outcome: outcome,
            node: context.node,
            stage: context.stage,
            elapsedSeconds: finishedAt.timeIntervalSince(startedAt),
            deadline: deadline.map { ISO8601DateFormatter().string(from: $0) },
            lastTest: snapshot.lastTest,
            artifactPath: artifact.directory.path,
            outputBytes: snapshot.outputBytes,
            escalatedToKill: escalatedToKill
        )
        let summary = switch outcome {
        case .timedOut: "command timed out"
        case .cancelled: "command cancelled"
        case .outputNotClosed:
            "command ended with exit code \(commandExitCode), but its output did not close; "
                + "a child process may still hold it"
        }
        let diagnostic = "\(summary): node=\(context.node ?? "command") stage=\(context.stage) "
            + "deadline=\(lifecycle.deadline ?? "none") last-test=\(lifecycle.lastTest ?? "none") "
            + "artifacts=\(artifact.directory.path)\n"
        let standardError = String(decoding: collector.data(for: .standardError), as: UTF8.self) + diagnostic
        return AxolotyCheckCommandResult(
            exitCode: exitCode,
            standardOutput: String(decoding: collector.data(for: .standardOutput), as: UTF8.self),
            standardError: standardError,
            payload: .lifecycle(lifecycle)
        )
    }

    private func launchProcess(_ command: AxolotyCommandPlan) throws -> CommandProcessResources {
        _ = axoloty_enable_child_subreaper()
        var mergedEnvironment = environment.merging(command.environment) { _, value in value }
        mergedEnvironment["AXOLOTY_PARENT_INVOCATION_ID"] = artifactStore.invocationID
        let (executable, arguments) = lineBufferedInvocation(command, environment: mergedEnvironment)
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        argv.append(nil)
        let environmentEntries = mergedEnvironment.map { "\($0.key)=\($0.value)" }
        var envp: [UnsafeMutablePointer<CChar>?] = environmentEntries.map { strdup($0) }
        envp.append(nil)
        defer {
            argv.compactMap { $0 }.forEach { free($0) }
            envp.compactMap { $0 }.forEach { free($0) }
        }
        Self.launchLock.lock()
        defer { Self.launchLock.unlock() }
        let stdout = Pipe()
        let stderr = Pipe()
        defer {
            stdout.fileHandleForWriting.closeFile()
            stderr.fileHandleForWriting.closeFile()
        }
        var pid: pid_t = 0
        let status = axoloty_spawn_process(
            executable,
            &argv,
            &envp,
            stdout.fileHandleForReading.fileDescriptor,
            stderr.fileHandleForReading.fileDescriptor,
            stdout.fileHandleForWriting.fileDescriptor,
            stderr.fileHandleForWriting.fileDescriptor,
            &pid
        )
        guard status == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(status))
        }
        return CommandProcessResources(
            process: FoundationProcessHandle(processIdentifier: pid),
            stdout: stdout,
            stderr: stderr,
            processGroupID: pid
        )
    }

    private func startReaders(
        stdout: Pipe,
        stderr: Pipe,
        collector: AxolotyCommandOutputCollector
    ) -> CommandReaders {
        let stdoutReader = CommandPipeReader(
            handle: stdout.fileHandleForReading,
            stream: .standardOutput,
            collector: collector
        )
        let stderrReader = CommandPipeReader(
            handle: stderr.fileHandleForReading,
            stream: .standardError,
            collector: collector
        )
        let readers = CommandReaders(stdout: stdoutReader, stderr: stderrReader)
        readers.start(with: startReader)
        return readers
    }

    /// Resolves the command, wrapped in `stdbuf` when it is available.
    ///
    /// A child writes to a pipe rather than a terminal, so its C runtime
    /// block buffers standard output. A command killed at its deadline dies
    /// with that buffer unwritten, and the artifact keeps an empty stream: a
    /// hung test reports `last-test=none` and no failure text even when the
    /// test already recorded the failing expectation. Line buffering keeps
    /// partial output attributable for one write per line. `stdbuf` works
    /// through `LD_PRELOAD`, which children inherit, so a test binary spawned
    /// by `swift test` is covered too.
    ///
    /// Wrapping is best effort. A toolchain without `stdbuf` keeps the
    /// previous buffering rather than failing the command.
    private func lineBufferedInvocation(
        _ command: AxolotyCommandPlan,
        environment: [String: String]
    ) -> (executable: String, arguments: [String]) {
        let resolved = resolveExecutable(command.executable, environment: environment)
        let bufferTool = resolveExecutable(Self.lineBufferTool, environment: environment)
        guard bufferTool != Self.lineBufferTool,
              FileManager.default.isExecutableFile(atPath: bufferTool) else {
            return (resolved, [command.executable] + command.arguments)
        }
        return (
            bufferTool,
            [Self.lineBufferTool, "-oL", "-eL", resolved] + command.arguments
        )
    }

    private static let lineBufferTool = "stdbuf"

    private func resolveExecutable(_ executable: String, environment: [String: String]) -> String {
        guard !executable.contains("/") else { return executable }
        let path = environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin"
        for directory in path.split(separator: ":", omittingEmptySubsequences: false) {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent(executable).path
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return executable
    }

    private func sendSignal(_ signal: Int32, to process: FoundationProcessHandle, processGroupID: Int32?) {
        if let processGroupID, processGroupID > 1 {
            _ = kill(-processGroupID, signal)
            if process.processIdentifier != processGroupID {
                _ = kill(process.processIdentifier, signal)
            }
        } else if process.processIdentifier > 1 {
            let pid = process.processIdentifier
            _ = kill(pid, signal)
        }
    }

    private static func emitHeartbeat(
        context: AxolotyCommandRunContext,
        startedAt: Date,
        lastTest: String?,
        outputBytes: Int,
        collector: AxolotyCommandOutputCollector
    ) {
        let elapsed = Date().timeIntervalSince(startedAt)
        let node = context.node ?? "command"
        let test = lastTest ?? "none"
        let heartbeat = String(
            format: "heartbeat node=%@ stage=%@ elapsed=%.1fs last-test=%@ output-bytes=%d\n",
            locale: Locale(identifier: "en_US_POSIX"),
            node,
            context.stage,
            elapsed,
            test,
            outputBytes
        )
        collector.emitProgress(heartbeat)
    }
}
// swiftlint:enable type_body_length function_body_length function_parameter_count optional_data_string_conversion

/// Starts the work of one output reader. A test can delay it.
typealias AxolotyCommandReaderStart = @Sendable (_ read: @escaping @Sendable () -> Void) -> Void

/// Starts a reader on its own thread. A reader blocks its thread until the pipe
/// ends, so many parallel commands would delay each other on a shared queue.
@Sendable
func startReaderThread(_ read: @escaping @Sendable () -> Void) {
    Thread(block: read).start()
}

private extension AxolotyCommandLifecycleOutcome {
    var progressReason: String {
        switch self {
        case .timedOut: "timed out"
        case .cancelled: "cancelled"
        case .outputNotClosed: "output not closed"
        }
    }
}

private struct CommandProcessResources {
    let process: FoundationProcessHandle
    let stdout: Pipe
    let stderr: Pipe
    let processGroupID: Int32
}

private struct TerminationResult {
    let escalatedToKill: Bool
    let readersFinished: Bool
}

private struct CommandExecutionState {
    let process: FoundationProcessHandle
    let processGroupID: Int32?
    let readers: CommandReaders
    let deadline: Date?
    let cancellation: AxolotyCommandCancellation
    let collector: AxolotyCommandOutputCollector
    let command: AxolotyCommandPlan
    let context: AxolotyCommandRunContext
    let startedAt: Date
    let tracker: AxolotyCommandProgressTracker?
    let artifact: AxolotyCommandArtifactStore.Artifact
}

private final class CommandReaders: Sendable {
    private let group = DispatchGroup()
    private let stdout: CommandPipeReader
    private let stderr: CommandPipeReader
    private let cancelled = Mutex(false)

    init(stdout: CommandPipeReader, stderr: CommandPipeReader) {
        self.stdout = stdout
        self.stderr = stderr
    }

    func start(with startReader: AxolotyCommandReaderStart) {
        for reader in [stdout, stderr] {
            group.enter()
            startReader { [group] in
                reader.read()
                group.leave()
            }
        }
    }

    func foundOpenPipeWithoutData(after instant: ContinuousClock.Instant) -> Bool {
        [stdout, stderr].contains { $0.lastPollWithoutData.map { $0 >= instant } ?? false }
    }

    func wait(timeout: DispatchTime) -> Bool {
        group.wait(timeout: timeout) == .success
    }

    func cancel() {
        guard cancelled.withLock({ cancelled in
            guard !cancelled else { return false }
            cancelled = true
            return true
        }) else { return }
        stdout.cancel()
        stderr.cancel()
    }
}

// @unchecked: file handles and descriptors are coordinated by the cancellation mutex and single reader task.
private final class CommandPipeReader: @unchecked Sendable {
    private let handle: FileHandle
    private let descriptor: Int32
    private let cancellationPipe: Pipe
    private let cancellationReadDescriptor: Int32
    private let cancellationWriteDescriptor: Int32
    private let stream: AxolotyCommandOutputStream
    private let collector: AxolotyCommandOutputCollector
    private struct State {
        var cancelled = false
        var finished = false
        var lastPollWithoutData: ContinuousClock.Instant?
    }
    private let state = Mutex(State())

    /// When the reader last found its pipe open and empty.
    var lastPollWithoutData: ContinuousClock.Instant? { state.withLock { $0.lastPollWithoutData } }

    init(handle: FileHandle, stream: AxolotyCommandOutputStream, collector: AxolotyCommandOutputCollector) {
        self.handle = handle
        descriptor = handle.fileDescriptor
        cancellationPipe = Pipe()
        cancellationReadDescriptor = cancellationPipe.fileHandleForReading.fileDescriptor
        cancellationWriteDescriptor = cancellationPipe.fileHandleForWriting.fileDescriptor
        self.stream = stream
        self.collector = collector
    }

    func read() {
        defer {
            state.withLock { state in
            state.finished = true
            handle.closeFile()
            cancellationPipe.fileHandleForReading.closeFile()
            cancellationPipe.fileHandleForWriting.closeFile()
            }
        }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let shouldStop = state.withLock { $0.cancelled }
            if shouldStop { break }

            var pollDescriptors = [
                pollfd(fd: descriptor, events: lifecyclePollIn | lifecyclePollHup | lifecyclePollErr, revents: 0),
                pollfd(fd: cancellationReadDescriptor, events: lifecyclePollIn, revents: 0),
            ]
            let ready = poll(&pollDescriptors, 2, 50)
            if ready == 0 { state.withLock { $0.lastPollWithoutData = .now } }
            if ready <= 0 { continue }
            if pollDescriptors[1].revents != 0 { break }
            let count = buffer.withUnsafeMutableBytes { bytes in
                #if canImport(Glibc)
                Glibc.read(descriptor, bytes.baseAddress, bytes.count)
                #else
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
                #endif
            }
            if count > 0 {
                collector.append(Data(buffer[0..<Int(count)]), from: stream)
            } else if count == 0 || errno != EINTR {
                break
            }
        }
    }

    func cancel() {
        state.withLock { state in
            guard !state.finished, !state.cancelled else { return }
            state.cancelled = true
            var byte: UInt8 = 1
            _ = withUnsafeBytes(of: &byte) { bytes in
                #if canImport(Glibc)
                Glibc.write(cancellationWriteDescriptor, bytes.baseAddress, 1)
                #else
                Darwin.write(cancellationWriteDescriptor, bytes.baseAddress, 1)
                #endif
            }
        }
    }
}

private final class FoundationProcessHandle: Sendable {
    let processIdentifier: Int32
    private let status = Mutex<Int32?>(nil)

    init(processIdentifier: Int32) {
        self.processIdentifier = processIdentifier
    }

    var isRunning: Bool {
        status.withLock { status in
        if status != nil { return false }
        var childStatus: Int32 = 0
        let result = waitpid(processIdentifier, &childStatus, WNOHANG)
        if result == processIdentifier {
            status = childStatus
            return false
        }
        return result == 0
        }
    }

    @discardableResult
    func waitUntilExit(timeoutSeconds: TimeInterval) -> Bool {
        if status.withLock({ $0 != nil }) { return true }

        let deadline = DispatchTime.now().uptimeNanoseconds
            + UInt64(max(0, timeoutSeconds) * 1_000_000_000)
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if !isRunning {
                return true
            }
            usleep(10_000)
        }
        return !isRunning
    }

    var terminationStatus: Int32 {
        status.withLock { status in
            guard let status else { return 70 }
            return axoloty_process_exit_code(status)
        }
    }
}
