import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
let NSURLSessionDownloadTaskResumeData = "NSURLSessionResumeData"
#endif

// No network access. Exercise the real coordinator with deterministic URLSession events.
final class TestDownload: URLSessionDownloadTask, @unchecked Sendable {
    let request: URLRequest
    let number: Int
    var status = 200
    var range: String?
    var stopped = false
    var started = false
    init(_ request: URLRequest, _ number: Int) {
        self.request = request
        self.number = number
        super.init()
    }
    override var taskIdentifier: Int { number }
    override var originalRequest: URLRequest? { request }
    override var response: URLResponse? {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: range.map { ["Content-Range": $0] })
    }
    override func resume() { started = true }
    override func cancel() { stopped = true }
}

final class TestDownloadSession: URLSession, @unchecked Sendable {
    var downloads = [TestDownload]()
    init() { super.init(configuration: .ephemeral) }
    override func getAllTasks(completionHandler: @escaping @Sendable ([URLSessionTask]) -> Void) {
        completionHandler(downloads)
    }
    override func downloadTask(with request: URLRequest) -> URLSessionDownloadTask {
        let task = TestDownload(request, downloads.count + 1)
        downloads.append(task)
        return task
    }
}

struct ModelAsset: Sendable {
    let role, path: String
    let url: URL
    let size: Int64
    let checksum, checksumType: String
}
struct ModelSpec: Encodable {
    let id, title, family: String
    let live: Bool
    let detail: String
    let featureDim: Int
    let arch: Int?
    let source: URL
    let license: String
    let files: [ModelAsset]
    let neuralEngineFiles: [ModelAsset]?
    var receipt: String { files.map { $0.path + $0.checksum }.joined(separator: "\n") }
    enum CodingKeys: CodingKey { case id, title }
}
struct CaptionModel: Codable, Equatable, Sendable {
    let id: String
    var isLinked: Bool { id.hasPrefix("linked-") }
    var isSupported: Bool { true }
    var spec: ModelSpec? {
        let url = URL(string: "https://example.invalid/model")!
        let assets = ["a", "sub/b"].map { ModelAsset(role: $0, path: $0, url: url, size: 2, checksum: "ok", checksumType: "test") }
        return ModelSpec(id: id, title: id, family: "test", live: false, detail: "", featureDim: 0, arch: nil,
                         source: url, license: "", files: assets, neuralEngineFiles: assets)
    }
}
enum ModelCatalog {
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    static func directory(_ model: CaptionModel) -> URL { root.appendingPathComponent(model.id) }
    static func neuralEngineDirectory(_ model: CaptionModel) -> URL { directory(model).appendingPathComponent("neural") }
    static func installed(_ model: CaptionModel) -> Bool {
        FileManager.default.fileExists(atPath: directory(model).appendingPathComponent("installed.txt").path)
    }
    static func neuralEngineInstalled(_ model: CaptionModel) -> Bool {
        FileManager.default.fileExists(atPath: neuralEngineDirectory(model).path)
    }
}
enum GGUFSpeechRecognizer {
    static func backend(for file: URL) throws -> String {
        guard try Data(contentsOf: file) == Data("ok".utf8) else { throw URLError(.cannotDecodeContentData) }
        return "test"
    }
}
@MainActor
final class ModelLibrary {
    typealias Job = BackgroundModelDownloads.Job
    var pending = [Job]()
    var failed = [CaptionModel]()
    var fraction = 0.0
    func syncDownloads(_ jobs: [Job]) { pending = jobs }
    func downloadFinished(_ job: Job, error: Error?) { if error != nil { failed.append(job.model) } }
    func downloadProgress(_ job: Job, fraction: Double) { self.fraction = fraction }
    func downloadVerifying(_ job: Job) {}
    func report(_ text: String) { fatalError(text) }
    nonisolated static func unpackIfNeeded(_ spec: ModelSpec, in folder: URL) throws {
        if spec.id == "brokenArchive" { throw URLError(.cannotDecodeContentData) }
    }
    nonisolated static func verify(_ file: URL, asset: ModelAsset) throws {
        guard try Data(contentsOf: file) == Data(asset.checksum.utf8) else { throw URLError(.cannotDecodeContentData) }
    }
}

