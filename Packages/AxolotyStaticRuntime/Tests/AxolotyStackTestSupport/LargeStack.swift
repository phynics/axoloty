// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

import Foundation
import Testing

/// Debug builds can materialize several copies of a fixed-capacity fixture.
/// Keep those tests on a larger stack even when they resume after an await.
package struct LargeStack: TestTrait, SuiteTrait, TestScoping {
    package init() {}

    package var isRecursive: Bool { true }

    package func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? {
        #if os(macOS)
        testCase == nil ? nil : self
        #else
        nil
        #endif
    }

    package func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        try await withTaskExecutorPreference(FixtureExecutor()) { try await function() }
    }
}

/// Drain each burst of jobs on a dedicated thread. A suspended test holds no
/// thread, and a late job can start a new drain after the test body returns.
private final class FixtureExecutor: TaskExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var jobs: [UnownedJob] = []
    private var draining = false

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let start = lock.withLock {
            jobs.append(job)
            if draining { return false }
            draining = true
            return true
        }
        guard start else { return }
        let thread = Thread { [self] in
            while let job = next() { job.runSynchronously(on: asUnownedTaskExecutor()) }
        }
        thread.stackSize = 4 << 20
        thread.start()
    }

    private func next() -> UnownedJob? {
        lock.withLock {
            guard !jobs.isEmpty else {
                draining = false
                return nil
            }
            return jobs.removeFirst()
        }
    }
}
