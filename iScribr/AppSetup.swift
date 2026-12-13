import SwiftUI
import UIKit

struct TranscriptionSettingsPage: View {
    @EnvironmentObject private var store: VoiceStore
    var body: some View {
        TranscriptionOptions(library: store.models)
    }
}
private struct TranscriptionOptions: View {
    @EnvironmentObject private var store: VoiceStore
    @ObservedObject var library: ModelLibrary
    @AppStorage("betaSpeakers") private var speakers = false
    var body: some View {
        Form {
            LiveActivityOption(controller: store.liveActivity)
            Section("Listening") { ListeningModeOptions() }
            Section("Live captions") {
                NavigationLink {
                    ModelLibraryView(library: library, notesAI: store.notesAISettings)
                } label: {
                    LabeledContent("Selected Model", value: store.recordingModel?.title ?? "Choose a model")
                }
            }
            Section {
                Toggle("Detect different speakers · Beta", isOn: Binding(get: { speakers }, set: { enabled in
                    speakers = enabled
                    if enabled { library.download(.speakers) }
                    else { library.cancelDownload(.speakers) }
                }))
                if speakers {
                    ModelDownloadState(library: library, model: .speakers)
                    if !library.isPending(.speakers), !ModelCatalog.installed(.speakers) {
                        Button("Retry speaker model download") { library.download(.speakers) }
                    }
                }
            } footer: { Text("Speaker detection works with Moonshine models. Changes apply to the next recording.") }
        }.scrollContentBackground(.hidden).background(VoiceTheme.background).desktopReadingWidth(820).appPageTitle("Transcription settings")
            .alert("Model download", isPresented: Binding(get: { library.issue != nil }, set: { if !$0 { library.issue = nil } })) { Button("OK") { library.issue = nil } } message: { Text(library.issue ?? "") }
    }
}

struct ManageDataPage: View {
    @EnvironmentObject private var store: VoiceStore
    @ObservedObject var library: ModelLibrary
    private var downloaded: [CaptionModel] {
        CaptionModel.allCases.filter { $0.spec != nil && ModelCatalog.installed($0) }.sorted { ($0.spec?.bytes ?? 0) > ($1.spec?.bytes ?? 0) }
    }
    var body: some View {
        List {
            Section {
                ForEach(downloaded) { model in
                    NavigationLink { ModelDetailView(model: model, library: library, notesAI: store.notesAISettings) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 5) { Text(model.title); Text(model.sizeLabel).font(.caption).foregroundColor(.secondary) }
                            Spacer()
                            if store.isSelected(model) { Image(systemName: "checkmark.circle.fill").foregroundColor(VoiceTheme.accent) }
                        }
                    }.swipeActions { Button(role: .destructive) { store.removeModel(model) } label: { Label("Remove download", systemImage: "trash").foregroundColor(.red) }.tint(.red) }
                }
                if downloaded.isEmpty { Text("No downloaded models") }
            } header: { Text("Models · " + ByteCountFormatter.string(fromByteCount: library.downloadedBytes, countStyle: .decimal)) } footer: { Text("Largest first. Swipe left to remove a download. Your only downloaded live voice model is protected.") }

        }.scrollContentBackground(.hidden).background(VoiceTheme.background).desktopReadingWidth(820).appPageTitle("Manage Data")
            .alert("Model", isPresented: Binding(get: { library.issue != nil }, set: { if !$0 { library.issue = nil } })) { Button("OK") { library.issue = nil } } message: { Text(library.issue ?? "") }
    }
}

