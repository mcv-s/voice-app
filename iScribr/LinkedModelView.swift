import SwiftUI

struct LinkedModelView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var library: ModelLibrary
    @State private var name = ""
    @State private var address = ""
    @State private var issue: String?

    var body: some View {
        Form {
            Section {
                TextField("Model name", text: $name)
                linkField
            } footer: {
                Text("Use a direct HTTPS link to a standalone CrispASR GGUF for Cohere, Parakeet, SenseVoice, Qwen3-ASR or Voxtral Realtime.")
            }
            .disabled(library.importingLinkedModel)

            Section {
                if library.importingLinkedModel {
                    if let fraction = library.linkedModelProgress {
                        PercentageBar(value: fraction)
                    } else {
                        ProgressView()
                    }
                    Text(library.linkedModelStatus).font(.footnote).foregroundStyle(.secondary)
                    Button("Cancel download", role: .cancel) { library.cancelLinkedModelImport() }
                } else {
                    Button("Download Model") {
                        issue = nil
                        Task {
                            do {
                                _ = try await library.importLinkedModel(name: name, address: address)
                                dismiss()
                            } catch is CancellationError {
                            } catch {
                                if (error as? URLError)?.code != .cancelled { issue = error.localizedDescription }
                            }
                        }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              library.downloading != nil)
                }
                if let issue { Text(issue).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Add your own model")
    }

    @ViewBuilder private var linkField: some View {
        let field = TextField("GGUF link", text: $address).autocorrectionDisabled()
        #if os(iOS)
        field.keyboardType(.URL).textInputAutocapitalization(.never)
        #else
        field
        #endif
    }
}
