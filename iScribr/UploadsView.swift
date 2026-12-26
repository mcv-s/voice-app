import SwiftUI
import UniformTypeIdentifiers
import PhotosUI

struct UploadsView: View {
    @EnvironmentObject private var store: VoiceStore
    @ObservedObject var queue: UploadQueue
    @AppStorage("uploadModel") private var modelID = UploadPreferences.defaultModel.rawValue
    @State private var path: [UUID] = []
    @State private var picker = false
    @State private var photosPicker = false
    @State private var batch = false
    @State private var linkPrompt = false
    @State private var link = ""
    @State private var selecting = false
    @State private var selected = Set<UUID>()
    @State private var export = false
    @State private var deletePrompt = false
    @State private var pendingDeletion = Set<UUID>()
    @State private var deletingActive = false
    @State private var modelPicker = false
    @State private var targeted = false
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    private var visibleJobs: [UploadJob] {
        let hits = queue.matching(search)
        return queue.jobs.filter {
            search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) ||
            $0.status.label.localizedCaseInsensitiveContains(search) || hits?.contains($0.id) == true
        }
    }
    private var model: CaptionModel { CaptionModel(rawValue: modelID) ?? UploadPreferences.defaultModel }
    private var readyExports: [ExportSource] {
        queue.jobs.filter { selected.contains($0.id) && $0.status != .transcribing }.map { job in
            ExportSource(transcript: job.transcript ?? Transcript(id: job.id, text: "", generatedTitle: job.name, duration: job.duration), audio: queue.source(job), uploadID: job.id, hasTranscript: job.status == .complete)
        }
    }
    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                if queue.jobs.isEmpty { empty }
                else {
                    List {
                        ForEach(visibleJobs) { job in
                            Button {
                                if selecting { if !selected.insert(job.id).inserted { selected.remove(job.id) } }
                                else { path.append(job.id) }
                            } label: { row(job) }
                                .listRowBackground(VoiceTheme.background)
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: job.status == .transcribing ? .none : .destructive) { requestDelete([job.id]) } label: { Label("Delete", systemImage: "trash") }.tint(.red)
                                }
                                .contextMenu {
                                    if job.status.canPauseOrResume {
                                        Button { Task { await queue.toggleTranscriptionPause(job.id) } } label: { Label(job.status == .paused ? "Resume transcription" : "Pause transcription", systemImage: job.status == .paused ? "play" : "pause") }
                                    }
                                    if job.status == .ready || job.status == .failed { Button("Transcribe") { queue.enqueue([job.id]) } }
                                    if job.status == .complete {
                                        Menu("Transcribe again") { ForEach(CaptionModel.recommendedForFiles) { model in Button(model.title) { queue.transcribeAgain([job.id], model: model) } } }
                                    }
                                    if job.status != .transcribing { Button("Export") { selected = [job.id]; export = true } }
                                    Button("Delete", role: .destructive) { requestDelete([job.id], confirm: true) }
                                }
                        }
                    }.listStyle(.plain)
                    if selecting { batchActions }
                    else { uploadActions.padding(18).desktopReadingWidth(700) }
                }
                if queue.importing { HStack { ProgressView(); Text("Importing…") }.padding() }
            }.background(VoiceTheme.background).appPageTitle("Uploads", root: true) {
                Menu {
                    Button("Queue model…") { modelPicker = true }
                    Button(selecting ? "Done selecting" : "Select files") { selecting.toggle(); selected = [] }.disabled(queue.jobs.isEmpty)
                    if selecting { Button("Select all") { selected = Set(queue.jobs.map(\.id)) } }
                } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("Upload options")
                Button { queue.togglePause() } label: { Image(systemName: queue.paused ? "play" : "pause") }.help(queue.paused ? "Resume queue" : "Pause after current file")
                Button { batch = false; picker = true } label: { Label("Upload file…", systemImage: "plus") }.disabled(queue.importing)
            }
                .desktopSearch(text: $search, prompt: "Search uploads")
                .toolbar {
                    if !AppLayout.isDesktop {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Menu {
                            Button { modelPicker = true } label: { Label("Queue model", systemImage: "cpu") }
                            Button { queue.togglePause() } label: { Label(queue.paused ? "Resume queue" : "Pause after current file", systemImage: queue.paused ? "play" : "pause") }
                            NavigationLink { RecentlyDeletedFilesPage(uploads: queue) } label: {
                                Label("Recently Deleted", systemImage: "trash")
                            }
                            if selecting { Button("Select all") { selected = Set(queue.jobs.map(\.id)) } }
                        } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("Upload options")
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        if !queue.jobs.isEmpty { Button(selecting ? "Done" : "Select") { selecting.toggle(); selected = [] } }
                    }
                    }
                }
                .onReceive(queue.$importRequest.receive(on: DispatchQueue.main)) { request in
                    if let request { batch = request.batch; picker = true; queue.importRequest = nil }
                }
                .onReceive(queue.$requestedList.receive(on: DispatchQueue.main)) { requested in
                    if requested { path = []; queue.requestedList = false }
                }
                .onReceive(queue.$requestedDetailID.receive(on: DispatchQueue.main)) { id in
                    if let id, queue.job(id) != nil { path = [id]; queue.requestedDetailID = nil }
                }
                .navigationDestination(for: UUID.self) { id in UploadDetailView(queue: queue, id: id) }
                .fileImporter(isPresented: $picker, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                    switch result {
                    case .success(let urls):
                        let enqueue = batch || urls.count > 1
                        Task {
                            let ids = await queue.importFiles(urls, model: model, enqueue: enqueue)
                            if !enqueue, let id = ids.first { path = [id] }
                            else if enqueue { path = [] }
                        }
                    case .failure(let error): queue.issue = error.localizedDescription
                    }
                }
                .sheet(isPresented: $photosPicker) {
                    PhotosImportPicker { providers in
                        photosPicker = false
                        guard !providers.isEmpty else { return }
                        Task {
                            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("iScribrPhotos-" + UUID().uuidString)
                            defer { try? FileManager.default.removeItem(at: folder) }
                            do { _ = try await ShareInbox.receive(providers, in: folder); await queue.receiveSharedImports(from: folder) }
                            catch { queue.issue = "Couldn't import from Photos: " + error.localizedDescription }
                        }
                    }
                }
                .alert("Upload from link", isPresented: $linkPrompt) {
                    TextField("https://example.com/audio.mp3", text: $link).textInputAutocapitalization(.never).keyboardType(.URL)
                    Button("Upload") { let value = link; link = ""; Task { if let id = await queue.importLink(value, model: model) { path.append(id) } } }
                    Button("Cancel", role: .cancel) {}
                } message: { Text("Paste a direct link to a media file. Webpages and streaming service links need a downloadable file.") }
                .alert("Upload", isPresented: Binding(get: { queue.issue != nil }, set: { if !$0 { queue.issue = nil } })) {
                    Button("OK") { queue.issue = nil }
                } message: { Text(queue.issue ?? "") }
                .alert(deletingActive ? "Stop transcription and delete?" : "Delete \(pendingDeletion.count) upload(s)?", isPresented: $deletePrompt) {
                    Button(deletingActive ? "Stop and delete" : "Delete uploads", role: .destructive) {
                        let ids = pendingDeletion; pendingDeletion = []; selected.subtract(ids)
                        Task { await queue.delete(ids) }
                    }
                    Button("Cancel", role: .cancel) { pendingDeletion = [] }
                } message: {
                    Text(deletingActive ? "This stops transcription and moves the upload to Recently Deleted." : "Uploads move to Recently Deleted. Copies already saved to Recordings are kept.")
                }
                .sheet(isPresented: $export) { NavigationStack { ExportSelectionPage(sources: readyExports).toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { export = false } } } } }
                .sheet(isPresented: $modelPicker) { UploadModelsSheet(selection: Binding(get: { model }, set: { modelID = $0.rawValue })) }
                .onDrop(of: [.fileURL, .url, .audio, .movie], isTargeted: $targeted, perform: receiveDrop)
                .overlay { if targeted { RoundedRectangle(cornerRadius: 20).stroke(VoiceTheme.accent, style: StrokeStyle(lineWidth: 3, dash: [8])).padding(10).allowsHitTesting(false) } }
        }
    }
    private var empty: some View {
        VStack(spacing: 22) {
            Spacer()
            Image(systemName: "plus.circle").font(.system(size: 64, weight: .ultraLight)).foregroundColor(VoiceTheme.accent)
            VStack(spacing: 8) {
                Text("Transcribe audio and video").font(.title2.bold())
                Text("Upload audio or video to transcribe it on this device.\nDrop several files here to start a queue.")
                    .font(.callout).foregroundColor(.secondary).multilineTextAlignment(.center)
            }
            uploadActions.frame(maxWidth: AppLayout.isDesktop ? 420 : .infinity)
            Spacer(); Spacer()
        }.padding(28)
    }
    private var uploadActions: some View {
        HStack(spacing: 12) {
            uploadButton
            Menu {
                Button { linkPrompt = true } label: { Label("From link", systemImage: "link") }
                Button { photosPicker = true } label: { Label("Photos & videos", systemImage: "photo.on.rectangle") }
                Divider()
                Button { batch = true; picker = true } label: { Label("Add files to queue", systemImage: "text.badge.plus") }
            } label: {
                Image(systemName: "ellipsis").font(.title2).frame(width: 60, height: 60)
                    .background(VoiceTheme.surface, in: RoundedRectangle(cornerRadius: 16)).contentShape(Rectangle())
            }.accessibilityLabel("Other upload sources").disabled(queue.importing)
        }
    }
    private var uploadButton: some View {
        Button { batch = false; picker = true } label: {
            Label("Upload file", systemImage: "arrow.up.doc").font(.headline).frame(maxWidth: .infinity).padding(19)
                .foregroundColor(.white).background(VoiceTheme.button, in: RoundedRectangle(cornerRadius: 16)).contentShape(Rectangle())
        }.disabled(queue.importing)
    }
    private func row(_ job: UploadJob) -> some View {
        HStack(spacing: 14) {
            if selecting { Image(systemName: selected.contains(job.id) ? "checkmark.circle.fill" : "circle").font(.title2).foregroundColor(VoiceTheme.accent) }
            else { Image(systemName: job.status == .complete ? "checkmark.circle" : "waveform").font(.title2).foregroundColor(VoiceTheme.accent).frame(width: 34) }
            VStack(alignment: .leading, spacing: 7) {
                Text(job.name).font(.headline).foregroundColor(.primary).lineLimit(2)
                HStack {
                    Text(job.status.label)
                    if job.status == .queued && queue.paused { Text("· Paused") }
                }.font(.caption).foregroundColor(job.status == .failed ? .red : .secondary)
                if job.status == .transcribing { PercentageBar(value: job.progress).tint(VoiceTheme.accent) }
                if job.status == .failed, let message = job.message { Text(message).font(.caption).foregroundColor(.secondary).lineLimit(2) }
            }
            Spacer(minLength: 0)
            if !selecting { Image(systemName: "chevron.right").font(.caption).foregroundColor(.secondary) }
            if AppLayout.isDesktop {
                Text(job.model.title).font(.caption).foregroundColor(.secondary).lineLimit(1).frame(width: 170, alignment: .leading)
                Text(job.duration > 0 ? mediaTime(job.duration) : "—").font(.caption.monospacedDigit()).foregroundColor(.secondary).frame(width: 60, alignment: .trailing)
            }
        }.padding(.vertical, AppLayout.isDesktop ? 4 : 10).contentShape(Rectangle())
    }
    private var batchActions: some View {
        VStack(spacing: 12) {
            Text("\(selected.count) selected").font(.caption).foregroundColor(.secondary)
            HStack {
                Button { queue.enqueue(selected) } label: { Label("Transcribe", systemImage: "text.bubble") }
                Spacer()
                Button { export = true } label: { Image(systemName: "square.and.arrow.up") }.disabled(readyExports.isEmpty).accessibilityLabel("Export selected uploads")
                Spacer()
                Button(role: .destructive) { requestDelete(selected, confirm: true) } label: { Image(systemName: "trash") }.accessibilityLabel("Delete selected uploads")
            }.disabled(selected.isEmpty)
        }.padding(20).background(VoiceTheme.surface)
    }
    private func requestDelete(_ ids: Set<UUID>, confirm: Bool = false) {
        let active = queue.jobs.contains { ids.contains($0.id) && $0.status == .transcribing }
        if active || confirm {
            pendingDeletion = ids; deletingActive = active; deletePrompt = true
        } else { Task { await queue.delete(ids) } }
    }
    private func receiveDrop(_ providers: [NSItemProvider]) -> Bool {
        let fallbackModel = model
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                    guard let url else { return }
                    Task { @MainActor in _ = await queue.importFiles([url], model: fallbackModel, enqueue: true) }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                    let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                    guard let url else { return }
                    Task { @MainActor in if let id = await queue.importLink(url.absoluteString, model: fallbackModel) { queue.enqueue([id]) } }
                }
            } else if let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .audiovisualContent) == true }) {
                provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                    guard let url else { return }
                    // Provider URLs are valid only during this callback.
                    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + url.pathExtension)
                    do {
                        try FileManager.default.copyItem(at: url, to: temp)
                        Task { @MainActor in
                            defer { try? FileManager.default.removeItem(at: temp) }
                            _ = await queue.importFiles([temp], model: fallbackModel, enqueue: true)
                        }
                    } catch { Task { @MainActor in queue.issue = error.localizedDescription } }
                }
            }
        }
        return !providers.isEmpty
    }
}