struct SetupFlow: View {
    @EnvironmentObject private var store: VoiceStore
    @AppStorage("setupComplete") private var complete = false
    @AppStorage("captionSize") private var size = 36.0
    @State private var step = 0
    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 24) {
                PercentageBar(value: Double(step) / 4)
                ScrollView { VStack(alignment: .leading, spacing: 24) {
                    switch step {
                    case 0:
                        Image("iScribrMark").resizable().scaledToFit().frame(height: 95).accessibilityHidden(true)
                        Text("Welcome to iScribr").font(.largeTitle.bold())
                        Text("Read conversations as they happen, or record notes and meetings to return to later.").font(.title3)
                        Label("Transcription stays on this iPhone", systemImage: "iphone")
                        Text("Choose a comfortable text size and an offline model. Model downloads need internet once.").foregroundColor(.secondary)
                    case 1:
                        Text("Make it easy to read").font(.largeTitle.bold())
                        Text("You can change this anytime with the paintbrush.").foregroundColor(.secondary)
                        Slider(value: $size, in: 20...64, step: 1).accessibilityLabel("Transcript text size")
                        Text("\(Int(size)) pt").font(.caption)
                        Group { Text("Your words appear here, clearly and comfortably.").font(.system(size: size, weight: .medium)).frame(maxWidth: .infinity, alignment: .leading).padding() }.background(VoiceTheme.surface, in: RoundedRectangle(cornerRadius: 18))
                    case 2:
                        Text(AppLayout.isDesktop ? "Choose your transcription model" : "Choose your voice model").font(.largeTitle.bold())
                        Text("Both run offline after download. Choose one to download or use an existing model.").foregroundColor(.secondary)
                        SetupModels(library: store.models)
                    case 3:
                        Text("Make it yours").font(.largeTitle.bold())
                        SetupPreferences(notesAI: store.notesAISettings)
                    default:
                        if AppLayout.isDesktop {
                            Text("Ready to transcribe").font(.largeTitle.bold())
                            Label("Upload from Files, Photos, or a link", systemImage: "arrow.up.doc")
                            Label("Review captions alongside your media", systemImage: "captions.bubble")
                            Label("Export text, subtitles, and original media", systemImage: "square.and.arrow.up")
                        } else {
                        Text("Ready for your first recording").font(.largeTitle.bold())
                        Label("Record saves audio and live text", systemImage: "mic.fill")
                        Label("Pause takes a break; mute keeps time with silence", systemImage: "pause.fill")
                        Label("Recordings holds your notes, audio and exports", systemImage: "waveform")
                        Text("You can adjust listening mode and speaker detection in transcription settings.").foregroundColor(.secondary)
                        NavigationLink { TranscriptionSettingsPage() } label: { Label("Customize transcription", systemImage: "waveform") }
                        }
                    }
                } }
                Spacer(minLength: 0)
                HStack {
                    if step > 0 {
                        Button { step -= 1 } label: { Text("Back").padding().contentShape(Rectangle()) }
                    }
                    Button {
                        if step == 4 { complete = true } else { step += 1 }
                    } label: {
                        Text(step == 4 ? "Start using iScribr" : "Continue")
                            .font(.headline).frame(maxWidth: .infinity).padding(18).foregroundColor(.white)
                            .background(VoiceTheme.button, in: RoundedRectangle(cornerRadius: 16)).contentShape(Rectangle())
                    }
                        .disabled(step == 2 && (AppLayout.isDesktop ? !ModelCatalog.installed(UploadPreferences.model) : store.recordingModel == nil))
                }
            }.padding(24).background(VoiceTheme.background).toolbar(.hidden, for: .navigationBar)
        }.tint(VoiceTheme.accent).interactiveDismissDisabled()
    }
}
private struct SetupPreferences: View {
    @EnvironmentObject private var store: VoiceStore
    @ObservedObject var notesAI: NotesAISettings
    @AppStorage("appearanceMode") private var appearance = "system"
    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Picker("Theme", selection: $appearance) { Text("Automatic").tag("system"); Text("Light").tag("light"); Text("Dark green").tag("dark") }.pickerStyle(.segmented)
            Picker("Listening", selection: $store.ambientListening) { Text("Conversation").tag(false); Text("Ambient").tag(true) }.pickerStyle(.segmented)
            Text("Ambient lifts quiet room sound, including TV and distant voices.").font(.footnote).foregroundColor(.secondary)
            Toggle("Automatic titles · Beta", isOn: $notesAI.automaticTitles)
            Toggle("Automatic summaries · Beta", isOn: $notesAI.automaticSummaries)
            Text("Both start off and need an optional local language model. You can generate either manually later.").font(.footnote).foregroundColor(.secondary)
            NavigationLink { AppearancePage() } label: { Label("Font and appearance", systemImage: "textformat") }
        }
    }
}
private struct SetupModels: View {
    @EnvironmentObject private var store: VoiceStore
    @ObservedObject var library: ModelLibrary
    @State private var requested: CaptionModel?
    var body: some View {
        VStack {
            VStack(spacing: 14) {
                if AppLayout.isDesktop { option(.whisperSmall, detail: CaptionModel.whisperSmall.transcriptionDescription) }
                else { option(.fastConformer, detail: CaptionModel.fastConformer.transcriptionDescription) }
                option(.moonshineTiny, detail: CaptionModel.moonshineTiny.transcriptionDescription)
                NavigationLink { ModelLibraryView(library: library, notesAI: store.notesAISettings, liveModelsOnly: !AppLayout.isDesktop) } label: { Label("Choose a different model", systemImage: "square.stack.3d.up") }.padding()
                if !library.message.isEmpty { Text(library.message).font(.footnote).foregroundColor(.secondary) }
                if let model = store.recordingModel { Label("Selected: " + model.title, systemImage: "checkmark.circle.fill").font(.footnote) }
            }
        }.alert("Model", isPresented: Binding(get: { library.issue != nil }, set: { if !$0 { library.issue = nil } })) { Button("OK") { library.issue = nil } } message: { Text(library.issue ?? "") }
    }
    private func option(_ model: CaptionModel, detail: String) -> some View {
        VStack {
            Button {
                requested = model
                let previousModel = store.selectedModel
                library.download(model) {
                    guard requested == model, store.selectedModel == previousModel else { return }
                    if AppLayout.isDesktop { UserDefaults.standard.set(model.id, forKey: "uploadModel") }
                    else { store.selectRecordingModel(model) }
                }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(model.title).font(.headline)
                        Text(detail).font(.subheadline).lineLimit(2)
                    }
                    Spacer()
                    VStack(spacing: 4) {
                        if library.downloading == model { ProgressView().controlSize(.small) }
                        else {
                            let selected = AppLayout.isDesktop ? UploadPreferences.model == model : store.selectedModel == model
                            ModelStatusIcon(model: model, selected: selected).font(.title2)
                        }
                        Text(model.sizeLabel).font(.caption2).foregroundColor(.secondary)
                    }.frame(width: 56)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
                    .background(VoiceTheme.surface, in: RoundedRectangle(cornerRadius: 16)).contentShape(Rectangle())
            }.disabled(library.isPending(model))
            ModelDownloadState(library: library, model: model)
        }

    }
}

