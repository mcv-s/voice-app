import BackgroundTasks
import UIKit

/// Keeps a user-started queue in the system's continued-processing service on iOS 26+.
/// Older systems get their available completion time; every engine also has durable checkpoints.
@MainActor
final class UploadBackgroundProcessing {
    private var task: BGTask?
    private var requested = false
    private var registered = false
    private var submission: Task<Void, Never>?
    private var fallback: UIBackgroundTaskIdentifier = .invalid
    private var expiration: (() -> Void)?
    private var reportedFile: String?
    private var identifier: String { (Bundle.main.bundleIdentifier ?? "com.iscribr.app") + ".transcription.queue" }
    private(set) var message = ""
    var hasExecution: Bool { task != nil || fallback != .invalid }
    var continuedTaskActive: Bool { task != nil }

    func begin(title: String, jobs: Int, expiration: @escaping () -> Void) {
        guard !ProcessInfo.processInfo.isiOSAppOnMac else { return }
        self.expiration = expiration
        guard !requested, UIApplication.shared.applicationState == .active else { return }
        if #available(iOS 26.0, *) {
            if !registered {
                registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { [weak self] task in
                    Task { @MainActor in self?.accept(task, jobs: jobs) }
                }
            }
            guard registered else { limitedTime(); message = "Background processing couldn't be registered. Progress is saved as it completes."; return }
            let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: "Transcribing in iScribr", subtitle: title)
            request.strategy = .queue
            requested = true; message = "Requesting background processing…"
            submission = Task { [weak self] in
                do {
                    if #available(iOS 27.0, *) { try await BGTaskScheduler.shared.submitTaskRequest(request) }
                    else { try await Task.detached(priority: .userInitiated) { try BGTaskScheduler.shared.submit(request) }.value }
                } catch is CancellationError {
                } catch {
                    guard let self, self.requested else { return }
                    self.requested = false
                    self.message = "iOS couldn't start background processing. Completed sections are saved."
                    self.limitedTime()
                }
            }
        } else { limitedTime(); message = "This iOS version offers limited background time. Completed sections are saved." }
    }
    private func accept(_ incoming: BGTask, jobs: Int) {
        guard requested else { incoming.setTaskCompleted(success: false); return }
        task = incoming
        if fallback != .invalid { UIApplication.shared.endBackgroundTask(fallback); fallback = .invalid }
        message = "Continues in the background"
        if #available(iOS 26.0, *), let continued = incoming as? BGContinuedProcessingTask {
            continued.progress.totalUnitCount = Int64(max(1, jobs) * 1000)
            continued.progress.completedUnitCount = 0
        }
        incoming.expirationHandler = { [weak self] in
            Task { @MainActor in
                self?.expiration?()
                self?.finish(success: false)
            }
        }
    }
    func report(file: String, fraction: Double, completed: Int, remaining: Int) {
        if #available(iOS 26.0, *), let continued = task as? BGContinuedProcessingTask {
            let total = Int64(max(1, completed + remaining) * 1000)
            if total > continued.progress.totalUnitCount { continued.progress.totalUnitCount = total }
            let units = Int64(completed * 1000) + Int64(max(0, min(1, fraction)) * 1000)
            let progress = min(units, continued.progress.totalUnitCount)
            if progress > continued.progress.completedUnitCount { continued.progress.completedUnitCount = progress }
            if reportedFile != file {
                continued.updateTitle("Transcribing in iScribr", subtitle: file)
                reportedFile = file
            }
        }
    }
    func finish(success: Bool) {
        if let task {
            if success, #available(iOS 26.0, *), let continued = task as? BGContinuedProcessingTask { continued.progress.completedUnitCount = continued.progress.totalUnitCount }
            task.setTaskCompleted(success: success)
        } else if requested { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
        submission?.cancel(); submission = nil
        task = nil; requested = false; reportedFile = nil
        if fallback != .invalid { UIApplication.shared.endBackgroundTask(fallback); fallback = .invalid }
    }
    private func limitedTime() {
        guard fallback == .invalid else { return }
        fallback = UIApplication.shared.beginBackgroundTask(withName: "Transcribe uploaded files") { [weak self] in
            Task { @MainActor in self?.expiration?(); self?.finish(success: false) }
        }
    }
}
