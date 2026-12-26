import SwiftUI

struct UploadModelPicker: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var library: ModelLibrary
    @Binding var selection: CaptionModel
    @State private var importing = false
    var recordingAction: (() -> Void)?
    var sharedModels: Set<CaptionModel>?
    private func installed(_ model: CaptionModel) -> Bool {
        sharedModels?.contains(model) ?? ModelCatalog.installed(model)
    }

    var body: some View {
        let groups = ModelGroups(CaptionModel.speechModels.filter(\.canTranscribeFiles), selection: selection)
        List {
            if recordingAction != nil {
                Section { Text("Choose a model to transcribe the saved audio again. The original transcript is kept.").font(.footnote).foregroundStyle(.secondary) }
                if !groups.using.isEmpty { Section("Using") { ForEach(groups.using) { modelRow($0) } } }
                if !groups.downloaded.isEmpty { Section("Downloaded") { ForEach(groups.downloaded) { modelRow($0) } } }
                if !groups.available.isEmpty { Section("Not downloaded") { ForEach(groups.available) { modelRow($0) } } }
            } else {
                Section("Recommended") { ForEach(CaptionModel.recommendedForFiles) { modelRow($0) } }
                Section("All models") {
                    ForEach(CaptionModel.speechModels.filter { $0.canTranscribeFiles && !CaptionModel.recommendedForFiles.contains($0) }) { modelRow($0) }
                }
            }
            if let downloading = library.downloading, !downloading.canTranscribeFiles {
                Section { ModelDownloadState(library: library, model: downloading) }
            }
        }.navigationTitle(recordingAction == nil ? "Transcription model" : "Process recording")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                if let recordingAction {
                    Button(action: recordingAction) {
                        Label("Start processing", systemImage: "sparkles")
                            .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
                    .padding().frame(maxWidth: .infinity).background(.regularMaterial)
                    .disabled(!ModelCatalog.installed(selection))
                }
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(recordingAction == nil ? "Done" : "Cancel") { dismiss() } } }
            .sheet(isPresented: $importing) { VoxNexusImport(library: library) }
            .alert("Model", isPresented: Binding(get: { library.issue != nil }, set: { if !$0 { library.issue = nil } })) { Button("OK") { library.issue = nil } } message: { Text(library.issue ?? "") }
    }
    private func modelRow(_ model: CaptionModel) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 12) {
                Button { choose(model) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.title).font(.headline).foregroundStyle(.primary)
                        ModelRatings(model: model)
                        PersonalModelRating(model: model)
                    }.font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(library.isPending(model))
                ModelAction(library: library, model: model, selected: selection == model, installed: installed(model), selectsMissingModel: sharedModels != nil) { choose(model) }
            }
            ModelDownloadState(library: library, model: model)
        }.padding(.vertical, 6)
    }

    private func choose(_ model: CaptionModel) {
        if installed(model) || sharedModels != nil {
            selection = model
            if recordingAction == nil { dismiss() }
        } else if model == .voxNexus {
            importing = true
        } else {
            library.download(model)
        }
    }
}

