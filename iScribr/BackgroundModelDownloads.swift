#if os(iOS) || MODEL_DOWNLOAD_TESTS
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The app delegate owns one session. URLs and model names never go in task descriptions.
/// Only the main delegate queue mutates the queue or publishes installation results.
@MainActor
final class BackgroundModelDownloads: NSObject, URLSessionDownloadDelegate {
    static let shared = BackgroundModelDownloads()
    static let identifier = (Bundle.main.bundleIdentifier ?? "com.iscribr.app") + ".models.v1"

    struct Job: Codable, Sendable {
        let id: UUID
        let model: CaptionModel
        let neural: Bool
        let link: URL?
        let title: String?
        let receipt: String

        init(_ model: CaptionModel, neural: Bool = false, link: URL? = nil, title: String? = nil) {
            id = UUID()
            self.model = model
            self.neural = neural
            self.link = link
            self.title = title
            receipt = Self.signature(model, neural: neural)
        }

        private static func signature(_ model: CaptionModel, neural: Bool) -> String {
            if model.isLinked { return "" }
            let files = neural ? model.spec?.neuralEngineFiles : model.spec?.files
            return files?.map { $0.path + $0.checksum }.joined(separator: "\n") ?? ""
        }

        var needed: Bool {
            if model.isLinked { return link != nil && title != nil && !ModelCatalog.installed(model) }
            guard model.isSupported, !receipt.isEmpty, receipt == Self.signature(model, neural: neural) else { return false }
            return neural ? ModelCatalog.installed(model) && !ModelCatalog.neuralEngineInstalled(model)
                          : !ModelCatalog.installed(model)
        }

        var files: [ModelAsset] {
            if let link { return [ModelAsset(role: "model", path: "model.gguf", url: link, size: 0, checksum: "", checksumType: "none")] }
            return (neural ? model.spec?.neuralEngineFiles : model.spec?.files) ?? []
        }

        var folder: URL { ModelCatalog.root.appendingPathComponent(".transfer-" + id.uuidString, isDirectory: true) }
        var destination: URL { neural ? ModelCatalog.neuralEngineDirectory(model) : ModelCatalog.directory(model) }
        func key(_ index: Int) -> String { "\(id.uuidString)/\(index)" }
    }

    private weak var library: ModelLibrary?
    private var jobs: [Job] = []
    private var journal: URL { ModelCatalog.root.appendingPathComponent(".downloadQueue.json") }
    private var active: Job? { jobs.first }
    private var files: [ModelAsset] = []
    private var tasks: [String: URLSessionDownloadTask] = [:]
    private var received: [String: Int64] = [:]
    private var retries: [String: Int] = [:]
    private var reconnecting = true
    private var checking: Task<Void, Never>?
    private var eventsFinished = false
    private var wakeCompletion: (() -> Void)?
    private let manager = FileManager.default
    #if MODEL_DOWNLOAD_TESTS
    let session = TestDownloadSession()
    #else
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.httpMaximumConnectionsPerHost = 3
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()
    #endif

    func connect(_ library: ModelLibrary) {
        guard self.library == nil else { return }
        self.library = library
        do {
            if manager.fileExists(atPath: journal.path) {
                let saved = try JSONDecoder().decode([Job].self, from: Data(contentsOf: journal))
                jobs = saved.filter(\.needed)
                if jobs.count != saved.count { try persist(jobs) }
            }
            let keep = Set(jobs.map { $0.folder.lastPathComponent })
            for item in try manager.contentsOfDirectory(at: ModelCatalog.root, includingPropertiesForKeys: nil)
                where item.lastPathComponent.hasPrefix(".transfer-") && !keep.contains(item.lastPathComponent) {
                try? manager.removeItem(at: item)
            }
        } catch {
            library.report("Could not restore model downloads: " + error.localizedDescription)
        }
        files = active?.files ?? []
        library.syncDownloads(jobs)
        session.getAllTasks { outstanding in
            DispatchQueue.main.async {
                for task in outstanding {
                    guard let download = task as? URLSessionDownloadTask, let key = task.taskDescription,
                          self.index(for: download) != nil else { task.cancel(); continue }
                    if let existing = self.tasks[key], existing.taskIdentifier != task.taskIdentifier {
                        task.cancel()
                    } else {
                        self.tasks[key] = download
                        self.received[key] = max(0, task.countOfBytesReceived)
                    }
                }
                self.reconnecting = false
                self.schedule()
                self.finishWakeIfReady()
            }
        }
    }

    func handleEvents(completion: @escaping () -> Void) {
        wakeCompletion = completion
        _ = session
        finishWakeIfReady()
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated {
            eventsFinished = true
            finishWakeIfReady()
        }
    }

