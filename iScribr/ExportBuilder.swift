import AVFoundation
import Foundation

actor ExportBuilder {
    func build(sources: [ExportSource], formats: Set<ExportFormat>, zip: Bool) async throws -> [URL] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("iScribrExport-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var urls: [URL] = []
        do {
            for (index, source) in sources.enumerated() {
                try Task.checkCancellation()
                let name = TranscriptExports.filename(source.transcript)
                let subfolder = sources.count > 1 ? folder.appendingPathComponent("\(index + 1)-" + name) : folder
                try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
                for format in ExportFormat.allCases where formats.contains(format) {
                    guard format.isMedia ? source.audio != nil : source.hasTranscript else { continue }
                    let output = subfolder.appendingPathComponent(name).appendingPathExtension(format == .original ? "original." + (source.audio?.pathExtension.isEmpty == false ? source.audio!.pathExtension : "bin") : format.rawValue)
                    switch format {
                    case .original: try FileManager.default.copyItem(at: source.audio!, to: output)
                    case .m4a: try await exportAudio(source.audio!, to: output)
                    default: try TranscriptExports.data(source.transcript, format: format).write(to: output, options: .atomic)
                    }
                    urls.append(output)
                }
            }
            guard !urls.isEmpty else { throw CaptionError.message("Choose at least one available file type.") }
            if zip {
                let archive = folder.appendingPathComponent(sources.count == 1 ? TranscriptExports.filename(sources[0].transcript) + ".zip" : "iScribr Transcripts.zip")
                try ZIPArchive.write(urls, relativeTo: folder, to: archive)
                return [archive]
            }
            return urls
        } catch { try? FileManager.default.removeItem(at: folder); throw error }
    }
    private func exportAudio(_ source: URL, to output: URL) async throws {
        let asset = AVURLAsset(url: source)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { throw CaptionError.message("This media can't be converted to M4A. Export the original instead.") }
        session.outputURL = output; session.outputFileType = .m4a
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in session.exportAsynchronously { continuation.resume() } }
        }, onCancel: { session.cancelExport() })
        try Task.checkCancellation()
        guard session.status == .completed else { throw session.error ?? CaptionError.message("Audio export failed.") }
    }
}

