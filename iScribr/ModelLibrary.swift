import Foundation
import Compression
import CryptoKit
import SwiftUI
#if os(iOS)
import UIKit
#endif

@MainActor
enum DisplaySleep {
    enum Reason {
        case modelDownload, recording, modelSmokeTest
    }

    private static var reasons: Set<Reason> = []
    #if os(macOS)
    private static var activity: NSObjectProtocol?
    #endif

    static func prevent(_ reason: Reason, while active: Bool) {
        let wasPreventingSleep = !reasons.isEmpty
        if active { reasons.insert(reason) }
        else { reasons.remove(reason) }
        let preventsSleep = !reasons.isEmpty
        guard preventsSleep != wasPreventingSleep else { return }

        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = preventsSleep
        #elseif os(macOS)
        if preventsSleep {
            activity = ProcessInfo.processInfo.beginActivity(options: .idleDisplaySleepDisabled, reason: "Downloading a model")
        } else if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        #endif
    }
}

// Weights are optional, versioned downloads. Inference never makes network requests.
struct CaptionModel: RawRepresentable, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    let rawValue: String

    private init(id: String) { rawValue = id }

    init?(rawValue: String) {
        if let model = Self.builtInByID[rawValue] {
            self = model
        } else if rawValue.hasPrefix("linked-"), let id = UUID(uuidString: String(rawValue.dropFirst(7))), rawValue == "linked-" + id.uuidString {
            self.init(id: rawValue)
        } else {
            return nil
        }
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        let id = try value.decode(String.self)
        guard let model = Self(rawValue: id) else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unknown model ID: " + id)
        }
        self = model
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(rawValue)
    }

    static func linked(_ id: UUID) -> Self { Self(id: "linked-" + id.uuidString) }
    var isLinked: Bool { rawValue.hasPrefix("linked-") }

    static let zipformer = Self(id: "zipformer")
    static let apple = Self(id: "apple")
    static let moonshineSmall = Self(id: "moonshineSmall")
    static let moonshineMedium = Self(id: "moonshineMedium")
    static let moonshineTiny = Self(id: "moonshineTiny")
    static let parakeetEOU = Self(id: "parakeetEOU")
    static let zipformerKroko = Self(id: "zipformerKroko")
    static let fastConformer = Self(id: "fastConformer")
    static let fastConformerCTC = Self(id: "fastConformerCTC")
    static let nemotron = Self(id: "nemotron")
    static let parakeet110 = Self(id: "parakeet110")
    static let parakeetUnified = Self(id: "parakeetUnified")
    static let parakeetUnifiedLive = Self(id: "parakeetUnifiedLive")
    static let parakeetUnifiedNative = Self(id: "parakeetUnifiedNative")
    static let nemotron35Fast = Self(id: "nemotron35Fast")
    static let phonon2 = Self(id: "phonon2")
    static let ribbon1 = Self(id: "ribbon1")
    static let voxNexus = Self(id: "voxNexus")
    static let qwenLarge = Self(id: "qwenLarge")
    static let voxtralRealtime = Self(id: "voxtralRealtime")
    static let parakeetUltra = Self(id: "parakeetUltra")
    static let parakeetV2 = Self(id: "parakeetV2")
    static let trelis = Self(id: "trelis")
    static let graniteTurbo = Self(id: "graniteTurbo")
    static let nemotron35 = Self(id: "nemotron35")
    static let xasr = Self(id: "xasr")
    static let nemotronUnified = Self(id: "nemotronUnified")
    static let parakeetV3 = Self(id: "parakeetV3")
    static let parakeetRedux = Self(id: "parakeetRedux")
    static let senseVoice = Self(id: "senseVoice")
    static let qwen = Self(id: "qwen")
    static let notesAI = Self(id: "notesAI")
    static let notesQwenSmall = Self(id: "notesQwenSmall")
    static let notesQwenLarge = Self(id: "notesQwenLarge")
    static let speakers = Self(id: "speakers")
    static let whisperTiny = Self(id: "whisperTiny")
    static let whisperBase = Self(id: "whisperBase")
    static let whisperBaseFull = Self(id: "whisperBaseFull")
    static let whisperSmall = Self(id: "whisperSmall")
    static let whisperMedium = Self(id: "whisperMedium")
    static let whisperLarge = Self(id: "whisperLarge")
    static let whisperTurbo = Self(id: "whisperTurbo")
    static let distilSmall = Self(id: "distilSmall")
    static let cohereTranscribe2 = Self(id: "cohereTranscribe2")
    static let cohereTranscribe2Nano = Self(id: "cohereTranscribe2Nano")

    private static let builtIn: [Self] = [
        .zipformer, .apple, .moonshineSmall, .moonshineMedium, .moonshineTiny,
        .parakeetEOU, .zipformerKroko, .fastConformer, .fastConformerCTC, .nemotron,
        .phonon2, .ribbon1, .voxNexus, .qwenLarge, .voxtralRealtime,
        .parakeetUnifiedLive, .parakeetUnifiedNative, .nemotron35Fast, .parakeetUltra,
        .parakeet110, .parakeetUnified, .parakeetV2, .parakeetV3, .parakeetRedux, .nemotronUnified, .xasr, .trelis, .graniteTurbo, .nemotron35,
        .senseVoice, .qwen, .notesAI, .notesQwenSmall, .notesQwenLarge,
        .speakers, .whisperTiny, .whisperBase, .whisperBaseFull, .whisperSmall,
        .whisperMedium, .whisperLarge, .whisperTurbo, .distilSmall, .cohereTranscribe2,
        .cohereTranscribe2Nano
    ]
    private static let builtInByID = Dictionary(uniqueKeysWithValues: builtIn.map { ($0.id, $0) })
    static var allCases: [Self] { builtIn + ModelCatalog.linkedModels }

    var id: String { rawValue }

    var personalRatingKey: String {
        // Linked models get a new UUID on each import. Remember the source without storing the URL in preferences.
        if isLinked, let source = spec?.source {
            let digest = SHA256.hash(data: Data(source.absoluteString.utf8))
            return "personalModelRating-linked-" + Data(digest).base64EncodedString()
        }
        return "personalModelRating-" + id
    }

    var spec: ModelSpec? {
        if isLinked { return ModelCatalog.linkedSpec(self) }
        guard let original = ModelCatalog.specs[rawValue], let alternative = ModelCatalog.specs[rawValue + "CoreML"],
              #available(iOS 17, macOS 14, *) else { return ModelCatalog.specs[rawValue] }
        // Keep the installed format and its checkpoint receipt across OS updates.
        // Only a fresh download selects a variant based on hardware.
        let root = ModelCatalog.directory(self)
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("installed.txt").path) {
            return FileManager.default.fileExists(atPath: root.appendingPathComponent(alternative.files[0].path).path)
                ? alternative : original
        }
        return HardwareMonitor.neural ? alternative : original
    }
    var supportsSecondPass: Bool {
        guard isSupported, !isLinked, let family = spec?.family else { return false }
        return ["waveformCTC", "whisper", "offlineTransducer", "zipformerOffline", "tdtCoreML", "unifiedCoreML", "offlineCTC"].contains(family)
    }
    var usesSeparateEncoder: Bool { self == .phonon2 || self == .ribbon1 }
    var preparesLiveEncoder: Bool { usesSeparateEncoder || self == .parakeetUnifiedNative }
    var usesCoreMLTransducer: Bool { spec?.family == "tdtCoreML" || spec?.family == "unifiedCoreML" }
    var title: String { self == .zipformer ? "Zipformer · original" : self == .apple ? "Apple Speech" : spec?.title ?? rawValue }
    var details: String { self == .apple ? "On-device only. Requires Apple's installed English language resources." : spec?.detail ?? "" }
    var isLive: Bool { self == .zipformer || self == .apple || spec?.live == true }
    var isSupported: Bool {
        if self == .phonon2 {
            if #available(iOS 18, macOS 15, *) { return true }
            return false
        }
        if self == .parakeetEOU || self == .parakeetUnifiedNative || self == .nemotronUnified || self == .nemotron35 || self == .ribbon1 {
            if #available(iOS 17, macOS 14, *) { return true }
            return false
        }
        return true
    }
    var usesSentenceCase: Bool { self == .zipformer || [.fastConformer, .fastConformerCTC, .nemotron, .parakeetEOU].contains(self) }
    var isNotesAI: Bool { self == .notesAI || self == .notesQwenSmall || self == .notesQwenLarge }
    var isSpeechModel: Bool { !isNotesAI && self != .speakers }
    var canTranscribeFiles: Bool { isSpeechModel && isSupported && (!isLinked || spec != nil) }
    static let recommendedForLive: [CaptionModel] = [.fastConformer, .moonshineTiny]
    static let recommendedForFiles: [CaptionModel] = [.fastConformer, .whisperSmall, .whisperLarge, .moonshineTiny]
    var transcriptionDescription: String {
        switch self {
        case .fastConformer: return "Really fast, but not hyper accurate"
        case .whisperBase, .whisperBaseFull: return "Good accuracy, but not the fastest."
        case .whisperSmall, .distilSmall: return "Better accuracy, but not the fastest."
        case .whisperMedium: return "Amazing accuracy, but not the fastest."
        case .whisperLarge, .whisperTurbo: return "Incredible accuracy, but not the fastest."
        case .whisperTiny: return "A small, quick Whisper model with basic accuracy."
        case .moonshineTiny, .moonshineSmall, .moonshineMedium: return "Fast transcription with a small download."
        default: return details
        }
    }
    var sizeLabel: String {
        if self == .apple { return "N/A" }
        let bytes = Double(spec?.bytes ?? 0)
        let unit = bytes >= 1_000_000_000 ? "GB" : "MB"
        let value = bytes / (unit == "GB" ? 1_000_000_000 : 1_000_000)
        return value.formatted(.number.precision(.fractionLength(0))) + " " + unit
    }
}