struct UploadDetailView: View {
    @EnvironmentObject private var store: VoiceStore
    @ObservedObject var queue: UploadQueue
    let id: UUID
    @StateObject private var playback = MediaPlayback()
    @State private var modelPicker = false
    @AppStorage("uploadModel") private var preferredModel = UploadPreferences.defaultModel.rawValue
    private var job: UploadJob? { queue.job(id) }
    var body: some View {
        Group {
            if let job {
                Group {
                if let transcript = job.transcript, job.status == .complete {
                    GeometryReader { geometry in
                        ScrollView {
                        Group {
                            if AppLayout.isDesktop && geometry.size.width >= 850 {
                                HStack(alignment: .top, spacing: 32) {
                                    MediaPlayerCard(playback: playback, name: job.name, disabled: store.recording || store.busy).frame(width: 300)
                                    reviewText(transcript)
                                }
                            } else {
                                VStack(alignment: .leading, spacing: 20) {
                                    MediaPlayerCard(playback: playback, name: job.name, disabled: store.recording || store.busy)
                                    reviewText(transcript)
                                }
                            }
                        }.padding(AppLayout.isDesktop ? 28 : 22).desktopReadingWidth(1180)
                        }.scrollDismissesKeyboard(.interactively)
                    }
                } else if job.status.canPauseOrResume {
                    UploadProcessingPage(preview: queue.preview, library: store.models, job: job, paused: queue.paused, backgroundStatus: queue.backgroundStatus)
                        .safeAreaInset(edge: .bottom) {
                            Button(job.status == .paused ? "Resume transcription" : "Pause transcription") { Task { await queue.toggleTranscriptionPause(id) } }.buttonStyle(.bordered).padding()
                        }
                } else {
                UploadStartPage(library: store.models, job: job, playback: playback,
                                playbackDisabled: store.recording || store.busy,
                                showModelPicker: { modelPicker = true }, start: { startTranscription(job) })
                    .desktopReadingWidth(1180)
                }
                }.appPageTitle(job.status == .complete ? "Review" : job.name) {
                    if let transcript = job.transcript, job.status == .complete { reviewActions(job, transcript: transcript) }
                }
                    .toolbar {
                        if !AppLayout.isDesktop, let transcript = job.transcript, job.status == .complete {
                            ToolbarItem(placement: .navigationBarTrailing) { reviewActions(job, transcript: transcript) }
                        }
                    }
                    .task(id: job.status) {
                        if job.status == .ready || job.status == .failed || job.status == .complete { playback.load(queue.source(job)) }
                        else { playback.stop() }
                    }
                    .task(id: preferredModel + job.status.rawValue) {
                        if job.status == .ready, job.model != UploadPreferences.model { queue.selectModel(UploadPreferences.model, for: id) }
                    }
                    .onDisappear { playback.stop() }
                    .onChange(of: store.recording) { if $0 { playback.stop() } }
                    .sheet(isPresented: $modelPicker) {
                        UploadModelsSheet(selection: Binding(get: { queue.job(id)?.model ?? job.model }, set: { queue.selectModel($0, for: id) }))
                    }
            } else { Text("Upload unavailable").foregroundColor(.secondary) }
        }.background(VoiceTheme.background)
    }
    private func startTranscription(_ job: UploadJob) {
        let start = {
            guard queue.job(id)?.model == job.model else { return }
            playback.stop()
            queue.enqueue([id])
        }
        if ModelCatalog.installed(job.model) { start(); return }
        Task {
            let ready = await FileCheckpointStore.complete(queue.checkpointURL(id), model: job.model)
            guard queue.job(id)?.model == job.model else { return }
            if ready { start() }
            else { store.models.download(job.model, completion: start) }
        }
    }

