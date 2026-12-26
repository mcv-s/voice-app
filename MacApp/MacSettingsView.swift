import AppKit
import SwiftUI

struct MacSettingsView: View {
    @ObservedObject var store: MacStore
    var body: some View {
        TabView {
            MacGeneralSettings(store: store).tabItem { Label("General", systemImage: "gearshape") }
            NavigationStack { MacModelsView(store: store, purpose: .library) }.tabItem { Label("Models", systemImage: "cpu") }
            MacWatchSettings(service: store.watcher, store: store).tabItem { Label("Watch Folders", systemImage: "folder.badge.gearshape") }
            MacAppearanceSettings().tabItem { Label("Appearance", systemImage: "textformat") }
            MacStorageSettings(store: store).tabItem { Label("Storage & Privacy", systemImage: "internaldrive") }
        }.frame(width: 730, height: 570)
    }
}

private struct MacGeneralSettings: View {
    @ObservedObject var store: MacStore
    @AppStorage("uploadModel") private var model = UploadPreferences.defaultModel.rawValue
    var body: some View {
        Form {
            Section("Transcription") {
                Picker("Default model", selection: $model) {
                    ForEach(CaptionModel.recommendedForFiles) { Text($0.title).tag($0.id) }
                    ForEach(CaptionModel.allCases.filter { $0.canTranscribeFiles && !CaptionModel.recommendedForFiles.contains($0) }) { Text($0.title).tag($0.id) }
                }
                Text("Used for new imports. Models download when first needed; transcription runs locally.").font(.callout).foregroundStyle(.secondary)
            }
            Section { ProfanityFilterSetting() }
            Section("Queue") {
                LabeledContent("Processing", value: store.paused ? "Paused after current file" : "Automatic")
                Button(store.paused ? "Resume Queue" : "Pause After Current File") { store.togglePause() }
                Text("Closing the window keeps iScribr running. Quit from the app menu to stop; completed sections resume next time.").foregroundStyle(.secondary)
            }
            Section("Keyboard shortcuts") {
                LabeledContent("Import files", value: "⌘O")
                LabeledContent("Add to queue", value: "⇧⌘O")
                LabeledContent("Transcribe selection", value: "⌘Return")
                LabeledContent("Export selection", value: "⇧⌘E")
                LabeledContent("Settings", value: "⌘,")
            }
        }.formStyle(.grouped)
    }
}

enum MacModelPurpose { case library, transcription, titlesAndSummaries }

struct MacModelsView: View {
    @ObservedObject var store: MacStore
    @ObservedObject private var library: ModelLibrary
    var purpose: MacModelPurpose
    var selection: Binding<CaptionModel>?
    @AppStorage("uploadModel") private var defaultModel = UploadPreferences.defaultModel.id
    @State private var importingVoxNexus = false
    @State private var details: CaptionModel?
    @AppStorage("modelLibrarySort") private var sort = ModelLibrarySort.speed
    @State private var showingBenchmarks = false

    init(store: MacStore, purpose: MacModelPurpose, selection: Binding<CaptionModel>? = nil) {
        self.store = store
        library = store.models
        self.purpose = purpose
        self.selection = selection
    }

    private var current: CaptionModel { selection?.wrappedValue ?? CaptionModel(rawValue: defaultModel) ?? UploadPreferences.defaultModel }