struct ModelAsset: Codable, Sendable {
    let role: String
    let path: String
    let url: URL
    let size: Int64
    let checksum: String
    let checksumType: String
}
struct ModelSpec: Codable, Sendable {
    let id: String
    let title: String
    let family: String
    let live: Bool
    let detail: String
    let featureDim: Int32
    let arch: UInt32?
    let source: URL
    let license: String
    let files: [ModelAsset]
    let neuralEngineFiles: [ModelAsset]?
    // Precomputed ranges in a checksum-pinned, raw DEFLATE ZIP. Never use
    // paths or expansion sizes supplied by the downloaded archive.
    struct Member: Codable, Sendable {
        let path: String
        let offset: UInt64
        let compressed: Int
        let size: Int
        let checksum: String
    }
    var archiveMembers: [Member]?
    var expandedBytes: Int64 { archiveMembers?.reduce(Int64(0)) { $0 + Int64($1.size) } ?? 0 }
    var bytes: Int64 { files.reduce(0) { $0 + $1.size } }
    var receipt: String { files.map { $0.path + $0.checksum }.joined(separator: "\n") }
}
enum ModelCatalog {
    static let specs: [String: ModelSpec] = {
        guard let url = Bundle.main.url(forResource: "ModelCatalog", withExtension: "json"),
              let data = try? Data(contentsOf: url), let specs = try? JSONDecoder().decode([ModelSpec].self, from: data) else { return [:] }
        return Dictionary(uniqueKeysWithValues: specs.map { ($0.id, $0) })
    }()
    static var root: URL { AppStoragePaths.directory.appendingPathComponent("Models", isDirectory: true) }
    static func directory(_ model: CaptionModel) -> URL { root.appendingPathComponent(model.rawValue, isDirectory: true) }
    static var linkedModels: [CaptionModel] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder in
            guard let model = CaptionModel(rawValue: folder.lastPathComponent), model.isLinked, installed(model) else { return nil }
            return model
        }
    }

    static func linkedSpec(_ model: CaptionModel) -> ModelSpec? {
        let url = directory(model).appendingPathComponent("model.json")
        guard let data = try? Data(contentsOf: url),
              let spec = try? JSONDecoder().decode(ModelSpec.self, from: data), spec.id == model.id else { return nil }
        return spec
    }

    static func installed(_ model: CaptionModel) -> Bool {
        if model == .apple { return true }
        guard let spec = model.spec,
              (try? String(contentsOf: directory(model).appendingPathComponent("installed.txt"), encoding: .utf8)) == spec.receipt else { return false }
        if let members = spec.archiveMembers {
            return !members.isEmpty && members.allSatisfy { member in
                let url = directory(model).appendingPathComponent(member.path)
                return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == member.size
            }
        }
        return spec.files.allSatisfy { asset in
            let url = directory(model).appendingPathComponent(asset.path)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            return size == Int(asset.size)
        }
    }
    static var supportsGraniteEncoder: Bool {
        if #available(iOS 18, macOS 15, *) {
            return HardwareMonitor.neural && Bundle.main.url(forResource: "GraniteEncoder", withExtension: "graph") != nil
        }
        return false
    }

    static func neuralEngineDirectory(_ model: CaptionModel) -> URL {
        directory(model).appendingPathComponent("NeuralEngine", isDirectory: true)
    }

    static func neuralEngineInstalled(_ model: CaptionModel) -> Bool {
        guard let assets = model.spec?.neuralEngineFiles, !assets.isEmpty else { return false }
        let folder = neuralEngineDirectory(model)
        return assets.allSatisfy { asset in
            let size = (try? folder.appendingPathComponent(asset.path).resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            return size == Int(asset.size)
        }
    }
    static func file(_ model: CaptionModel, role: String) throws -> URL {
        guard installed(model), let asset = model.spec?.files.first(where: { $0.role == role }) else {
            throw CaptionError.message("Download \(model.title) in Settings → Models before using it.")
        }
        return directory(model).appendingPathComponent(asset.path)
    }
}

