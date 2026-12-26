import AVFoundation
import SwiftUI


struct ExportSelectionPage: View {
    @EnvironmentObject private var store: VoiceStore
    let sources: [ExportSource]
    @AppStorage("exportFormats") private var formatPreference = "txt"
    @AppStorage("exportAsZIP") private var zip = true
    @AppStorage("saveUploadsToNotes") private var saveNotes = true
    @State private var preparing = false
    @State private var sharing = false
    @State private var urls: [URL] = []
    @State private var issue: String?
    @State private var saved = false
    private var formats: Set<ExportFormat> { Set(formatPreference.split(separator: ",").compactMap { ExportFormat(rawValue: String($0)) }) }
    private var hasUploads: Bool { sources.contains { $0.uploadID != nil && $0.hasTranscript } }
    private var available: Set<ExportFormat> {
        Set(ExportFormat.allCases.filter { format in
            sources.contains { format.isMedia ? $0.audio != nil : $0.hasTranscript }
        })
    }
    private var selected: Set<ExportFormat> { formats.intersection(available) }
    private var fileCount: Int {
        sources.reduce(0) { count, source in count + selected.filter { $0.isMedia ? source.audio != nil : source.hasTranscript }.count }
    }
    var body: some View {
        List {
            Section {
                FilteredText(sources.count == 1 ? (sources.first?.transcript.title ?? "Transcript") : "\(sources.count) files")
                    .font(.headline)
            }
            if hasUploads && !AppLayout.isDesktop {
                Section {
                    Toggle("Save to notes", isOn: $saveNotes)
                    if saveNotes {
                        Button(saved ? "Saved to Recordings" : "Save without exporting") { Task { await saveToNotes() } }.disabled(saved || preparing)
                    }
                } footer: { Text("Keep the original media and edited transcript in Recordings. This preference is remembered.") }
            }
            Section {
                ForEach(ExportFormat.allCases) { format in
                    Button { toggle(format) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: selected.contains(format) ? "checkmark.circle.fill" : "circle").font(.title3)
                                .foregroundColor(available.contains(format) ? VoiceTheme.accent : .secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(format.title).foregroundColor(.primary)
                                if format == .original {
                                    Text(originalDescription).font(.caption).foregroundColor(.secondary)
                                }
                            }
                            Spacer()
                        }.padding(.vertical, 7).contentShape(Rectangle())
                    }.disabled(!available.contains(format) || preparing).opacity(available.contains(format) ? 1 : 0.4)
                        .accessibilityValue(selected.contains(format) ? "Selected" : "Not selected")
                }
            } header: { Text("File types") } footer: {
                Text("Choose any combination. Caption files retain available audio-aligned cues. Older files keep their existing timings; files without timings use one cue for the recording.")
            }
            if fileCount > 1 {
                Section { Toggle("Package as ZIP", isOn: $zip) } footer: {
                    Text(zip ? "One archive containing \(fileCount) files, grouped by recording." : "Share \(fileCount) separate files together.")
                }
            }
            if selected.contains(.vtt) || selected.contains(.srt) {
                Section("Subtitle Timing & Readability") { SubtitleQualityReview(transcripts: sources.filter(\.hasTranscript).map(\.transcript)) }
            }
            Section {
                Button { Task { await export() } } label: {
                    HStack { Spacer(); if preparing { ProgressView() }; Label(preparing ? "Preparing files…" : zip && fileCount > 1 ? (AppLayout.isDesktop ? "Save ZIP…" : "Export ZIP") : (AppLayout.isDesktop ? "Save files…" : "Export"), systemImage: "square.and.arrow.up"); Spacer() }.padding(.vertical, 10).font(.headline).contentShape(Rectangle())
                }.disabled(preparing || selected.isEmpty || sources.isEmpty).keyboardShortcut(.return, modifiers: .command)
                if let issue { Text(issue).font(.callout).foregroundColor(.red) }
            }
        }.scrollContentBackground(.hidden).background(VoiceTheme.background).desktopReadingWidth(780).appPageTitle("Export")
            .sheet(isPresented: $sharing) {
                if AppLayout.isDesktop { FilesSaveSheet(urls: urls) }
                else { FilesShareSheet(urls: urls) }
            }
    }
    private var originalDescription: String {
        let extensions = Set(sources.compactMap { $0.audio?.pathExtension.uppercased() }).sorted()
        return extensions.isEmpty ? "No saved media" : extensions.joined(separator: ", ") + " · unchanged original file"
    }
    private func toggle(_ format: ExportFormat) {
        var next = formats
        if !next.insert(format).inserted { next.remove(format) }
        formatPreference = ExportFormat.allCases.filter { next.contains($0) }.map(\.rawValue).joined(separator: ",")
    }
    private func saveToNotes() async {
        preparing = true; issue = nil
        defer { preparing = false }
        do { try await store.uploads.saveToNotes(Set(sources.compactMap(\.uploadID))); saved = true }
        catch { issue = "Couldn't save to notes: " + error.localizedDescription }
    }
    private func export() async {
        preparing = true; issue = nil
        defer { preparing = false }
        do {
            if saveNotes && hasUploads && !AppLayout.isDesktop { try await store.uploads.saveToNotes(Set(sources.compactMap(\.uploadID))); saved = true }
            urls = try await ExportBuilder().build(sources: sources, formats: selected, zip: zip && fileCount > 1)
            sharing = !urls.isEmpty
        } catch { issue = "Couldn't export: " + error.localizedDescription }
    }
}

struct FilesShareSheet: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: urls, applicationActivities: nil) }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// UIKit maps document export to the Mac's file destination picker in compatibility mode.
struct FilesSaveSheet: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
        picker.shouldShowFileExtensions = true
        return picker
    }
    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
}
