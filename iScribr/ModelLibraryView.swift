import SwiftUI

struct ModelLibraryView: View {
    @EnvironmentObject private var store: VoiceStore
    @ObservedObject var library: ModelLibrary
    @ObservedObject var notesAI: NotesAISettings
    @AppStorage("modelLibrarySort") private var sort = ModelLibrarySort.speed
    @State private var showingBenchmarks = false
    @State private var pendingSelection: CaptionModel?
    var uploadSelection: Binding<CaptionModel>?
    var titlesAndSummaries = false
    var showsTitlesAndSummariesLink = true

    var body: some View {
        let models = titlesAndSummaries ? CaptionModel.notesModels : CaptionModel.speechModels
        List {
            if titlesAndSummaries {
                Section {
                    Label("Beta models for automatic titles and recording summaries. Enable these features in Beta settings.", systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if !titlesAndSummaries { Section { ModelRatingsBanner() } }
            ModelLibraryRows(models: models, sort: titlesAndSummaries ? nil : sort, selection: selection, row: row)
            if !titlesAndSummaries && showsTitlesAndSummariesLink {
                Section {
                    NavigationLink {
                        ModelLibraryView(library: library, notesAI: notesAI, titlesAndSummaries: true)
                    } label: {
                        Label("Titles & summaries", systemImage: "sparkles")
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                }
                Section {
                    NavigationLink {
                        LinkedModelView(library: library)
                    } label: {
                        Label("Add your own model", systemImage: "link.badge.plus")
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
        .modifier(ModelSelectionAlert(library: library, pendingSelection: $pendingSelection))
    }

    private var selection: CaptionModel? {
        if titlesAndSummaries { return notesAI.selectedModel }
        return uploadSelection?.wrappedValue ?? store.currentSpeechModel
    }

    private func row(_ model: CaptionModel) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 12) {
                NavigationLink {
                    ModelDetailView(model: model, library: library, notesAI: notesAI, uploadSelection: uploadSelection)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.title).font(.headline.bold()).foregroundStyle(.primary)
                        if !model.isNotesAI { ModelRatings(model: model) }
                        PersonalModelRating(model: model)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }
                ModelAction(library: library, model: model, selected: ModelCatalog.installed(model) && selection == model,
                            useLabel: modelUseLabel(model, choosingForUpload: uploadSelection != nil)) {
                    useOrDownload(model, store: store, library: library, pendingSelection: $pendingSelection, uploadSelection: uploadSelection)
                }
            }
            ModelDownloadState(library: library, model: model)
        }.padding(.vertical, 6)
    }
}

struct ModelDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: VoiceStore
    let model: CaptionModel
    @ObservedObject var library: ModelLibrary
    @ObservedObject var notesAI: NotesAISettings
    @State private var pendingSelection: CaptionModel?

    var uploadSelection: Binding<CaptionModel>?

    private func actionTitle(installed: Bool, selected: Bool) -> String {
        if selected { return "Using Model" }
        if !installed { return "Download Model" }
        return modelUseLabel(model, choosingForUpload: uploadSelection != nil)
    }

    var body: some View {
        Form {
            Section {
                Text(model.title).font(.title2.bold())
                Text(model.transcriptionDescription)
                Link(destination: model.spec?.source ?? CaptionModel.appleSpeechSource) {
                    Label(model.isLinked ? "Download source" : "Source & license", systemImage: model.isLinked ? "link" : "c.circle")
                }
                if !model.isNotesAI && model != .speakers {
                    ModelScoreDetail(model: model)
                }
                PersonalModelRating(model: model, editable: true)
            }
            if model == .graniteTurbo { Section { GraniteAcceleration(library: library) } }
            if model == .apple {
                Section {
                    Label("Apple manages the on-device English speech resources in system settings.", systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section {
                if model != .speakers {
                    let installed = ModelCatalog.installed(model)
                    let selection = model.isNotesAI ? notesAI.selectedModel : (uploadSelection?.wrappedValue ?? store.currentSpeechModel)
                    let selected = installed && selection == model
                    Button {
                        if installed, let uploadSelection {
                            uploadSelection.wrappedValue = model
                            dismiss()
                            return
                        }
                        useOrDownload(model, store: store, library: library, pendingSelection: $pendingSelection, uploadSelection: uploadSelection)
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
        .modifier(ModelSelectionAlert(library: library, pendingSelection: $pendingSelection))
    }
}

private func modelUseLabel(_ model: CaptionModel, choosingForUpload: Bool) -> String {
    !AppLayout.isDesktop && !choosingForUpload && model.isFileOnly ? "Use for uploads" : "Use model"
}

@MainActor
private func useOrDownload(_ model: CaptionModel, store: VoiceStore, library: ModelLibrary, pendingSelection: Binding<CaptionModel?>, uploadSelection: Binding<CaptionModel>?) {
    if !ModelCatalog.installed(model) {
        library.download(model)
    } else if let uploadSelection {
        if uploadSelection.wrappedValue != model { uploadSelection.wrappedValue = model }
    } else if model != (model.isNotesAI ? store.notesAISettings.selectedModel : store.currentSpeechModel) {
        if !AppLayout.isDesktop && model.isSpeechModel && !model.isLive && !model.isFileOnly {
            pendingSelection.wrappedValue = model
        } else {
            store.selectModel(model)
        }
    }
}

private struct ModelSelectionAlert: ViewModifier {
    @EnvironmentObject private var store: VoiceStore
    @ObservedObject var library: ModelLibrary
    @Binding var pendingSelection: CaptionModel?

    func body(content: Content) -> some View {
        let presented = Binding(
            get: { pendingSelection != nil || library.issue != nil },
            set: { if !$0 { pendingSelection = nil; library.issue = nil } }
        )
        let selection = pendingSelection
        return content.alert(selection.map { "Use \($0.title)?" } ?? "Model", isPresented: presented) {
            if let selection {
                Button("Use model") { store.selectModel(selection) }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK") { library.issue = nil }
            }
        } message: {
            if selection != nil {
                Text("This model is designed for uploaded files. Live captions can take longer to appear.")
            } else {
                Text(library.issue ?? "")
            }
        }
    }
}