#if !os(iOS)
private final class ModelDownloadTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let destination: URL
    private let asset: ModelAsset
    private let offset: Int64
    private let update: @Sendable (Int64) -> Void
    private let completion: CheckedContinuation<Void, Error>
    // URLSession delivers delegate callbacks on its serial delegate queue.
    private var file: FileHandle?
    private var bytesWritten: Int64 = 0
    private var transferError: Error?

    init(destination: URL, asset: ModelAsset, offset: Int64, update: @escaping @Sendable (Int64) -> Void, completion: CheckedContinuation<Void, Error>) {
        self.destination = destination
        self.asset = asset
        self.offset = offset
        self.update = update
        self.completion = completion
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            switch response.statusCode {
            case 200:
                // Servers that ignore Range send the whole file. Replace the partial copy.
                bytesWritten = 0
            case 206:
                let expected = "bytes \(offset)-\(asset.size - 1)/\(asset.size)"
                guard offset > 0, response.value(forHTTPHeaderField: "Content-Range") == expected else {
                    throw URLError(.badServerResponse)
                }
                bytesWritten = offset
            default:
                throw CaptionError.message("\(asset.url.host ?? "Model server") returned HTTP \(response.statusCode) for \(asset.path). Tap Download to retry.")
            }
            let length = response.expectedContentLength
            guard length < 0 || length == asset.size - bytesWritten else { throw URLError(.badServerResponse) }
            let handle = try FileHandle(forWritingTo: destination)
            file = handle
            if bytesWritten == 0 { try handle.truncate(atOffset: 0) }
            try handle.seek(toOffset: UInt64(bytesWritten))
            completionHandler(.allow)
        } catch {
            transferError = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let file, transferError == nil else { return }
        do {
            guard Int64(data.count) <= asset.size - bytesWritten else { throw URLError(.badServerResponse) }
            try file.write(contentsOf: data)
            bytesWritten += Int64(data.count)
            update(bytesWritten)
        } catch {
            transferError = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        do { try file?.close() }
        catch { transferError = transferError ?? error }
        file = nil
        session.finishTasksAndInvalidate()
        if let error = transferError ?? error { completion.resume(throwing: error) }
        else if bytesWritten == asset.size { completion.resume() }
        else { completion.resume(throwing: URLError(.networkConnectionLost)) }
    }
}
private final class LinkedModelDownloadTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let update: @Sendable (Double) -> Void
    private let completion: CheckedContinuation<Void, Error>
    // URLSession delivers these callbacks on its serial delegate queue.
    private var expectedSize: Int64?
    private var lastProgress = 0.0
    private var result: Result<Void, Error>?

    init(destination: URL, update: @escaping @Sendable (Double) -> Void, completion: CheckedContinuation<Void, Error>) {
        self.destination = destination
        self.update = update
        self.completion = completion
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        result = Result {
            guard let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 200,
                  response.url?.scheme?.lowercased() == "https" else {
                throw CaptionError.message("That link did not return a downloadable GGUF file.")
            }
            try FileManager.default.moveItem(at: location, to: destination)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let size = expectedSize ?? totalBytesExpectedToWrite
        guard size > 0 else { return }
        let fraction = min(0.99, Double(totalBytesWritten) / Double(size))
        guard fraction - lastProgress >= 0.005 else { return }
        lastProgress = fraction
        update(fraction)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if response.url?.host == "huggingface.co", let size = response.value(forHTTPHeaderField: "X-Linked-Size").flatMap(Int64.init), size > 0 {
            expectedSize = size
        }
        completionHandler(request.url?.scheme?.lowercased() == "https" ? request : nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        if let error { completion.resume(throwing: error) }
        else { completion.resume(with: result ?? .failure(URLError(.badServerResponse))) }
    }
}

#endif
@MainActor
final class ModelLibrary: ObservableObject {
    @Published private(set) var downloading: CaptionModel?
    @Published private(set) var progress = 0.0
    @Published private(set) var message = ""
    @Published private(set) var revision = 0
    @Published var issue: String?
    func notice(_ text: String) { message = text }
    func report(_ reason: String) { message = reason; issue = reason }
    @Published private(set) var queued: [CaptionModel] = []
    private var requests: [CaptionModel: [(UUID, @MainActor (Bool) -> Void)]] = [:]
#if os(iOS)
    private var linkedCompletion: CheckedContinuation<CaptionModel, Error>?
    private var linkedID: CaptionModel?
#else
    private var task: Task<Void, Never>?
    private var linkedImport: Task<CaptionModel, Error>?
    private var linkedImportID: String?
#endif
    @Published private(set) var importingLinkedModel = false
    @Published private(set) var linkedModelProgress: Double?
    @Published private(set) var linkedModelStatus = ""

    func importLinkedModel(name: String, address: String) async throws -> CaptionModel {
#if os(iOS)
        guard downloading == nil, queued.isEmpty, !importingLinkedModel else {
            throw CaptionError.message("Wait for the current model download to finish.")
        }
#else
        guard task == nil, linkedImport == nil else {
            throw CaptionError.message("Wait for the current model download to finish.")
        }
#endif
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw CaptionError.message("Enter a model name.") }
        guard var link = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              link.scheme?.lowercased() == "https", link.host != nil, link.user == nil, link.password == nil else {
            throw CaptionError.message("Enter a direct HTTPS download link for the GGUF file.")
        }
        if link.host?.lowercased() == "huggingface.co",
           let blob = link.percentEncodedPath.range(of: "/blob/"), link.path.hasSuffix(".gguf") {
            link.percentEncodedPath.replaceSubrange(blob, with: "/resolve/")
        }
        guard let url = link.url else { throw CaptionError.message("The GGUF link is invalid.") }
        let model = CaptionModel.linked(UUID())
#if os(iOS)
        return try await withCheckedThrowingContinuation { continuation in
            linkedCompletion = continuation
            do { try BackgroundModelDownloads.shared.enqueue(.init(model, link: url, title: title)) }
            catch { linkedCompletion = nil; continuation.resume(throwing: error) }
        }
#else
        return try await importForeground(model, title: title, url: url)
#endif
    }

#if !os(iOS)
    private func importForeground(_ model: CaptionModel, title: String, url: URL) async throws -> CaptionModel {
        let staging = ModelCatalog.root.appendingPathComponent(".download-" + model.id, isDirectory: true)
        linkedImportID = model.id
        importingLinkedModel = true
        linkedModelProgress = nil
        linkedModelStatus = "Downloading model…"
        DisplaySleep.prevent(.modelDownload, while: true)
        defer {
            linkedImport = nil
            linkedImportID = nil
            importingLinkedModel = false
            linkedModelProgress = nil
            try? FileManager.default.removeItem(at: staging)
            startNextDownload()
        }

        let operation = Task { [self] in
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            let path = "model.gguf"
            let file = staging.appendingPathComponent(path)
            try await downloadLinkedModel(from: url, to: file) { [weak self] fraction in
                Task { @MainActor in
                    guard let self, self.linkedImportID == model.id, self.linkedModelStatus == "Downloading model…" else { return }
                    self.linkedModelProgress = fraction
                }
            }
            try Task.checkCancellation()
            linkedModelStatus = "Checking model compatibility…"
            linkedModelProgress = nil
            let size = try await Task.detached {
                _ = try GGUFSpeechRecognizer.backend(for: file)
                return Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            }.value
            try Task.checkCancellation()
            let asset = ModelAsset(role: "model", path: path, url: url, size: size, checksum: "", checksumType: "none")
            let spec = ModelSpec(id: model.id, title: title, family: "crispasr", live: false,
                                 detail: "Linked GGUF for offline file transcription.", featureDim: 0, arch: nil,
                                 source: url, license: "", files: [asset], neuralEngineFiles: nil)
            try JSONEncoder().encode(spec).write(to: staging.appendingPathComponent("model.json"), options: .atomic)
            try spec.receipt.write(to: staging.appendingPathComponent("installed.txt"), atomically: true, encoding: .utf8)
            try FileManager.default.moveItem(at: staging, to: ModelCatalog.directory(model))
            revision += 1
            return model
        }
        linkedImport = operation
        return try await operation.value
    }

    private func downloadLinkedModel(from url: URL, to file: URL, update: @escaping @Sendable (Double) -> Void) async throws {
        defer { transfer = nil }
        try await withCheckedThrowingContinuation { continuation in
            let delegate = LinkedModelDownloadTransfer(destination: file, update: update, completion: continuation)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            transfer = session
            session.downloadTask(with: url).resume()
        }
    }

    func cancelLinkedModelImport() {
        guard let linkedImport else { return }
        linkedModelStatus = "Cancelling download…"
        linkedImport.cancel()
        transfer?.invalidateAndCancel()
    }

    private var cancelling = false
    private var transfer: URLSession?
    private var assetToken: UUID?

#else
    func cancelLinkedModelImport() {
        if let linkedID { BackgroundModelDownloads.shared.cancel(linkedID) }
    }
#endif
    func isPending(_ model: CaptionModel) -> Bool { downloading == model || queued.contains(model) }
    init(prepareStorage: Bool = true) {
        guard prepareStorage else { return }
        try? FileManager.default.createDirectory(at: ModelCatalog.root, withIntermediateDirectories: true)
        var root = ModelCatalog.root; var exclusion = URLResourceValues(); exclusion.isExcludedFromBackup = true
        try? root.setResourceValues(exclusion)
        // Discard the obsolete streaming export, which shares this model ID.
        let unified = ModelCatalog.directory(.parakeetUnified)
        if FileManager.default.fileExists(atPath: unified.path), !ModelCatalog.installed(.parakeetUnified) {
            try? FileManager.default.removeItem(at: unified)
        }
        // Move the previous optional Base model without duplicating its storage.
        let legacy = AppStoragePaths.directory.appendingPathComponent("ggml-base.en.bin")
        if FileManager.default.fileExists(atPath: legacy.path), let spec = CaptionModel.whisperBaseFull.spec, let asset = spec.files.first {
            do {
                try Self.verify(legacy, asset: asset)
                let folder = ModelCatalog.directory(.whisperBaseFull)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let target = folder.appendingPathComponent(asset.path)
                if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.moveItem(at: legacy, to: target) }
                else { try FileManager.default.removeItem(at: legacy) }
                try spec.receipt.write(to: folder.appendingPathComponent("installed.txt"), atomically: true, encoding: .utf8)
            } catch { message = "Previous Whisper download couldn't be migrated: " + error.localizedDescription }
        }
        // Retire legacy foreground staging only. Background tasks own .transfer-* folders.
        if let urls = try? FileManager.default.contentsOfDirectory(at: ModelCatalog.root, includingPropertiesForKeys: nil) {
            for url in urls where url.lastPathComponent.hasPrefix(".download-") { try? FileManager.default.removeItem(at: url) }
        }
        #if os(iOS)
        BackgroundModelDownloads.shared.connect(self)
        #endif
    }
    // The publisher gates the ONNX files. Accept only the user's authorized
    // local folder. Never request, persist or forward a Hugging Face token.
    func importVoxNexus(from folder: URL) async throws {
        let model = CaptionModel.voxNexus
        guard !ModelCatalog.installed(model), let spec = model.spec else { return }
        let target = ModelCatalog.directory(model)
        let staging = ModelCatalog.root.appendingPathComponent(".download-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staging) }
        let work = Task.detached(priority: .utility) {
            let access = folder.startAccessingSecurityScopedResource()
            defer { if access { folder.stopAccessingSecurityScopedResource() } }
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            for asset in spec.files {
                try Task.checkCancellation()
                let source = folder.appendingPathComponent(asset.path)
                let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize == Int(asset.size) else {
                    throw CaptionError.message("Choose the matching English int8 folder. Check \(asset.path).")
                }
                let copy = staging.appendingPathComponent(asset.path)
                try FileManager.default.copyItem(at: source, to: copy)
                if asset.checksumType == "git-blob" {
                    // The publisher lists the small token file by Git blob ID.
                    let data = try Data(contentsOf: copy)
                    let blob = Data("blob \(data.count)\0".utf8) + data
                    let id = Insecure.SHA1.hash(data: blob).map { String(format: "%02x", $0) }.joined()
                    guard id == asset.checksum else { throw CaptionError.message("Incorrect VoxNexus tokens.txt.") }
                } else {
                    try Self.verify(copy, asset: asset)
                }
            }
            try spec.receipt.write(to: staging.appendingPathComponent("installed.txt"), atomically: true, encoding: .utf8)
        }
        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        try Task.checkCancellation()
        guard !ModelCatalog.installed(model) else { return }
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        try FileManager.default.moveItem(at: staging, to: target)
        message = "\(model.title) ready · offline"
        revision += 1
    }

    func download(_ model: CaptionModel, completion: @escaping @MainActor () -> Void = {}) {
        enqueue(model, id: UUID()) { success in if success { completion() } }
    }

    private func enqueue(_ model: CaptionModel, id: UUID, completion: @escaping @MainActor (Bool) -> Void) {
        if ModelCatalog.installed(model) { completion(true); return }
        guard model != .voxNexus else {
            report("Import the VoxNexus int8 folder from Models before using it.")
            completion(false)
            return
        }
        guard !model.isLinked else {
            report("Add the GGUF link again in Models to download this model.")
            completion(false)
            return
        }
        guard model.isSupported, model.spec != nil else {
            report("No compatible download is available for this model.")
            completion(false)
            return
        }
        requests[model, default: []].append((id, completion))
#if os(iOS)
        do { try BackgroundModelDownloads.shared.enqueue(.init(model)) }
        catch {
            report(error.localizedDescription)
            for (_, callback) in requests.removeValue(forKey: model) ?? [] { callback(false) }
        }
#else
        if !queued.contains(model), downloading != model || cancelling { queued.append(model) }
        startNextDownload()
#endif
    }

#if os(iOS)
    func cancelDownload(_ model: CaptionModel? = nil) {
        if let model = model ?? downloading { BackgroundModelDownloads.shared.cancel(model) }
    }
#else
    private func startNextDownload() {
        guard task == nil, linkedImport == nil else { return }
        guard let model = queued.first else {
            DisplaySleep.prevent(.modelDownload, while: false)
            return
        }
        DisplaySleep.prevent(.modelDownload, while: true)
        queued.removeFirst()
        downloading = model
        progress = 0
        message = "Starting download…"
        task = Task {
            await performInstall(model)
            let completions = cancelling ? [] : requests.removeValue(forKey: model) ?? []
            let success = !cancelling && ModelCatalog.installed(model)
            if success { prepareNeuralEngine(for: model) }
            task = nil
            cancelling = false
            downloading = nil
            revision += 1
            for (_, completion) in completions { completion(success) }
            startNextDownload()
        }
    }

    func cancelDownload(_ model: CaptionModel? = nil) {
        guard let model = model ?? downloading else { return }
        if downloading == model, !cancelling {
            cancelling = true
            task?.cancel()
            transfer?.invalidateAndCancel()
            message = "Cancelling download…"
            for (_, completion) in requests.removeValue(forKey: model) ?? [] { completion(false) }
        } else if let index = queued.firstIndex(of: model) {
            queued.remove(at: index)
            for (_, completion) in requests.removeValue(forKey: model) ?? [] { completion(false) }
        }
    }

#endif
    func install(_ model: CaptionModel) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(); return }
                enqueue(model, id: id) { _ in continuation.resume() }
            }
        } onCancel: {
            Task { @MainActor in
                guard let index = self.requests[model]?.firstIndex(where: { $0.0 == id }),
                      let request = self.requests[model]?.remove(at: index) else { return }
                request.1(false)
                // On iOS a suspended upload or disappearing view only detaches its
                // observer. Only an explicit download cancellation stops the transfer.
                #if !os(iOS)
                if self.requests[model]?.isEmpty == true { self.cancelDownload(model) }
                #endif
            }
        }
    }
