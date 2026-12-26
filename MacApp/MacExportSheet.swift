import AppKit
import SwiftUI

struct MacExportSheet: View {
    @ObservedObject var store: MacStore
    let ids: Set<UUID>
    @Environment(\.dismiss) private var dismiss
    @AppStorage("exportFormats") private var preference = "txt"
    @AppStorage("exportAsZIP") private var zip = true
    @State private var preparing = false
    @State private var issue: String?
    private var formats: Set<ExportFormat> { Set(preference.split(separator: ",").compactMap { ExportFormat(rawValue: String($0)) }) }
    private var available: Set<ExportFormat> { sources.contains(where: \.hasTranscript) ? Set(ExportFormat.allCases) : [.m4a, .original] }
    private var sources: [ExportSource] {
        store.uploads.filter { ids.contains($0.id) }.map { item in
            ExportSource(transcript: item.job.transcript ?? Transcript(id: item.id, text: "", generatedTitle: URL(fileURLWithPath: item.job.name).deletingPathExtension().lastPathComponent, duration: item.job.duration), audio: store.source(item), hasTranscript: item.job.status == .complete)
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section { FilteredText(sources.count == 1 ? sources[0].transcript.title : "\(sources.count) files").font(.headline) }
                Section {
                    MacFormatPicker(formats: Binding(get: { formats }, set: { next in preference = ExportFormat.allCases.filter { next.contains($0) }.map(\.rawValue).joined(separator: ",") }), available: available)
                }
                if formats.count * sources.count > 1 { Section { Toggle("Package as ZIP", isOn: $zip) } }
                if formats.contains(.vtt) || formats.contains(.srt) { Section("Subtitle Timing & Readability") { SubtitleQualityReview(transcripts: sources.filter(\.hasTranscript).map(\.transcript)) } }
                if let issue { Text(issue).foregroundStyle(.red) }
            }.formStyle(.grouped)
            Divider()
            HStack {
                if preparing { ProgressView().controlSize(.small) }
                Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(preparing ? "Saving…" : "Save…") { Task { await save() } }.keyboardShortcut(.defaultAction).disabled(preparing || formats.intersection(available).isEmpty)
            }.padding(16)
        }.frame(width: 580, height: 570)
    }
    private func save() async {
        preparing = true; defer { preparing = false }
        do {
            let chosen = formats.filter { $0.isMedia || sources.contains(where: \.hasTranscript) }
            let files = try await ExportBuilder().build(sources: sources, formats: Set(chosen), zip: zip && chosen.count * sources.count > 1)
            if files.count == 1, let file = files.first {
                let panel = NSSavePanel(); panel.nameFieldStringValue = file.lastPathComponent; panel.canCreateDirectories = true
                guard await panel.response() == .OK, let destination = panel.url else { return }
                let access = destination.startAccessingSecurityScopedResource(); defer { if access { destination.stopAccessingSecurityScopedResource() } }
                if FileManager.default.fileExists(atPath: destination.path) {
                    let temporary = destination.deletingLastPathComponent().appendingPathComponent(".iscribr-" + UUID().uuidString)
                    try FileManager.default.copyItem(at: file, to: temporary)
                    _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
                } else { try FileManager.default.copyItem(at: file, to: destination) }
            } else {
                let panel = NSOpenPanel(); panel.title = "Save Exported Files"; panel.prompt = "Save Here"; panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
                guard await panel.response() == .OK, let folder = panel.url else { return }
                let access = folder.startAccessingSecurityScopedResource(); defer { if access { folder.stopAccessingSecurityScopedResource() } }
                for file in files {
                    let parent = sources.count > 1 ? folder.appendingPathComponent(file.deletingLastPathComponent().lastPathComponent) : folder
                    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                    var destination = parent.appendingPathComponent(file.lastPathComponent), count = 2
                    while FileManager.default.fileExists(atPath: destination.path) { destination = parent.appendingPathComponent(file.deletingPathExtension().lastPathComponent + " (\(count))").appendingPathExtension(file.pathExtension); count += 1 }
                    try FileManager.default.copyItem(at: file, to: destination)
                }
            }
            dismiss()
        } catch { issue = error.localizedDescription }
    }
}
extension NSSavePanel {
    @MainActor func response() async -> NSApplication.ModalResponse { await withCheckedContinuation { continuation in begin { continuation.resume(returning: $0) } } }
}
