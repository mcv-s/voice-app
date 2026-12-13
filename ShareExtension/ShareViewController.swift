import SwiftUI
import UIKit

final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        preferredContentSize = CGSize(width: 440, height: 510)
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        let host = UIHostingController(rootView: ShareStartPage(providers: providers) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        })
        addChild(host)
        view.addSubview(host.view)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        host.didMove(toParent: self)
    }
}

private struct ShareStartPage: View {
    let providers: [NSItemProvider]
    let finish: () -> Void
    @StateObject private var playback = MediaPlayback()
    @StateObject private var library = ModelLibrary(prepareStorage: false)
    @State private var model = CaptionModel.whisperSmall
    @State private var batch: SharedImport?
    @State private var issue: String?
    @State private var choosing = false
    @State private var submitting = false
    @State private var started = false
    @State private var snapshot: ShareModelSnapshot?

    private var installed: Set<CaptionModel> {
        Set(snapshot?.installed.compactMap(CaptionModel.init(rawValue:)) ?? []).union([.apple])
    }
    private var name: String {
        if let batch, batch.files.count > 1 { return "(batch.files.count) shared files" }
        let first = batch?.files.first
        return first?.displayName ?? first?.remoteURL?.lastPathComponent ?? "Shared media"
    }

    var body: some View {
        NavigationStack {
            Group {
                if let batch, !started {
                    TranscriptionStartView(
                        playback: batch.files.count == 1 ? playback : nil,
                        name: name, model: model, installed: installed.contains(model),
                        disabled: submitting, message: issue,
                        showModelPicker: { choosing = true }, start: start
                    ) {
                        if submitting { ProgressView() }
                    }
                } else if let issue {
                    VStack(spacing: 14) {
                        Label(issue, systemImage: "info.circle")
                        Button(action: finish) {
                            Text("Done").font(.headline).foregroundStyle(.white)
                                .frame(maxWidth: .infinity).padding(20)
                                .background(VoiceTheme.button, in: RoundedRectangle(cornerRadius: 16))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }.padding(24).multilineTextAlignment(.center)
                } else {
                    VStack(spacing: 14) {
                        ProgressView().controlSize(.regular)
                        Text(started ? "Queuing transcription…" : "Loading shared media…").foregroundStyle(.secondary)
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(VoiceTheme.background)
                .navigationTitle(batch == nil ? "iScribr" : name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") {
                            if let batch, !started { try? ShareInbox.updateReview(batch.id, modelID: model.id, start: false) }
                            finish()
                        }.disabled(submitting)
                    }
                }
                .sheet(isPresented: $choosing) {
                    NavigationStack {
                        UploadModelPicker(library: library, selection: $model, sharedModels: installed)
                    }
                }
                .onChange(of: model) { newValue in
                    if let batch { try? ShareInbox.updateReview(batch.id, modelID: newValue.id, start: false) }
                }
                .task { await load() }
                .onDisappear {
                    playback.stop()
                    if let batch, !started { try? ShareInbox.updateReview(batch.id, modelID: model.id, start: false) }
                }
        }.tint(VoiceTheme.accent)
            .preferredColorScheme(snapshot?.appearance == "dark" ? .dark : snapshot?.appearance == "light" ? .light : nil)
    }

    private func load() async {
        guard batch == nil, issue == nil else { return }
        let snapshot = ShareInbox.modelSnapshot()
        self.snapshot = snapshot
        if let preferred = snapshot?.preferred, let chosen = CaptionModel(rawValue: preferred), chosen.canTranscribeFiles { model = chosen }
        do {
            let batch = try await ShareInbox.receive(providers, reviewModelID: model.id)
            try await Task.sleep(nanoseconds: 500_000_000)
            self.batch = batch
            if batch.files.count == 1, let file = batch.files.first {
                if let filename = file.filename {
                    let folder = try ShareInbox.directory().appendingPathComponent(batch.id.uuidString, isDirectory: true)
                    playback.load(folder.appendingPathComponent(filename))
                } else { playback.load(file.remoteURL) }
            }
        } catch is CancellationError {
            return
        } catch { issue = error.localizedDescription }
    }

    private func start() {
        guard let batch, !submitting else { return }
        submitting = true
        Task {
            defer { submitting = false }
            do {
                try ShareInbox.updateReview(batch.id, modelID: model.id, start: true)
                started = true
                playback.stop()
                do {
                    try await ShareProcessingRequest.submit()
                    finish()
                } catch {
                    issue = "Transcription is queued. Open iScribr to start processing."
                }
            } catch {
                issue = "The shared file couldn’t be updated. Open iScribr to continue."
            }
        }
    }
}