    @ViewBuilder private func reviewActions(_ job: UploadJob, transcript: Transcript) -> some View {
            NavigationLink { UploadExportPage(queue: queue, id: id) } label: {
                if AppLayout.isDesktop { Label("Export…", systemImage: "square.and.arrow.up") }
                else { Image(systemName: "arrow.right") }
            }.accessibilityLabel("Continue to export")
    }
    private func reviewText(_ transcript: Transcript) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Transcript").font(.headline)
            TranscriptTextArea(text: transcript.text, cues: transcript.cues ?? [], playback: playback) { text, cues, urgent in
                queue.saveEdit(id, text: text, cues: cues, urgent: urgent)
            }.id(id).frame(maxWidth: .infinity, alignment: .leading)
            if let previous = transcript.originalText { DisclosureGroup("Previous transcription") { FilteredText(previous).textSelection(.enabled).font(.body) } }
        }
    }
}

private struct UploadExportPage: View {
    @ObservedObject var queue: UploadQueue
    let id: UUID
    var body: some View {
        if let job = queue.job(id), let transcript = job.transcript {
            ExportSelectionPage(sources: [ExportSource(transcript: transcript, audio: queue.source(job), uploadID: id)])
        }
    }
}

private struct UploadStartPage: View {
    @ObservedObject var library: ModelLibrary
    let job: UploadJob
    let playback: MediaPlayback
    let playbackDisabled: Bool
    let showModelPicker: () -> Void
    let start: () -> Void