struct ShakeToUndo: UIViewControllerRepresentable {
    let action: () -> Void
    func makeUIViewController(context: Context) -> ShakeController { let controller = ShakeController(); controller.action = action; return controller }
    func updateUIViewController(_ controller: ShakeController, context: Context) { controller.action = action }
    final class ShakeController: UIViewController {
        var action: (() -> Void)?
        override var canBecomeFirstResponder: Bool { true }
        override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); becomeFirstResponder() }
        override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) { if motion == .motionShake { action?() } }
    }
}

#if DEBUG
extension VoiceStore {
    func runManagementTestIfRequested() async {
        guard ProcessInfo.processInfo.arguments.contains("--management-test"), Bundle.main.bundleIdentifier == "com.voiceapp.setupqa" else { return }
        var report: [String: Bool] = [:]
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        do {
            let audio = Self.directory.appendingPathComponent("Recordings/qa.wav")
            try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: documents.appendingPathComponent("streaming-fixture.wav"), to: audio)
            let item = Transcript(text: "Recoverable test recording", audioFile: "qa.wav", duration: 6)
            recordings.insert(item, at: 0); delete(item.id)
            report["delete_preserves_audio"] = !recordings.contains(where: { $0.id == item.id }) && FileManager.default.fileExists(atPath: audio.path)
            undoDelete()
            report["undo_restores_recording_and_audio"] = recordings.contains(where: { $0.id == item.id }) && FileManager.default.fileExists(atPath: audio.path)
            selectedModel = .moonshineTiny
            removeModel(.moonshineTiny)
            report["selected_model_removal_switches_to_transducer"] = !ModelCatalog.installed(.moonshineTiny) && selectedModel == .fastConformer
            removeModel(.fastConformer)
            report["last_live_model_removal_explains_reason"] = ModelCatalog.installed(.fastConformer) && models.issue?.contains("only downloaded live") == true
            models.issue = nil
            UserDefaults.standard.set(true, forKey: "setupComplete")
            report["reset_succeeds"] = await resetApp()
            report["reset_starts_setup_without_model_download"] = !UserDefaults.standard.bool(forKey: "setupComplete") && selectedModel == .fastConformer && models.downloadedBytes == 0 && recordings.isEmpty && !FileManager.default.fileExists(atPath: audio.path)
        } catch { report["unexpected_error"] = false; self.error = error.localizedDescription }
        report["passed"] = !report.values.contains(false)
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: documents.appendingPathComponent("management-result.json")) }
    }
}
#endif