#if !os(iOS)
    private func performInstall(_ model: CaptionModel) async {
        guard let spec = model.spec else { return }
        progress = 0; message = "Downloading \(model.title)…"
        let staging = ModelCatalog.root.appendingPathComponent(".download-" + UUID().uuidString, isDirectory: true)
        defer { assetToken = nil; transfer = nil; try? FileManager.default.removeItem(at: staging) }
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            var excluded = staging; var values = URLResourceValues(); values.isExcludedFromBackup = true; try excluded.setResourceValues(values)
            let space = try staging.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? Int64.max
            guard space > spec.bytes + spec.expandedBytes + 50_000_000 else { throw CaptionError.message("Not enough free storage for this model. Remove an unused model first.") }
            var completed: Int64 = 0
            for asset in spec.files {
                try Task.checkCancellation()
                guard !asset.path.hasPrefix("/"), !asset.path.split(separator: "/").contains(".."), asset.url.scheme == "https" else { throw CaptionError.message("Invalid model manifest.") }
                let base = completed
                let token = UUID()
                assetToken = token
                let temp = staging.appendingPathComponent(".incoming")
                guard var components = URLComponents(url: asset.url, resolvingAgainstBaseURL: false) else {
                    throw CaptionError.message("Invalid model download URL.")
                }
                components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "download", value: "true"), URLQueryItem(name: "iscribr", value: UUID().uuidString)]
                guard let url = components.url else { throw CaptionError.message("Invalid model download URL.") }
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
                request.setValue("iScribr/0.3", forHTTPHeaderField: "User-Agent")
                try await downloadAsset(asset, request: request, to: temp) { [weak self] bytes in
                    Task { @MainActor in
                        guard let self, self.assetToken == token else { return }
                        let fraction = Double(base + min(bytes, asset.size)) / Double(max(1, spec.bytes))
                        let next = min(0.9999, fraction)
                        if next - self.progress >= 0.005 || next == 0.9999 && self.progress != next {
                            self.progress = next
                        }
                    }
                }
                assetToken = nil
                try Task.checkCancellation()
                message = "Verifying \(model.title)…"
                try await Task.detached { try Self.verify(temp, asset: asset) }.value
                try Task.checkCancellation()
                let destination = staging.appendingPathComponent(asset.path)
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: temp, to: destination)
                completed += asset.size; progress = min(0.9999, Double(completed) / Double(max(1, spec.bytes)))
                message = "Downloading \(model.title)…"
            }
            if spec.archiveMembers != nil {
                message = "Unpacking \(model.title)…"
                let work = Task.detached(priority: .utility) { try Self.unpackIfNeeded(spec, in: staging) }
                try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                try Task.checkCancellation()
            }
            try spec.receipt.write(to: staging.appendingPathComponent("installed.txt"), atomically: true, encoding: .utf8)
            let destination = ModelCatalog.directory(model)
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.moveItem(at: staging, to: destination)
            message = "\(model.title) ready · offline"; progress = 1
        } catch is CancellationError { message = "Download cancelled" }
        catch { if Task.isCancelled { message = "Download cancelled" } else { report(error.localizedDescription) } }
    }

    private func downloadAsset(_ asset: ModelAsset, request: URLRequest, to destination: URL, update: @escaping @Sendable (Int64) -> Void) async throws {
        try Data().write(to: destination)
        var retryDelay: UInt64 = 1
        while true {
            try Task.checkCancellation()
            let offset = Int64(try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            if offset == asset.size { return }
            var attempt = request
            attempt.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if offset > 0 { attempt.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
            do {
                defer { transfer = nil }
                try await withCheckedThrowingContinuation { continuation in
                    let delegate = ModelDownloadTransfer(destination: destination, asset: asset, offset: offset, update: update, completion: continuation)
                    let configuration = URLSessionConfiguration.ephemeral
                    configuration.waitsForConnectivity = true
                    let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
                    transfer = session
                    session.dataTask(with: attempt).resume()
                }
                return
            } catch let error as URLError {
                try Task.checkCancellation()
                switch error.code {
                case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost,
                     .cannotFindHost, .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed:
                    let newSize = try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    if Int64(newSize) > offset { retryDelay = 1 }
                    try await Task.sleep(nanoseconds: retryDelay * 1_000_000_000)
                    retryDelay = min(retryDelay * 2, 30)
                default:
                    throw error
                }
            }
        }
    }

#endif
    @Published private(set) var graniteProgress: Double?

    func installGraniteEncoder() {
        let model = CaptionModel.graniteTurbo
        guard ModelCatalog.supportsGraniteEncoder, ModelCatalog.installed(model),
              !ModelCatalog.neuralEngineInstalled(model), graniteProgress == nil else { return }
        #if os(iOS)
        do { try BackgroundModelDownloads.shared.enqueue(.init(model, neural: true)) }
        catch { report(error.localizedDescription) }
        #else
        graniteProgress = 0
        Task {
            await NeuralEngineDownloads.shared.prepare(model)
            graniteProgress = nil
            revision += 1
            guard ModelCatalog.installed(model) else { return }
            if ModelCatalog.neuralEngineInstalled(model) { InferenceCalibration.shared.schedule(model) }
            else { report("Core ML download failed. Granite is still available on CPU.") }
        }
        #endif
    }

    func prepareNeuralEngine(for model: CaptionModel) {
        // Granite's extra 692 MB download is user-initiated.
        if model == .graniteTurbo { return }
        guard model.spec?.neuralEngineFiles != nil, HardwareMonitor.neural, ModelCatalog.installed(model) else { return }
        Task {
            #if os(iOS)
            if !ModelCatalog.neuralEngineInstalled(model) {
                try? BackgroundModelDownloads.shared.enqueue(.init(model, neural: true))
                return
            }
            #else
            await NeuralEngineDownloads.shared.prepare(model)
            #endif
            if model == .senseVoice, ModelCatalog.neuralEngineInstalled(model), await RuntimeSelection.coreML(.file) == .cpuAndNeuralEngine {
                await SenseVoiceNeuralCache.shared.prepare(directory: ModelCatalog.neuralEngineDirectory(model))
            }
        }
    }

    func remove(_ model: CaptionModel) {
        InferenceCalibration.shared.cancel()
        guard model.spec != nil, downloading != model else { return }
        #if os(iOS)
        BackgroundModelDownloads.shared.cancel(model, neural: true)
        #endif
        let title = model.title
        do {
            try FileManager.default.removeItem(at: ModelCatalog.directory(model))
            Task { await InferenceCoordinator.shared.invalidate(model) }
            if model == .senseVoice { Task { await SenseVoiceNeuralCache.shared.evict() } }
            if model.isLinked, UserDefaults.standard.string(forKey: "uploadModel") == model.id {
                UserDefaults.standard.removeObject(forKey: "uploadModel")
            }
            message = "Removed \(title)"
            revision += 1
        }
        catch { message = error.localizedDescription }
    }
    func didReset() {
        #if os(iOS)
        BackgroundModelDownloads.shared.reset()
        #else
        cancelLinkedModelImport()
        #endif
        message = ""; issue = nil; revision += 1
    }
    var downloadedBytes: Int64 {
        CaptionModel.allCases.reduce(Int64(0)) { total, model in
            guard let spec = model.spec, ModelCatalog.installed(model) else { return total }
            let base = total + (spec.archiveMembers == nil ? spec.bytes : spec.expandedBytes)
            guard let assets = spec.neuralEngineFiles, ModelCatalog.neuralEngineInstalled(model) else { return base }
            return assets.reduce(base) { $0 + $1.size }
        }
    }

    // Both installation paths call this after verifying the complete archive,
    // before publishing the receipt. Keep memory bounded on older phones.
    nonisolated static func unpackIfNeeded(_ spec: ModelSpec, in folder: URL) throws {
        guard let members = spec.archiveMembers else { return }
        guard !members.isEmpty, spec.files.count == 1, let archive = spec.files.first else {
            throw CaptionError.message("Invalid model archive manifest.")
        }
        let file = folder.appendingPathComponent(archive.path)
        let source = try FileHandle(forReadingFrom: file)
        defer { try? source.close() }
        for member in members {
            try Task.checkCancellation()
            try source.seek(toOffset: member.offset)
            let target = folder.appendingPathComponent(member.path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
                throw CaptionError.message("Could not create \(member.path).")
            }
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            var hash = SHA256()
            var size = 0
            let filter = try OutputFilter(.decompress, using: .zlib) { block in
                guard let block else { return }
                size += block.count
                guard size <= member.size else { throw CaptionError.message("Invalid model file length.") }
                hash.update(data: block)
                try output.write(contentsOf: block)
            }
            var remaining = member.compressed
            while remaining > 0 {
                try Task.checkCancellation()
                guard let block = try source.read(upToCount: min(remaining, 262144)), !block.isEmpty else {
                    throw CaptionError.message("Incomplete model archive.")
                }
                try filter.write(block)
                remaining -= block.count
            }
            try filter.finalize()
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard size == member.size, digest == member.checksum else {
                throw CaptionError.message("Model verification failed for \(member.path).")
            }
        }
        try FileManager.default.removeItem(at: file)
    }

    nonisolated static func verify(_ url: URL, asset: ModelAsset) throws {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var sha = SHA256(); var crc: UInt32 = 0xffffffff; var size: Int64 = 0
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
            try Task.checkCancellation()
            size += Int64(data.count)
            if asset.checksumType == "sha256" { sha.update(data: data) }
            else if asset.checksumType == "crc32c" { for byte in data { crc = crcTable[Int((crc ^ UInt32(byte)) & 0xff)] ^ (crc >> 8) } }
            else { throw CaptionError.message("Unsupported model checksum.") }
        }
        let checksum: String
        if asset.checksumType == "sha256" { checksum = sha.finalize().map { String(format: "%02x", $0) }.joined() }
        else { var value = (~crc).bigEndian; checksum = withUnsafeBytes(of: &value) { Data($0).base64EncodedString() } }
        guard size == asset.size, checksum == asset.checksum else { throw CaptionError.message("Model verification failed for \(asset.path). Please retry.") }
    }
    private nonisolated static let crcTable: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 { value = (value & 1) == 1 ? (value >> 1) ^ 0x82f63b78 : value >> 1 }
        return value
    }
}