    var body: some View {
        TranscriptionStartView(
            playback: playback, name: job.name, model: job.model,
            installed: ModelCatalog.installed(job.model), retry: job.status == .failed,
            disabled: library.isPending(job.model), working: library.downloading == job.model,
            playbackDisabled: playbackDisabled, contentPadding: AppLayout.isDesktop ? 28 : 22, message: job.message,
            showModelPicker: showModelPicker, start: start
        ) {
            ModelDownloadState(library: library, model: job.model)
            if let issue = library.issue { Text(issue).font(.caption).foregroundStyle(.red) }
        }
    }
}


private struct UploadProcessingPage: View {
    let preview: TranscriptionPreview
    @ObservedObject var library: ModelLibrary
    let job: UploadJob
    let paused: Bool
    let backgroundStatus: String

    var body: some View {
        if job.status == .transcribing, library.isPending(job.model) {
            VStack(alignment: .leading, spacing: 16) {
                Text(job.model.title).font(.title2.bold())
                ModelDownloadState(library: library, model: job.model)
            }.padding(22).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            TranscriptionProgressView(preview: preview, job: job, paused: paused, backgroundStatus: backgroundStatus)
        }
    }
}

private struct UploadModelsSheet: View {
    @EnvironmentObject private var store: VoiceStore
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: CaptionModel

    var body: some View {
        NavigationStack {
            ModelLibraryView(library: store.models, notesAI: store.notesAISettings,
                             uploadSelection: $selection, showsTitlesAndSummariesLink: false)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
    }
}