    var body: some View {
        let models = purpose == .titlesAndSummaries ? CaptionModel.notesModels : CaptionModel.speechModels
        List {
            if purpose == .titlesAndSummaries {
                Section { Label("Beta models for automatic titles and recording summaries on iPhone.", systemImage: "info.circle").font(.callout).foregroundStyle(.secondary) }
            }
            if purpose != .titlesAndSummaries { Section { ModelRatingsBanner() } }
            ModelLibraryRows(models: models, sort: purpose == .titlesAndSummaries ? nil : sort,
                             selection: purpose == .titlesAndSummaries ? nil : current, row: row)
            if purpose == .library {
                Section {
                    NavigationLink {
                        MacModelsView(store: store, purpose: .titlesAndSummaries).navigationTitle("Titles & Summaries")
                    } label: {
                        Label("Titles & Summaries", systemImage: "sparkles")
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                }
                Section {
                    NavigationLink {
                        LinkedModelView(library: library)
                    } label: {
                        Label("Add your own model", systemImage: "link.badge.plus")
                    }
                }
                Color.clear.frame(height: 22).listRowBackground(Color.clear).accessibilityHidden(true)
            }
        }.listStyle(.inset)
            .toolbar {
                if purpose != .titlesAndSummaries {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button { showingBenchmarks = true } label: { Image(systemName: "info.circle") }
                            .help("About model accuracy and speed")
                        ModelSortMenu(sort: $sort)
                        ModelRatingOptions()
                    }
                }
            }
            .sheet(isPresented: $showingBenchmarks) {
                NavigationStack { ModelBenchmarkInfo() }.frame(width: 440, height: 380)
            }
            .sheet(item: $details) { model in
                VStack(alignment: .leading, spacing: 14) {
                    Text(model.title).font(.title2.bold()).foregroundStyle(.primary)
                    Text(model.transcriptionDescription)
                    Link(destination: model.spec?.source ?? CaptionModel.appleSpeechSource) {
                        Label(model.isLinked ? "Download source" : "Source & license", systemImage: model.isLinked ? "link" : "c.circle")
                    }
                    PersonalModelRating(model: model, editable: true)
                    if model == .graniteTurbo { GraniteAcceleration(library: library) }
                    if !model.isNotesAI {
                        ModelScoreDetail(model: model)
                        if model == .apple {
                            Label("Apple manages the on-device English speech resources in System Settings.", systemImage: "info.circle")
                                .foregroundStyle(.secondary)
                        }
                        let installed = ModelCatalog.installed(model)
                        Button {
                            if model == .voxNexus && !installed { importingVoxNexus = true; return }
                            choose(model)
                            if installed && purpose == .transcription { details = nil }
                        } label: {
                            HStack {
                                Text(installed && current == model ? "Using Model" : installed ? "Use model" : model == .voxNexus ? "Import model" : "Download Model")
                                Spacer()
                                VStack(spacing: 2) {
                                    if library.downloading == model { ProgressView().controlSize(.small) }
                                    else { ModelStatusIcon(model: model, selected: current == model).font(.title2) }
                                    Text(model.sizeLabel).font(.caption2).foregroundStyle(.secondary)
                                }.frame(width: 56)
                            }.frame(minHeight: 44).contentShape(Rectangle())
                        }.disabled(!model.isSupported || library.isPending(model))
                            .sheet(isPresented: $importingVoxNexus) { VoxNexusImport(library: library) }
                            .accessibilityAddTraits(installed && current == model ? .isSelected : [])
                        ModelDownloadState(library: library, model: model)
                    }
                    HStack {
                        Spacer()
                        Button("Done") { details = nil }.keyboardShortcut(.defaultAction)
                    }
                }.padding(22).frame(width: 390)
            }
            .alert("Model", isPresented: Binding(get: { library.issue != nil }, set: { if !$0 { library.issue = nil } })) {
                Button("OK") { library.issue = nil }
            } message: { Text(library.issue ?? "") }
    }

    private func row(_ model: CaptionModel) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 16) {
                Button {
                    details = model
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.title).font(.headline.bold()).foregroundStyle(.primary)
                        if !model.isNotesAI { ModelRatings(model: model) }
                        PersonalModelRating(model: model)
                    }.font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
                ModelAction(library: library, model: model, selected: current == model, available: purpose != .titlesAndSummaries) { choose(model) }
            }
            ModelDownloadState(library: library, model: model)
        }.padding(.vertical, 6)
            .contextMenu {
                Button("Model Details") { details = model }
                if model.spec != nil, ModelCatalog.installed(model) {
                    Button(role: .destructive) { library.remove(model) } label: {
                        Label("Remove Download", systemImage: "trash")
                    }.disabled(store.active?.job.model == model)
                }
            }
    }

    private func choose(_ model: CaptionModel) {
        guard model.canTranscribeFiles, !library.isPending(model) else { return }
        if !ModelCatalog.installed(model) { library.download(model) }
        else if let selection { if selection.wrappedValue != model { selection.wrappedValue = model } }
        else { defaultModel = model.id }
    }
}

