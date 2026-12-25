// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Foundation

extension DispatchSemaphore {
    /// Waits for a signal without blocking a thread that Swift tasks share.
    ///
    /// There is one such thread for each core. If as many tests block theirs, the
    /// tasks that would send the signals cannot run.
    func signalled(within limit: DispatchTimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: self.wait(timeout: .now() + limit) == .success)
            }
        }
    }
}
#endif