#if os(iOS)
extension ModelLibrary {
    func syncDownloads(_ jobs: [BackgroundModelDownloads.Job]) {
        if jobs.contains(where: { $0.neural && $0.model == .graniteTurbo }) {
            if graniteProgress == nil { graniteProgress = 0 }
        } else if graniteProgress != nil { graniteProgress = nil }
        let current = jobs.first
        let next = current.flatMap { $0.neural || $0.model.isLinked ? nil : $0.model }
        if downloading != next {
            downloading = next
            progress = 0
            if let next { message = "Downloading \(next.title)…" }
        }
        queued = jobs.dropFirst().filter { !$0.neural && !$0.model.isLinked }.map(\.model)
        if let job = jobs.first(where: { $0.model.isLinked }) {
            if linkedID != job.model {
                linkedID = job.model
                linkedModelStatus = "Downloading model…"
                linkedModelProgress = nil
                importingLinkedModel = true
            }
        } else {
            linkedID = nil
            importingLinkedModel = false
            linkedModelProgress = nil
        }
    }

    func downloadProgress(_ job: BackgroundModelDownloads.Job, fraction: Double) {
        if job.neural {
            if job.model == .graniteTurbo, fraction - (graniteProgress ?? 0) >= 0.005 { graniteProgress = fraction }
            return
        }
        if job.model.isLinked {
            if fraction - (linkedModelProgress ?? 0) >= 0.005 { linkedModelProgress = fraction }
        } else if fraction - progress >= 0.005 { progress = fraction }
    }

