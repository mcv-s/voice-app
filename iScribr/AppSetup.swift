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
    @AppStorage(RecordingRetention.key) private var recordingRetention = RecordingRetention.ask
    var body: some View {
        Form {
            LiveActivityOption(controller: store.liveActivity)
            Section("Listening") { ListeningModeOptions() }
            Section {
                Picker("Keeping Recordings", selection: $recordingRetention) {
                    Text("Ask").tag(RecordingRetention.ask)
                    Text("Always Keep").tag(RecordingRetention.alwaysKeep)
                    Text("Always Delete").tag(RecordingRetention.alwaysDelete)
                }
            } footer: { Text("Deleted recordings go to Recently Deleted.") }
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
            Section { ProfanityFilterSetting() }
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
                            if store.currentSpeechModel == model { Image(systemName: "checkmark.circle.fill").foregroundColor(VoiceTheme.accent) }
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
    @ObservedObject var library: ModelLibrary
    @AppStorage("captionSize") private var size = 36.0
    @State private var step = 0
    let prepareRecordingModel: () -> Void
    let finish: () -> Void
    private let lastStep = 2

    private var recordingModelReady: Bool { ModelCatalog.installed(.fastConformer) }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 24) {
                PercentageBar(value: Double(step) / Double(lastStep))
                ScrollView { VStack(alignment: .leading, spacing: 24) {
                    switch step {
                    case 0:
                        Image("iScribrMark").resizable().scaledToFit().frame(height: 95).accessibilityHidden(true)
                        Text("Welcome to iScribr").font(.largeTitle.bold())
                        Text("Read conversations as they happen, or record notes and meetings to return to later.").font(.title3)
                        Label("Transcription stays on this iPhone", systemImage: "iphone")
                        Text("Set your text size while iScribr downloads its offline recording model. The download needs an internet connection.").foregroundColor(.secondary)
                    case 1:
                        Text("Make it easy to read").font(.largeTitle.bold())
                        Text("You can change this anytime with the paintbrush.").foregroundColor(.secondary)
                        Slider(value: $size, in: 20...64, step: 1).accessibilityLabel("Transcript text size")
                        Text("\(Int(size)) pt").font(.caption)
                        Group { Text("Your words appear here, clearly and comfortably.").font(.system(size: size, weight: .medium)).frame(maxWidth: .infinity, alignment: .leading).padding() }.background(VoiceTheme.surface, in: RoundedRectangle(cornerRadius: 18))
                    default:
                        Text(recordingModelReady ? "Ready for your first recording" : "Preparing your first recording")
                            .font(.largeTitle.bold())
                        if recordingModelReady {
                            Label("Record saves audio and live text", systemImage: "mic.fill")
                            Label("Pause takes a break; mute keeps time with silence", systemImage: "pause.fill")
                            Label("Recordings holds your notes, audio and exports", systemImage: "waveform")
                            Text("You can adjust listening mode and speaker detection in transcription settings.").foregroundColor(.secondary)
                        } else {
                            Text("FastConformer Transducer runs offline after download.").foregroundColor(.secondary)
                            ModelDownloadState(library: library, model: .fastConformer)
                            if !library.isPending(.fastConformer) {
                                if let issue = library.issue { Text(issue).font(.footnote).foregroundColor(.secondary) }
                                Button("Retry download", action: prepareRecordingModel)
                            }
                        }
                    }
                } }
                Spacer(minLength: 0)
                HStack {
                    if step > 0 {
                        Button { step -= 1 } label: { Text("Back").padding().contentShape(Rectangle()) }
                    }
                    Button {
                        if step == lastStep { finish() } else { step += 1 }
                    } label: {
                        Text(step == lastStep ? "Start using iScribr" : "Continue")
                            .font(.headline).frame(maxWidth: .infinity).padding(18).foregroundColor(.white)
                            .background(VoiceTheme.button, in: RoundedRectangle(cornerRadius: 16)).contentShape(Rectangle())
                    }
                        .disabled(step == lastStep && !recordingModelReady)
                }
            }.padding(24).background(VoiceTheme.background).toolbar(.hidden, for: .navigationBar)
        }.tint(VoiceTheme.accent).interactiveDismissDisabled()
            .onAppear(perform: prepareRecordingModel)
    }
}
struct ShakeToUndo: UIViewControllerRepresentable {
    let action: () -> Void
    func makeUIViewController(context: Context) -> ShakeController { let controller = ShakeController(); controller.action = action; return controller }
    func updateUIViewController(_ controller: ShakeController, context: Context) { controller.action = action }
    final class ShakeController: UIViewController {
        var action: (() -> Void)?
        override var canBecomeFirstResponder: Bool { true }
        override func viewDidLoad() {
            super.viewDidLoad()
            NotificationCenter.default.addObserver(self, selector: #selector(restoreShakeResponder),
                name: UIResponder.keyboardDidHideNotification, object: nil)
        }
        override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); becomeFirstResponder() }
        @objc private func restoreShakeResponder() {
            if view.window?.isKeyWindow == true { becomeFirstResponder() }
        }
        override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
            if motion == .motionShake { action?() }
            else { super.motionEnded(motion, with: event) }
        }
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
            UserDefaults.standard.set(4, forKey: CaptionModel.moonshineTiny.personalRatingKey)
            UserDefaults.standard.set(2, forKey: CaptionModel.fastConformer.personalRatingKey)
            selectedModel = .moonshineTiny
            removeModel(.moonshineTiny)
            report["personal_rating_survives_removal"] = !ModelCatalog.installed(.moonshineTiny)
                && UserDefaults.standard.integer(forKey: CaptionModel.moonshineTiny.personalRatingKey) == 4
            UserDefaults.standard.set(0, forKey: CaptionModel.moonshineTiny.personalRatingKey)
            report["clear_rating_without_download"] = UserDefaults.standard.integer(forKey: CaptionModel.moonshineTiny.personalRatingKey) == 0
                && UserDefaults.standard.integer(forKey: CaptionModel.fastConformer.personalRatingKey) == 2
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
