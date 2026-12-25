import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Encode away from the main actor. The final, same-directory rename is serialized
/// with ordinary mutations (including delete/restore) on the owning actor.
@MainActor
final class ArchiveCommit {
    private var revision: UInt64 = 0
    private var readFailed = false

    /// A failed launch read must not turn the next edit or Quit into an
    /// empty replacement archive. Only an explicit local reset clears this.
    func protectUnreadableArchive() { readFailed = true; cancelPending() }
    func didReset() { cancelPending(); readFailed = false }
    func requireWritable() throws {
        if readFailed { throw CocoaError(.fileReadCorruptFile) }
    }
    private var pending: Task<Void, Never>?

    /// Invalidate an older snapshot as soon as the editor mutates its row.
    /// Acknowledgement belongs to this exact revision of the editor.
    func edit<Value: Encodable & Sendable>(_ url: URL, snapshot: @escaping () -> Value,
                                            current: @escaping () -> Bool,
                                            committed: @escaping () -> Void,
                                            failure: @escaping (Error) -> Void) -> Task<Bool, Never> {
        invalidate()
        return Task {
            do {
                try await save(url, snapshot: snapshot, current: current)
                guard current() else { return false }
                committed()
                return true
            } catch is CancellationError { return false }
            catch { failure(error); return false }
        }
    }

    // For derived sync indexes only. The archive containing the user's data
    // is already durable and can reconstruct this index on launch.
    func schedule<Value: Encodable & Sendable>(_ url: URL, snapshot: @escaping () -> Value,
                                               completion: @escaping (Error?) -> Void) {
        cancelPending()
        let expected = revision
        pending = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                try await self.save(url, snapshot: snapshot, current: { self.revision == expected })
                completion(nil)
            } catch is CancellationError { return }
            catch { if !Task.isCancelled { completion(error) } }
            if !Task.isCancelled { self.pending = nil }
        }
    }

    func cancelPending() {
        pending?.cancel()
        pending = nil
        invalidate()
    }

    #if DEBUG
    private var injectedFailure = false
    #endif
    func invalidate() { revision &+= 1 }

    func save<Value: Encodable & Sendable>(_ url: URL,
                                           snapshot: () throws -> Value,
                                           finalizing: Bool = false,
                                           current: () -> Bool) async throws {
        while current() {
            try requireWritable()
            try Task.checkCancellation()
            let expected = revision
            let value = try snapshot()
            let staging = url.deletingLastPathComponent()
                .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).pending")
            defer { try? FileManager.default.removeItem(at: staging) }
            let start = ProcessInfo.processInfo.systemUptime
            do { try await Self.stage(value, at: staging) }
            catch {
                guard current(), !Task.isCancelled else { throw CancellationError() }
                if expected != revision { continue }
                throw error
            }
            try Task.checkCancellation()
            guard current() else { throw CancellationError() }
            // Another job changed the archive. Regenerate against the latest state.
            guard revision == expected else { continue }
            #if DEBUG
            if finalizing, !injectedFailure, ProcessInfo.processInfo.arguments.contains("--fail-final-save-once") {
                injectedFailure = true
                throw CocoaError(.fileWriteOutOfSpace)
            }
            #endif
            guard rename(staging.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            invalidate()
            if ProcessInfo.processInfo.arguments.contains("--trace-transcription") {
                print("Archive commit final=\(finalizing) seconds=\(ProcessInfo.processInfo.systemUptime - start)")
            }
            return
        }
        throw CancellationError()
    }

    private nonisolated static func stage<T: Encodable & Sendable>(_ value: T, at url: URL) async throws {
        let data = try JSONEncoder().encode(value)
        try Task.checkCancellation()
        #if os(iOS)
        try data.write(to: url, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .withoutOverwriting)
        #endif
    }
}