    func downloadVerifying(_ job: BackgroundModelDownloads.Job) {
        if job.neural { return }
        if job.model.isLinked {
            linkedModelStatus = "Checking model compatibility…"
            linkedModelProgress = nil
        } else { message = "Verifying \(job.model.title)…" }
    }

    func downloadFinished(_ job: BackgroundModelDownloads.Job, error: Error?) {
        let model = job.model
        if job.neural {
            if model == .graniteTurbo {
                revision += 1
                if let error {
                    if !(error is CancellationError) { report("Granite Core ML download failed. " + error.localizedDescription) }
                } else { InferenceCalibration.shared.schedule(model) }
            } else if error == nil { prepareNeuralEngine(for: model) }
            return
        }
        revision += 1
        if model.isLinked {
            let pending = linkedCompletion
            linkedCompletion = nil
            if let error {
                if pending == nil && !(error is CancellationError) { report(error.localizedDescription) }
                pending?.resume(throwing: error)
            } else { pending?.resume(returning: model) }
            return
        }
        let callbacks = requests.removeValue(forKey: model) ?? []
        if let error {
            if error is CancellationError {
                if downloading == nil { message = "Download cancelled" }
            } else {
                issue = error.localizedDescription
                if downloading == nil { message = error.localizedDescription }
            }
        } else {
            if downloading == nil { progress = 1; message = "\(model.title) ready · offline" }
            prepareNeuralEngine(for: model)
        }
        for (_, callback) in callbacks { callback(error == nil) }
    }
}
#else
private actor NeuralEngineDownloads {
    static let shared = NeuralEngineDownloads()
    private var attempted = Set<CaptionModel>()

    func prepare(_ model: CaptionModel) async {
        guard let assets = model.spec?.neuralEngineFiles, !assets.isEmpty,
              !ModelCatalog.neuralEngineInstalled(model), attempted.insert(model).inserted else { return }
        let manager = FileManager.default
        defer { if model == .graniteTurbo { attempted.remove(model) } }
        let parent = ModelCatalog.directory(model)
        let staging = parent.appendingPathComponent(".neural-engine-download", isDirectory: true)
        do {
            if manager.fileExists(atPath: staging.path) { try manager.removeItem(at: staging) }
            let bytes = assets.reduce(Int64(0)) { $0 + $1.size }
            let free = try parent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            guard free.map({ $0 > bytes + 50_000_000 }) ?? true else { return }
            try manager.createDirectory(at: staging, withIntermediateDirectories: false)
            defer { try? manager.removeItem(at: staging) }
            for asset in assets {
                guard asset.url.scheme == "https", !asset.path.hasPrefix("/"),
                      !asset.path.split(separator: "/").contains("..") else { return }
                let (download, response) = try await URLSession.shared.download(from: asset.url)
                defer { try? manager.removeItem(at: download) }
                guard (response as? HTTPURLResponse)?.statusCode == 200, manager.fileExists(atPath: staging.path) else { return }
                try ModelLibrary.verify(download, asset: asset)
                let dest = staging.appendingPathComponent(asset.path)
                try manager.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try manager.moveItem(at: download, to: dest)
            }
            guard ModelCatalog.installed(model) else { return }
            let destination = ModelCatalog.neuralEngineDirectory(model)
            if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
            try manager.moveItem(at: staging, to: destination)
        } catch {
            // Acceleration assets are optional. Keep the installed CPU model usable.
        }
    }
}

