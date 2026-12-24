import Foundation
import UniformTypeIdentifiers

struct SharedImport: Codable, Identifiable, Sendable {
    let id: UUID
    let date: Date
    let files: [SharedImportFile]
    var review: SharedImportReview? = nil
}
struct SharedImportReview: Codable, Sendable {
    var modelID: String
    var start: Bool
    var updatedAt: Date

    func shouldPresent(at now: Date = Date()) -> Bool {
        now.timeIntervalSince(updatedAt) <= 120
    }
}

struct ShareModelSnapshot: Codable {
    let preferred: String
    let installed: [String]
    let appearance: String
}

struct SharedImportFile: Codable, Sendable {
    var filename: String?
    var remoteURL: URL?
    var displayName: String?
}
struct ShareInbox {
    enum Failure: LocalizedError {
        case unavailable, unsupported, invalid
        var errorDescription: String? {
            switch self {
            case .unavailable: return "Shared storage is unavailable. Open iScribr once and try sharing again."
            case .unsupported: return "Choose an audio or video file, or a direct media link."
            case .invalid: return "The shared files couldn't be read. Please share them again."
            }
        }
    }
    static var groupIdentifier: String { Bundle.main.object(forInfoDictionaryKey: "IScribrAppGroup") as? String ?? "group.com.iscribr.app" }
    static var processingIdentifier: String {
        (Bundle.main.object(forInfoDictionaryKey: "IScribrAppGroup") as? String ?? "group.com.iscribr.app")
            .dropFirst("group.".count) + ".transcription.shared"
    }
    private static var snapshotURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier)?
            .appendingPathComponent("ShareModelSnapshot.json")
    }
    static func publishModels(_ snapshot: ShareModelSnapshot) {
        guard let url = snapshotURL, let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
    }
    static func modelSnapshot() -> ShareModelSnapshot? {
        guard let url = snapshotURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ShareModelSnapshot.self, from: data)
    }
    static func updateReview(_ id: UUID, modelID: String, start: Bool, in supplied: URL? = nil) throws {
        let folder = try (supplied ?? directory()).appendingPathComponent(id.uuidString, isDirectory: true)
        let file = folder.appendingPathComponent("import.json")
        var batch = try JSONDecoder().decode(SharedImport.self, from: Data(contentsOf: file))
        if batch.review?.start == true && !start { return }
        batch.review = SharedImportReview(modelID: modelID, start: start, updatedAt: Date())
        try JSONEncoder().encode(batch).write(to: file, options: .atomic)
    }
    static func directory() throws -> URL {
        guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier) else { throw Failure.unavailable }
        return root.appendingPathComponent("SharedImports", isDirectory: true)
    }
    static func pending(in supplied: URL? = nil) throws -> [(SharedImport, URL)] {
        let root = try supplied ?? directory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        var result: [(SharedImport, URL)] = []
        for folder in folders where UUID(uuidString: folder.lastPathComponent) != nil {
            let manifest = folder.appendingPathComponent("import.json")
            guard FileManager.default.fileExists(atPath: manifest.path) else { continue }
            let batch = try JSONDecoder().decode(SharedImport.self, from: Data(contentsOf: manifest))
            guard batch.id.uuidString == folder.lastPathComponent else { throw Failure.invalid }
            for file in batch.files {
                if let name = file.filename {
                    guard !name.isEmpty, URL(fileURLWithPath: name).lastPathComponent == name else { throw Failure.invalid }
                } else if file.remoteURL == nil { throw Failure.invalid }
            }
            result.append((batch, folder))
        }
        return result.sorted { $0.0.date < $1.0.date }
    }
    static func receive(_ providers: [NSItemProvider], in supplied: URL? = nil, reviewModelID: String? = nil) async throws -> SharedImport {
        let root = try supplied ?? directory()
        let id = UUID()
        let staging = root.appendingPathComponent(".receiving-" + id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            var files: [SharedImportFile] = []
            for (index, provider) in providers.enumerated() {
                files.append(try await receive(provider, index: index, into: staging))
            }
            guard !files.isEmpty else { throw Failure.unsupported }
            try Task.checkCancellation()
            let now = Date()
            let review = reviewModelID.map { SharedImportReview(modelID: $0, start: false, updatedAt: now) }
            let batch = SharedImport(id: id, date: now, files: files, review: review)
            #if os(iOS)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: staging.path)
            for name in files.compactMap(\.filename) {
                try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                      ofItemAtPath: staging.appendingPathComponent(name).path)
            }
            #endif
            try JSONEncoder().encode(batch).write(to: staging.appendingPathComponent("import.json"), options: .atomic)
            try FileManager.default.moveItem(at: staging, to: root.appendingPathComponent(id.uuidString))
            return batch
        } catch { try? FileManager.default.removeItem(at: staging); throw error }
    }
    private static func receive(_ provider: NSItemProvider, index: Int, into folder: URL) async throws -> SharedImportFile {
        let media = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .movie) == true }
            ?? provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .audio) == true }
        if let media, let file = try? await receiveFile(provider, type: media, index: index, into: folder) { return file }
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            let url = try await loadURL(provider, type: .fileURL)
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let name = "\(index + 1)-" + url.lastPathComponent
            try FileManager.default.copyItem(at: url, to: folder.appendingPathComponent(name))
            return SharedImportFile(filename: name, displayName: url.lastPathComponent)
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            let url = try await loadURL(provider, type: .url)
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw Failure.unsupported }
            return SharedImportFile(remoteURL: url)
        }
        if let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .data) == true }) {
            return try await receiveFile(provider, type: type, index: index, into: folder)
        }
        throw Failure.unsupported
    }
    private static func receiveFile(_ provider: NSItemProvider, type: String, index: Int, into folder: URL) async throws -> SharedImportFile {
        let suggestedName = provider.suggestedName
        return try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                do {
                    guard let url else { throw error ?? Failure.unsupported }
                    let suggested = URL(fileURLWithPath: suggestedName ?? url.lastPathComponent).lastPathComponent
                    var name = suggested.isEmpty ? "Media" : suggested
                    if URL(fileURLWithPath: name).pathExtension.isEmpty {
                        let ext = url.pathExtension.isEmpty ? UTType(type)?.preferredFilenameExtension ?? "bin" : url.pathExtension
                        name += "." + ext
                    }
                    let displayName = name
                    name = "\(index + 1)-" + name
                    try FileManager.default.copyItem(at: url, to: folder.appendingPathComponent(name))
                    continuation.resume(returning: SharedImportFile(filename: name, displayName: displayName))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    private static func loadURL(_ provider: NSItemProvider, type: UTType) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { value, error in
                let url = (value as? URL) ?? (value as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) } ?? (value as? String).flatMap(URL.init(string:))
                if let url { continuation.resume(returning: url) }
                else { continuation.resume(throwing: error ?? Failure.unsupported) }
            }
        }
    }
}