@main
struct ModelDownloadTests {
    @MainActor static func main() async throws {
        let root = ModelCatalog.root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = CaptionModel(id: "first"), second = CaptionModel(id: "second")
        let lib = ModelLibrary()
        let original = BackgroundModelDownloads()
        original.connect(lib)
        try original.enqueue(.init(first))
        try original.enqueue(.init(first))
        try original.enqueue(.init(second))
        for _ in 0..<100 where original.session.downloads.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        precondition(lib.pending.count == 2 && original.session.downloads.count == 2)
        let a = original.session.downloads[0], b = original.session.downloads[1]
        precondition(a.started && b.started)
        func complete(_ owner: BackgroundModelDownloads, _ task: TestDownload, _ value: String = "ok") throws {
            let file = root.appendingPathComponent(UUID().uuidString)
            try Data(value.utf8).write(to: file)
            owner.urlSession(owner.session, downloadTask: task, didFinishDownloadingTo: file)
            owner.urlSession(owner.session, task: task, didCompleteWithError: nil)
        }
        try complete(original, a)
        precondition(!ModelCatalog.installed(first))
        let restored = BackgroundModelDownloads()
        restored.session.downloads = [b]
        lib.fraction = 0
        restored.connect(lib)
        for _ in 0..<100 where lib.fraction == 0 { try await Task.sleep(for: .milliseconds(10)) }
        precondition(lib.pending.map(\.model) == [first, second])
        precondition(restored.session.downloads.count == 1 && lib.fraction == 0.5)
        var wakes = 0
        restored.handleEvents { wakes += 1 }
        b.status = 206
        b.range = "bytes 1-1/2"
        try complete(restored, b)
        restored.urlSessionDidFinishEvents(forBackgroundURLSession: restored.session)
        precondition(wakes == 0)
        for _ in 0..<100 where wakes == 0 { try await Task.sleep(for: .milliseconds(10)) }
        precondition(wakes == 1 && ModelCatalog.installed(first) && !ModelCatalog.installed(second))
        precondition(restored.session.downloads.count == 3 && lib.pending.map(\.model) == [second])
        print("PASS resume staged assets, reconnect, progress, deduplication, verify before wake completion and queue advance")
        let old = restored.session.downloads[1]
        restored.cancel(second)
        precondition(old.stopped && lib.pending.isEmpty)
        try restored.enqueue(.init(second))
        try complete(restored, old)
        let current = restored.session.downloads[3]
        restored.urlSession(restored.session, task: current, didCompleteWithError: URLError(.networkConnectionLost))
        precondition(restored.session.downloads.count == 6 && restored.session.downloads[5].started)
        try complete(restored, restored.session.downloads[5], "no")
        try complete(restored, restored.session.downloads[4])
        for _ in 0..<100 where !lib.pending.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        precondition(lib.failed == [second, second] && !ModelCatalog.installed(second))
        print("PASS cancellation, stale callback, transient retry and corrupt asset rejection")
        try restored.enqueue(.init(first, neural: true))
        let rejected = restored.session.downloads.last!
        rejected.status = 403
        try complete(restored, rejected)
        precondition(!ModelCatalog.neuralEngineInstalled(first) && ModelCatalog.installed(first))
        let linked = CaptionModel(id: "linked-example")
        try restored.enqueue(.init(linked, link: URL(string: "https://example.invalid/custom"), title: "Custom"))
        try complete(restored, restored.session.downloads.last!)
        for _ in 0..<100 where !lib.pending.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        precondition(ModelCatalog.installed(linked))
        print("PASS optional download failure preserves main model and linked import installs")
        try restored.enqueue(.init(second))
        try complete(restored, restored.session.downloads.suffix(2).first!)
        let relaunched = BackgroundModelDownloads()
        relaunched.connect(lib)
        for _ in 0..<100 where relaunched.session.downloads.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        precondition(relaunched.session.downloads.count == 1 && lib.fraction == 0.5)
        let remaining = relaunched.session.downloads[0]
        remaining.status = 206
        remaining.range = "bytes 0-1/10"
        try complete(relaunched, remaining)
        precondition(!ModelCatalog.installed(second) && lib.pending.isEmpty)
        try relaunched.enqueue(.init(second))
        try relaunched.enqueue(.init(first, neural: true))
        let count = relaunched.session.downloads.count
        relaunched.reset()
        precondition(lib.pending.isEmpty && relaunched.session.downloads.count == count)
        print("PASS reschedule only missing files, reject incomplete ranges and reset without starting queued work")

        let optional = BackgroundModelDownloads()
        optional.connect(lib)
        try optional.enqueue(.init(first, neural: true))
        for _ in 0..<100 where optional.session.downloads.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        precondition(optional.session.downloads.count == 2)
        for asset in optional.session.downloads { try complete(optional, asset) }
        for _ in 0..<100 where !lib.pending.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        precondition(ModelCatalog.neuralEngineInstalled(first) && ModelCatalog.installed(first))
        precondition(FileManager.default.fileExists(atPath: ModelCatalog.neuralEngineDirectory(first).appendingPathComponent("sub/b").path))
        print("PASS optional nested model files install independently of the original model")
        let broken = CaptionModel(id: "brokenArchive")
        try optional.enqueue(.init(broken))
        for asset in optional.session.downloads.suffix(2) { try complete(optional, asset) }
        for _ in 0..<100 where !lib.pending.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        precondition(lib.failed.last == broken && !ModelCatalog.installed(broken))
        print("PASS failed archive expansion cannot publish an installation receipt")
    }
}
