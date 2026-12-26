import AVFoundation
import SwiftUI
import UIKit


actor AudioExporter {
    func m4a(from source: URL) throws -> Data {
        let input = try AVAudioFile(forReading: source)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: input.processingFormat.sampleRate,
                                       AVNumberOfChannelsKey: input.processingFormat.channelCount, AVEncoderBitRateKey: 48000]
        // Scope closes/finalizes the container before it is read for export.
        do {
            let output = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            while input.framePosition < input.length {
                try Task.checkCancellation()
                let count = AVAudioFrameCount(min(16000 * 5, input.length - input.framePosition))
                let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: count)!
                try input.read(into: buffer); try output.write(from: buffer)
            }
        }
        return try Data(contentsOf: url)
    }
}

struct CopyTextButton: View {
    let readText: () -> String
    @State private var copied = false
    @State private var reset: Task<Void, Never>?

    init(text: String) { readText = { text } }
    init(readText: @escaping () -> String) { self.readText = readText }

    var body: some View {
        Button {
            UIPasteboard.general.string = ProfanityFilter.apply(readText()); copied = true; reset?.cancel()
            reset = Task { try? await Task.sleep(nanoseconds: 1_500_000_000); if !Task.isCancelled { copied = false } }
        } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
            .accessibilityLabel(copied ? "Copied" : "Copy transcript")
            .onDisappear { reset?.cancel() }
    }
}

struct ExportItem: Identifiable {
    let id = UUID()
    let url: URL
}
struct FileShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct TranscriptExportMenu: View {
    let transcript: Transcript
    let audio: URL?
    var body: some View {
        NavigationLink { ExportPage(transcript: transcript, audio: audio) } label: { Image(systemName: "square.and.arrow.up") }
            .accessibilityLabel("Export recording")
    }
}

@MainActor
final class ExportFiles: ObservableObject {
    @Published var files: [String: URL] = [:]
    @Published var audioError: String?
    @Published var preparing = false
    private var folder: URL?
    func refreshText(_ transcript: Transcript) {
        guard let folder else { return }
        for (suffix, text) in [("txt", ProfanityFilter.apply(transcript.text)), ("md", TranscriptExports.markdown(transcript)), ("vtt", TranscriptExports.vtt(transcript))] {
            let url = folder.appendingPathComponent(TranscriptExports.filename(transcript)).appendingPathExtension(suffix)
            do { try Data(text.utf8).write(to: url, options: .atomic); files[suffix] = url } catch { audioError = error.localizedDescription }
        }
    }
    func prepare(_ transcript: Transcript, audio: URL?) async {
        do {
            let folder: URL
            if let existing = self.folder { folder = existing }
            else {
                folder = FileManager.default.temporaryDirectory.appendingPathComponent("iScribrExport-" + UUID().uuidString, isDirectory: true)
                self.folder = folder
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let name = TranscriptExports.filename(transcript)
            for (suffix, text) in [("txt", ProfanityFilter.apply(transcript.text)), ("md", TranscriptExports.markdown(transcript)), ("vtt", TranscriptExports.vtt(transcript))] {
                let url = folder.appendingPathComponent(name).appendingPathExtension(suffix)
                try Data(text.utf8).write(to: url, options: .atomic); files[suffix] = url
            }
            if let audio, files["m4a"] == nil, !preparing {
                audioError = nil
                files["original"] = audio; preparing = true
                defer { preparing = false }
                let data = try await AudioExporter().m4a(from: audio)
                let url = folder.appendingPathComponent(name).appendingPathExtension("m4a")
                try data.write(to: url, options: .atomic); files["m4a"] = url
            }
        } catch { audioError = error.localizedDescription }
    }
}

struct ExportPage: View {
    @EnvironmentObject private var store: VoiceStore
    let transcript: Transcript
    let audio: URL?
    private var current: Transcript { store.recordings.first(where: { $0.id == transcript.id }) ?? transcript }
    var body: some View {
        ExportSelectionPage(sources: [ExportSource(transcript: current, audio: store.activeRecordingID == transcript.id ? nil : audio)])
    }
}