#endif
extension CaptionModel {
    static var speechModels: [Self] { allCases.filter(\.isSpeechModel) }
    static var notesModels: [Self] { allCases.filter(\.isNotesAI) }

    // Use the benchmark scope below when the publisher reports a different test set.
    // The app ships quantized variants, so these numbers describe the reference models.
    static let appleSpeechSource = URL(string: "https://developer.apple.com/documentation/speech")!
    static let benchmarkOverview = URL(string: "https://huggingface.co/spaces/hf-audio/open_asr_leaderboard")!
    var benchmarkSource: URL? {
        switch self {
        case .zipformer: return URL(string: "https://huggingface.co/Zengwei/icefall-asr-librispeech-streaming-zipformer-2023-05-17/commit/37cb5606808f3d5e55a3fc73554bdf757d82465a")
        case .zipformerKroko: return URL(string: "https://arxiv.org/abs/2610.38739")
        case .fastConformer, .fastConformerCTC: return URL(string: "https://catalog.ngc.nvidia.com/orgs/nvidia/nemo/models/stt_en_fastconformer_hybrid_large_streaming_80ms/1.20.0")
        case .senseVoice: return URL(string: "https://github.com/handy-computer/transcribe.cpp/blob/main/docs/models/sensevoice-small.md#download")
        case .parakeetRedux: return URL(string: "https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-redux-int8#evaluation")
        case .parakeetEOU: return URL(string: "https://huggingface.co/nvidia/parakeet_realtime_eou_120m-v1#performance")
        case .parakeetUltra: return URL(string: "https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-ultra-int8#evaluation")
        case .nemotron35Fast: return URL(string: "https://huggingface.co/nvidia/nemotron-3.5-asr-streaming-0.6b#performance")
        case .parakeetUnified, .parakeetUnifiedLive, .parakeetUnifiedNative: return URL(string: "https://huggingface.co/nvidia/parakeet-unified-en-0.6b#asr-performance-wo-pnc")
        case .cohereTranscribe2, .cohereTranscribe2Nano:
            return URL(string: "https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano#open-asr-leaderboard")
        case .phonon2: return URL(string: "https://huggingface.co/FermionResearch/Phonon-2#benchmarks")
        case .ribbon1, .qwenLarge, .voxNexus, .voxtralRealtime: return spec?.source
        case .qwen: return URL(string: "https://huggingface.co/Qwen/Qwen3-ASR-0.6B/commit/bda30b99af3446a954339e28465acf530464e52e")
        case .apple: return URL(string: "https://github.com/verliapp/stt-benchmark#re-scoring-inscribes-published-transcripts")
        case .nemotron: return URL(string: "https://huggingface.co/nvidia/nemotron-speech-streaming-en-0.6b#wer-for-chunk-size-of-016s")
        case .parakeetV2: return URL(string: "https://huggingface.co/nvidia/parakeet-tdt-0.6b-v2#huggingface-open-asr-leaderboard-performance")
        case .parakeetV3: return URL(string: "https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3#huggingface-open-asr-leaderboard")
        case .parakeet110: return URL(string: "https://huggingface.co/nvidia/parakeet-tdt_ctc-110m#performance")
        case .distilSmall: return URL(string: "https://huggingface.co/distil-whisper/distil-small.en/blob/main/.eval_results/open_asr_leaderboard.yaml")
        default:
            guard referenceWER != nil else { return nil }
            return URL(string: "https://download.moonshine.ai/docs/moonshine_streaming_paper.pdf#page=5")
        }
    }
    var referenceWER: Double? {
        switch self {
        case .moonshineTiny: return 12.01
        case .moonshineSmall: return 7.84
        case .moonshineMedium: return 6.65
        case .whisperTiny: return 12.8
        case .whisperBase, .whisperBaseFull: return 10.3
        case .whisperSmall: return 8.6
        case .whisperMedium: return 8.1
        case .whisperTurbo: return 7.8
        case .whisperLarge: return 7.2
        case .parakeetEOU: return 9.30 // NVIDIA reference checkpoint, 160ms streaming.
        case .parakeetUnifiedLive, .parakeetUnifiedNative: return 6.29 // NVIDIA streaming, 560 ms chunk plus 560 ms right context.
        case .parakeetUnified: return 5.91125 // NVIDIA offline scores across the eight original datasets.
        case .phonon2: return 5.21
        case .ribbon1: return 5.32
        case .qwenLarge: return 4.02
        case .voxNexus: return 13.09
        case .voxtralRealtime: return 9.7816666667 // Mean of the six short-form English WERs.
        case .qwen: return 6.42
        case .cohereTranscribe2: return 4.97
        case .cohereTranscribe2Nano: return 5.77
        case .nemotron: return 7.67 // NVIDIA reference checkpoint, 160ms streaming chunks.
        case .parakeetV2: return 6.05
        case .parakeetV3: return 6.34
        case .parakeet110: return 7.50375 // Average of eight results in NVIDIA’s model card.
        case .distilSmall: return 8.5675
        default: return nil
        }
    }