struct MacWatchSettings: View {
    @ObservedObject var service: WatchFolderService
    @ObservedObject var store: MacStore
    @AppStorage("watchProcessExisting") private var existing = false
    var body: some View {
        Form {
            Section {
                Text("New audio and video files are transcribed automatically, then saved beside the original with the same base name.").foregroundStyle(.secondary)
                Toggle("Include existing files when adding a folder", isOn: $existing)
                Button("Add Watch Folder…") { service.chooseFolder(processExisting: existing) }
            }
            ForEach(service.folders) { rule in
                Section {
                    Toggle("Watch this folder", isOn: binding(rule, \.enabled))
                    LabeledContent("Folder") { Text(rule.path).textSelection(.enabled).lineLimit(2).truncationMode(.middle) }
                    HStack {
                        Button("Show in Finder") { service.reveal(rule.id) }
                        Spacer()
                        Button("Remove Watch Folder", role: .destructive) { service.remove(rule.id) }
                    }
                    Picker("Model", selection: binding(rule, \.model)) { ForEach(CaptionModel.allCases.filter { $0.canTranscribeFiles }) { Text($0.title).tag($0) } }
                    MacFormatPicker(formats: Binding(get: { rule.formats }, set: { var changed = rule; changed.formats = $0; service.update(changed) }), includeMedia: false)
                    if rule.formats.count > 1 { Toggle("Package formats as ZIP", isOn: binding(rule, \.zip)) }
                    if (rule.formats.contains(.srt) || rule.formats.contains(.vtt)) && rule.model.spec?.family != "whisper" { Text("This model provides phrase timing. Choose Whisper for word-aligned subtitles.").font(.caption).foregroundStyle(.secondary) }
                    Text(service.status[rule.id] ?? (rule.enabled ? "Watching for new media" : "Paused")).font(.callout).foregroundStyle(.secondary)
                    Text("Example: Interview.mp3 → Interview." + (rule.zip && rule.formats.count > 1 ? "zip" : ExportFormat.allCases.first(where: { rule.formats.contains($0) })?.rawValue ?? "txt")).font(.caption).foregroundStyle(.secondary)
                } header: { Text(URL(fileURLWithPath: rule.path).lastPathComponent) }
            }
            Section { Text("iScribr waits until a file finishes copying. Monitoring continues when its window is closed and catches new files after relaunch. Existing output files are preserved; conflicts receive a numbered name.").font(.callout).foregroundStyle(.secondary) }
        }.formStyle(.grouped)
            .alert("Watch Folder", isPresented: Binding(get: { service.issue != nil }, set: { if !$0 { service.issue = nil } })) { Button("OK") { service.issue = nil } } message: { Text(service.issue ?? "") }
    }
    private func binding<Value>(_ rule: WatchedFolder, _ path: WritableKeyPath<WatchedFolder, Value>) -> Binding<Value> {
        Binding(get: { rule[keyPath: path] }, set: { var changed = rule; changed[keyPath: path] = $0; service.update(changed) })
    }
}

struct MacFormatPicker: View {
    @Binding var formats: Set<ExportFormat>
    var includeMedia = true
    var available = Set(ExportFormat.allCases)
    var body: some View {
        LabeledContent("File formats") {
            VStack(alignment: .leading, spacing: 7) {
                ForEach(ExportFormat.allCases.filter { includeMedia || !$0.isMedia }) { format in
                    Toggle(format.title, isOn: Binding(get: { formats.contains(format) }, set: { value in
                        if value { formats.insert(format) } else if formats.count > 1 { formats.remove(format) }
                    })).toggleStyle(.checkbox).disabled(!available.contains(format))
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct MacAppearanceSettings: View {
    @AppStorage("macAppearance") private var appearance = "system"
    @AppStorage("macTranscriptSize") private var size = 17.0
    @AppStorage("macTranscriptFont") private var font = "system"
    var body: some View {
        Form {
            Picker("Appearance", selection: $appearance) { Text("System").tag("system"); Text("Light").tag("light"); Text("Dark").tag("dark") }
            Picker("Transcript font", selection: $font) { Text("System").tag("system"); Text("Serif").tag("serif"); Text("Monospaced").tag("monospaced") }
            LabeledContent("Transcript size") { Slider(value: $size, in: 12...30, step: 1); Text("\(Int(size)) pt").monospacedDigit().frame(width: 48) }
            Text("Transcript text remains editable at all times. Font settings apply to this Mac.").foregroundStyle(.secondary)
        }.formStyle(.grouped)
    }
}

private struct MacStorageSettings: View {
    @ObservedObject var store: MacStore
    @ObservedObject private var models: ModelLibrary
    init(store: MacStore) { self.store = store; models = store.models }
    var body: some View {
        Form {
            Section("Storage") {
                LabeledContent("Downloaded models", value: ByteCountFormatter.string(fromByteCount: models.downloadedBytes, countStyle: .file))
                ForEach(CaptionModel.allCases.filter { $0.spec != nil && ModelCatalog.installed($0) }) { model in
                    LabeledContent(model.title) {
                        Button("Remove", role: .destructive) { models.remove(model) }
                            .disabled(store.active?.job.model == model)
                    }
                }
                Button("Show Local Library in Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: AppStoragePaths.directory.path) }
                Text("Original media, transcripts, and recoverable deleted uploads stay in the local library. Downloaded models can be removed from the Models pane.").foregroundStyle(.secondary)
            }
            Section("Privacy") {
                Text("Transcription runs locally on this Mac. Model downloads contact their hosting services; your media is not uploaded for inference. Watch folders write only the output formats you choose.")
                Text("Native macOS app · Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""))").font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
    }
}