    private func finishWakeIfReady() {
        guard eventsFinished, !reconnecting, checking == nil, let completion = wakeCompletion else { return }
        eventsFinished = false
        wakeCompletion = nil
        completion()
    }

    private func persist(_ pending: [Job]) throws {
        try JSONEncoder().encode(pending).write(to: journal, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func enqueue(_ job: Job) throws {
        guard !jobs.contains(where: { $0.model == job.model && $0.neural == job.neural }) else { return }
        guard job.needed else { throw CaptionError.message("This model download is unavailable.") }
        try persist(jobs + [job])
        jobs.append(job)
        library?.syncDownloads(jobs)
        if jobs.count == 1 {
            files = job.files
            schedule()
        }
    }

    func cancel(_ model: CaptionModel, neural: Bool = false) {
        guard let job = jobs.first(where: { $0.model == model && $0.neural == neural }) else { return }
        finish(job, error: CancellationError())
    }

    func reset() {
        // Remove waiting jobs first so reset never starts the next transfer.
        for job in jobs.reversed() { finish(job, error: CancellationError()) }
    }

    private func finish(_ job: Job, error: Error? = nil) {
        let current = active?.id == job.id
        guard let index = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        jobs.remove(at: index)
        if current {
            checking?.cancel()
            checking = nil
            let abandoned = tasks.values
            tasks.removeAll()
            for task in abandoned { task.cancel() }
            received.removeAll()
            retries.removeAll()
            files = active?.files ?? []
        }
        do { try persist(jobs) }
        catch { library?.report("Could not save model download queue: " + error.localizedDescription) }
        try? manager.removeItem(at: job.folder)
        library?.syncDownloads(jobs)
        library?.downloadFinished(job, error: error)
        if current && tasks.isEmpty { schedule() }
        finishWakeIfReady()
    }

    private func index(for task: URLSessionDownloadTask) -> Int? {
        guard let job = active, let key = task.taskDescription,
              let i = files.indices.first(where: { job.key($0) == key }),
              tasks[key].map({ $0.taskIdentifier == task.taskIdentifier }) ?? reconnecting else { return nil }
        return i
    }

    // Submit every asset together. A new background wake per file incurs iOS rate limiting.
    private func schedule() {
        guard !reconnecting, checking == nil, let job = active else { return }
        do {
            guard job.needed, !files.isEmpty else { throw CaptionError.message("The model changed. Please retry.") }
            try manager.createDirectory(at: job.folder, withIntermediateDirectories: true)
            var missing: Int64 = 0
            for (i, asset) in files.enumerated() {
                guard !asset.path.hasPrefix("/"), !asset.path.split(separator: "/").contains(".."),
                      asset.url.scheme?.lowercased() == "https" else { throw CaptionError.message("Invalid model manifest.") }
                let key = job.key(i)
                if manager.fileExists(atPath: job.folder.appendingPathComponent(asset.path).path) {
                    tasks.removeValue(forKey: key)?.cancel()
                    received[key] = asset.size
                } else {
                    missing += max(0, asset.size - (received[key] ?? 0))
                }
            }
            #if os(iOS)
            let space = try job.folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            let required = missing + (job.neural ? 0 : (job.model.spec?.expandedBytes ?? 0))
            guard required == 0 || space.map({ $0 > required + 50_000_000 }) ?? true else {
                throw CaptionError.message("Not enough free storage for this model. Remove an unused model first.")
            }
            #endif
            for (i, asset) in files.enumerated() {
                let key = job.key(i)
                if let existing = tasks[key] {
                    if existing.state == .suspended { existing.resume() }
                    continue
                }
                if manager.fileExists(atPath: job.folder.appendingPathComponent(asset.path).path) { continue }
                var url = asset.url
                if job.link == nil && !job.neural {
                    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw URLError(.badURL) }
                    components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "download", value: "true"),
                                                                            URLQueryItem(name: "iscribr", value: job.id.uuidString)]
                    guard let resolved = components.url else { throw URLError(.badURL) }
                    url = resolved
                }
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                request.setValue("iScribr/0.3", forHTTPHeaderField: "User-Agent")
                let task = session.downloadTask(with: request)
                task.taskDescription = key
                tasks[key] = task
                task.resume()
            }
            updateProgress()
            if tasks.isEmpty { verify(job) }
        } catch { finish(job, error: error) }
    }

    private func updateProgress(expected: Int64 = 0) {
        guard let job = active else { return }
        let total = job.link == nil ? files.reduce(Int64(0)) { $0 + $1.size } : expected
        guard total > 0 else { return }
        library?.downloadProgress(job, fraction: min(0.9999, Double(received.values.reduce(0, +)) / Double(total)))
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        MainActor.assumeIsolated {
            guard let i = index(for: downloadTask), let job = active else { return }
            tasks[job.key(i)] = downloadTask
            received[job.key(i)] = totalBytesWritten
            updateProgress(expected: totalBytesExpectedToWrite)
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        MainActor.assumeIsolated {
            guard let i = index(for: downloadTask), let job = active else { return }
            let asset = files[i]
            do {
                guard let response = downloadTask.response as? HTTPURLResponse,
                      response.url?.scheme?.lowercased() == "https" else { throw URLError(.badServerResponse) }
                // A system-resumed download can carry a final HTTP 206. URLSession
                // delivers the assembled file, which still must pass verification.
                let resumed = response.statusCode == 206 && Self.matchesRange(response, file: location)
                guard response.statusCode == 200 || resumed else {
                    throw CaptionError.message("Model server returned HTTP \(response.statusCode) for \(asset.path). Tap Download to retry.")
                }
                let dest = job.folder.appendingPathComponent(asset.path)
                try manager.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                // The system deletes location immediately on return. Keep the unverified file across launches.
                if !manager.fileExists(atPath: dest.path) { try manager.moveItem(at: location, to: dest) }
                received[job.key(i)] = asset.size
            } catch { finish(job, error: error) }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        MainActor.assumeIsolated {
            guard let download = task as? URLSessionDownloadTask, let i = index(for: download), let job = active else { return }
            let key = job.key(i)
            tasks[key] = nil
            if let error {
                // Explicit cancellation removes the job before cancelling its tasks.
                // A cancellation delivered for a still-owned job can follow a force quit.
                if let code = (error as? URLError)?.code,
                   [.networkConnectionLost, .timedOut, .notConnectedToInternet, .cannotConnectToHost,
                    .cannotFindHost, .dnsLookupFailed, .cancelled].contains(code),
                   retries[key, default: 0] < 4, let request = task.originalRequest {
                    retries[key, default: 0] += 1
                    let retry: URLSessionDownloadTask
                    if let resume = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                        retry = session.downloadTask(withResumeData: resume)
                    } else {
                        received[key] = 0
                        retry = session.downloadTask(with: request)
                    }
                    #if os(iOS)
                    retry.earliestBeginDate = Date(timeIntervalSinceNow: Double(1 << retries[key, default: 1]))
                    #endif
                    retry.taskDescription = key
                    tasks[key] = retry
                    retry.resume()
                    return
                }
                finish(job, error: error)
            } else if tasks.isEmpty && !reconnecting {
                verify(job)
            }
        }
    }

    private static func matchesRange(_ response: HTTPURLResponse, file: URL) -> Bool {
        guard let range = response.value(forHTTPHeaderField: "Content-Range"), range.hasPrefix("bytes "),
              let total = range.split(separator: "/").last.flatMap({ Int($0) }),
              let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
        return total == size
    }

    private func verify(_ job: Job) {
        library?.downloadVerifying(job)
        let assets = files
        checking = Task {
            do {
                let work = Task.detached(priority: .utility) {
                    try Self.check(job, assets: assets)
                }
                try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                try Task.checkCancellation()
                guard self.active?.id == job.id, job.needed else { throw CancellationError() }
                if manager.fileExists(atPath: job.destination.path) { try manager.removeItem(at: job.destination) }
                try manager.moveItem(at: job.folder, to: job.destination)
                finish(job)
            } catch { finish(job, error: error) }
        }
    }

    private nonisolated static func check(_ job: Job, assets: [ModelAsset]) throws {
        let receipt: String
        if let link = job.link, let title = job.title {
            let file = job.folder.appendingPathComponent("model.gguf")
            _ = try GGUFSpeechRecognizer.backend(for: file)
            let size = Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            let asset = ModelAsset(role: "model", path: "model.gguf", url: link, size: size, checksum: "", checksumType: "none")
            let spec = ModelSpec(id: job.model.id, title: title, family: "crispasr", live: false,
                                 detail: "Linked GGUF for offline file transcription.", featureDim: 0, arch: nil,
                                 source: link, license: "", files: [asset], neuralEngineFiles: nil)
            try JSONEncoder().encode(spec).write(to: job.folder.appendingPathComponent("model.json"), options: .atomic)
            receipt = spec.receipt
        } else {
            for asset in assets {
                try Task.checkCancellation()
                try ModelLibrary.verify(job.folder.appendingPathComponent(asset.path), asset: asset)
            }
            if !job.neural, let spec = job.model.spec {
                try ModelLibrary.unpackIfNeeded(spec, in: job.folder)
            }
            receipt = job.receipt
        }
        if !job.neural {
            try receipt.write(to: job.folder.appendingPathComponent("installed.txt"), atomically: true, encoding: .utf8)
        }
    }
}
#endif