    var benchmarkScope: String? {
        switch self {
        case .apple, .zipformer, .zipformerKroko, .fastConformer, .fastConformerCTC, .senseVoice:
            return "LibriSpeech test-clean"
        case .phonon2, .ribbon1: return "Open ASR English · 7 public sets"
        case .qwenLarge: return "FLEURS English · streaming"
        case .voxNexus: return "Open VN English · streaming"
        case .voxtralRealtime: return "Short-form English · 6 sets, 480 ms"
        case .parakeetRedux, .parakeetUltra, .nemotron35Fast:
            return "FLEURS English"
        case .cohereTranscribe2, .cohereTranscribe2Nano:
            return "Open ASR English"
        default:
            return nil
        }
    }

    fileprivate var publishedWER: Double? {
        switch self {
        case .apple: return 8.65
        case .zipformer: return 3.06
        case .zipformerKroko: return 3.94
        case .fastConformer: return 2.7
        case .fastConformerCTC: return 3.5
        case .senseVoice: return 3.13
        case .parakeetRedux: return 13.86
        case .parakeetUltra: return 8.51 // sherpa-onnx INT8 English subset.
        case .nemotron35Fast: return 8.84 // NVIDIA auto-detect, 320 ms.
        default: return referenceWER
        }
    }

    var accuracy: String? {
        publishedWER.map { (100 - $0).formatted(.number.precision(.fractionLength(0...2))) + "%" }
    }

    var wordErrorRate: String? {
        publishedWER.map { $0.formatted(.number.precision(.fractionLength(0...2))) + "%" }
    }

    private static let measuredLatencies = builtIn.compactMap(\.firstTokenMilliseconds).sorted()

    var speedRank: String? {
        guard let latency = firstTokenMilliseconds,
              let index = Self.measuredLatencies.firstIndex(of: latency) else { return nil }
        let formatter = NumberFormatter()
        formatter.numberStyle = .ordinal
        return formatter.string(from: NSNumber(value: index + 1))
    }

    static let firstTokenBenchmark = URL(string: "https://download.moonshine.ai/docs/moonshine_streaming_paper.pdf#page=5")!

    // Moonshine v2 paper, Table 3. Latency after feeding one second of audio.
    var firstTokenMilliseconds: Double? {
        switch self {
        case .moonshineTiny: return 13.5
        case .moonshineSmall: return 65.1
        case .moonshineMedium: return 129.8
        case .whisperTiny: return 44.0
        case .whisperBase, .whisperBaseFull: return 107.9
        case .whisperSmall: return 401.7
        case .whisperMedium: return 1136.3
        case .whisperLarge: return 2173.0
        case .whisperTurbo: return 2185.9
        default: return nil
        }
    }

    var firstTokenLatency: String? {
        guard let milliseconds = firstTokenMilliseconds else { return nil }
        if milliseconds >= 1000 {
            return (milliseconds / 1000).formatted(.number.precision(.fractionLength(2))) + "s"
        }
        return milliseconds.formatted(.number.precision(.fractionLength(0...1))) + "ms"
    }

}

enum ModelLibrarySort: String, CaseIterable, Identifiable {
    case speed, accuracy

    var id: Self { self }

    var title: String {
        switch self {
        case .speed: return "Speed"
        case .accuracy: return "Accuracy"
        }
    }

    func ordered(_ models: [CaptionModel]) -> [CaptionModel] {
        models.sorted { lhs, rhs in
            let left = score(lhs)
            let right = score(rhs)
            return left == right ? lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending : left < right
        }
    }

    private func score(_ model: CaptionModel) -> Double {
        switch self {
        case .speed: return model.firstTokenMilliseconds ?? .infinity
        case .accuracy: return model.publishedWER ?? .infinity
        }
    }
}

struct ModelGroups {
    let using: [CaptionModel]
    let downloaded: [CaptionModel]
    let available: [CaptionModel]

    init(_ models: [CaptionModel], sort: ModelLibrarySort? = nil, selection: CaptionModel?) {
        let sorted = sort?.ordered(models) ?? models.sorted { lhs, rhs in
            let left = lhs.referenceWER ?? .infinity
            let right = rhs.referenceWER ?? .infinity
            return left == right ? lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending : left < right
        }
        var active: [CaptionModel] = []
        var saved: [CaptionModel] = []
        var missing: [CaptionModel] = []
        for model in sorted {
            if !ModelCatalog.installed(model) { missing.append(model) }
            else if model == selection { active.append(model) }
            else { saved.append(model) }
        }
        using = active
        downloaded = saved
        available = missing
    }
}
