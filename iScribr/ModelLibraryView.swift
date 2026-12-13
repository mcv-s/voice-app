import SwiftUI

struct ModelLibraryView: View {
    @EnvironmentObject private var store: VoiceStore
    @ObservedObject var library: ModelLibrary
    @ObservedObject var notesAI: NotesAISettings
    @AppStorage("modelLibrarySort") private var sort = ModelLibrarySort.downloaded
    @State private var showingBenchmarks = false
    var titlesAndSummaries = false
    var liveModelsOnly = false

    var body: some View {
        let models = titlesAndSummaries ? CaptionModel.notesModels : CaptionModel.speechModels
        let visible = liveModelsOnly ? models.filter(\.isLive) : models
        List {
            if titlesAndSummaries {
                Section {
                    Label("Beta models for automatic titles and recording summaries. Enable these features in Beta settings.", systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if !titlesAndSummaries { Section { ModelRatingsBanner() } }
            ModelLibraryRows(models: visible, sort: titlesAndSummaries ? .downloaded : sort, selected: store.isSelected, row: row)
            if !titlesAndSummaries && !liveModelsOnly {
                Section {
                    NavigationLink {
                        ModelLibraryView(library: library, notesAI: notesAI, titlesAndSummaries: true)
                    } label: {
                        Label("Titles & summaries", systemImage: "sparkles")
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                }
                Color.clear.frame(height: 22).listRowBackground(Color.clear).listRowSeparator(.hidden).accessibilityHidden(true)
            }
        }
        .scrollContentBackground(.hidden).background(VoiceTheme.background).desktopReadingWidth(820)
        .appPageTitle(titlesAndSummaries ? "Titles & summaries" : "Models")
        .toolbar {
            if !titlesAndSummaries {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button { showingBenchmarks = true } label: { Image(systemName: "info.circle") }
                        .accessibilityLabel("About model accuracy and speed")
                    ModelSortMenu(sort: $sort)
                    ModelRatingOptions()
                }
            }
        }
        .sheet(isPresented: $showingBenchmarks) {
            NavigationStack { ModelBenchmarkInfo() }
        }
        .alert("Model", isPresented: Binding(get: { library.issue != nil }, set: { if !$0 { library.issue = nil } })) {
            Button("OK") { library.issue = nil }
        } message: { Text(library.issue ?? "") }
    }

    private func row(_ model: CaptionModel) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 12) {
                NavigationLink {
                    ModelDetailView(model: model, library: library, notesAI: notesAI)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.title).font(.headline.bold()).foregroundStyle(.primary)
                        if !model.isNotesAI { ModelRatings(model: model) }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }
                ModelAction(library: library, model: model, selected: store.isSelected(model)) {
                    if !ModelCatalog.installed(model) { library.download(model) }
                    else { store.selectModel(model) }
                }
            }
            ModelDownloadState(library: library, model: model)
        }.padding(.vertical, 6)
    }
}

struct ModelDetailView: View {
    @EnvironmentObject private var store: VoiceStore
    let model: CaptionModel
    @ObservedObject var library: ModelLibrary
    @ObservedObject var notesAI: NotesAISettings

    private func actionTitle(installed: Bool, selected: Bool) -> String {
        if selected { return "Using Model" }
        if !installed { return "Download Model" }
        if !AppLayout.isDesktop && !model.isLive && !model.isNotesAI { return "Use for uploads" }
        return "Use model"
    }

    var body: some View {
        Form {
            Section {
                Text(model.title).font(.title2.bold())
                Text(model.transcriptionDescription)
                Link(destination: model.spec?.source ?? CaptionModel.appleSpeechSource) {
                    Label("Source & license", systemImage: "c.circle")
                }
                if !model.isNotesAI && model != .speakers {
                    ModelScoreDetail(model: model)
                }
            }
            if model == .apple {
                Section {
                    Label("Apple manages the on-device English speech resources in system settings.", systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section {
                if model != .speakers {
                    let installed = ModelCatalog.installed(model)
                    let selected = store.isSelected(model)
                    Button {
                        if !installed { library.download(model) }
                        else { store.selectModel(model) }
                    } label: {
                        HStack {
                            Text(actionTitle(installed: installed, selected: selected))
                            Spacer()
                            VStack(spacing: 2) {
                                if library.downloading == model { ProgressView() }
                                else { ModelStatusIcon(model: model, selected: selected).font(.title2) }
                                Text(model.sizeLabel).font(.caption2).foregroundStyle(.secondary)
                            }.frame(width: 56)
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .disabled(!model.isSupported || library.isPending(model))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("use-model")
                }
                ModelDownloadState(library: library, model: model)
                if ModelCatalog.installed(model), model != .apple {
                    Button(role: .destructive) { store.removeModel(model) } label: {
                        Label("Remove model", systemImage: "trash")
                    }
                }
            }
        }
        .scrollContentBackground(.hidden).background(VoiceTheme.background).desktopReadingWidth(820).appPageTitle("Model")
        .alert("Model", isPresented: Binding(get: { library.issue != nil }, set: { if !$0 { library.issue = nil } })) {
            Button("OK") { library.issue = nil }
        } message: { Text(library.issue ?? "") }
    }
}
