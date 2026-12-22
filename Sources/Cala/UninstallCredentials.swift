import Foundation
import os

/// Deletes the sign-ins Cala keeps in the Keychain. Only a confirmed uninstall may use it.
enum UninstallCredentials {
    struct Step: Sendable {
        /// The visible name; logs never say which account it was.
        let service: String
        let remove: @Sendable () async throws -> Void
        /// Work worth waiting for once the sign-in is deleted. It never counts as a failure.
        var afterwards: @Sendable () async -> Void = {}
    }

    /// A Keychain call holds its thread while macOS shows a window. Swift has only one thread per core for its tasks: with
    /// every one of them held, the time limit could not end the wait either.
    static func blocking(_ work: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result(catching: work)) }
        }
    }

    /// Runs the steps side by side, so one that fails or waits for a macOS window does not stop the others, and gives
    /// up waiting after `limit`. Returns the services whose sign-in may still be saved.
    static func remove(_ steps: [Step], limit: Duration = .seconds(10)) async -> [String] {
        let removed = OSAllocatedUnfairLock(initialState: Set<String>())
        let (finished, finish) = AsyncStream<Void>.makeStream()
        Task.detached {
            await withTaskGroup(of: Void.self) { group in
                for step in steps {
                    group.addTask {
                        do { try await step.remove() } catch { return }
                        removed.withLock { _ = $0.insert(step.service) }
                        await step.afterwards()
                    }
                }
            }
            finish.finish()
        }
        let timer = Task.detached {
            try? await Task.sleep(for: limit)
            finish.finish()
        }
        for await _ in finished {}
        timer.cancel()
        let done = removed.withLock { $0 }
        let kept = steps.map(\.service).filter { !done.contains($0) }
        log("uninstall: saved sign-ins " + (kept.isEmpty ? "deleted" : "not deleted for \(kept.joined(separator: ", "))"))
        return kept
    }
}
