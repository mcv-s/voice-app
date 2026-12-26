import SwiftUI

private let green = VoiceTheme.accent
private enum VoicePage: Hashable { case recording, transcript(UUID), export(UUID), recentlyDeleted }

struct ContentView: View {
    @EnvironmentObject private var store: VoiceStore
    @AppStorage("performanceStrip") private var performanceStrip = false
    @AppStorage("setupComplete") private var setupComplete = false
    @AppStorage("whatsNewCompletedBuild") private var completedRelease = 0
    @State private var undoPrompt = false
    @State private var undoUpload = false
    @State private var tab = AppLayout.isDesktop ? 3 : 0
    @State private var path: [VoicePage] = []
    @State private var captionPath: [VoicePage] = []
    @State private var incomingFiles: [URL] = []
    @State private var fileOpenTask: Task<Void, Never>?
    private var showsWhatsNew: Bool { setupComplete && completedRelease < WhatsNewView.releaseBuild }

    var body: some View {
        Group {
            if AppLayout.isDesktop {
                DesktopShell(selection: $tab) {
                    switch tab {
                    case 2: NavigationStack { SettingsView() }
                    default: UploadsView(queue: store.uploads)
                    }
                }
            } else { TabView(selection: $tab) {
                page(notes: false).tabItem { Label("Record", systemImage: "mic.fill") }.tag(0)
                page(notes: true).tabItem { Label("Recordings", systemImage: "waveform") }.tag(1)
                UploadsView(queue: store.uploads).tabItem { Label("Uploads", systemImage: "plus.circle.fill") }.tag(3)
                NavigationStack { SettingsView() }.tabItem { Label("Settings", systemImage: "gearshape") }.tag(2)
            } }
        }.onOpenURL { url in
            if url.isFileURL {
                openDocument(url)
                return
            }
            let scheme = Bundle.main.object(forInfoDictionaryKey: "IScribrURLScheme") as? String ?? "iscribr"
            if [scheme, "iscribr", "voiceapp"].contains(url.scheme ?? "") {
                if url.host == "record" { tab = AppLayout.isDesktop ? 3 : 0; captionPath = [] }
                if url.host == "uploads" {
                    tab = 3
                    if let id = UUID(uuidString: url.lastPathComponent) { store.uploads.requestedDetailID = id }
                }
                if url.host == "shared" { tab = 3; Task { await store.uploads.receiveSharedImports() } }
            }
        }.onReceive(store.uploads.$requestUploads.receive(on: DispatchQueue.main)) { requested in
            if requested { tab = 3; completeSetup(); store.uploads.requestUploads = false }
        }.task { await store.uploads.receiveSharedImports() }.tint(green).background(VoiceTheme.background.ignoresSafeArea())
            .toolbarBackground(VoiceTheme.background, for: .tabBar, .navigationBar)
            .fullScreenCover(isPresented: Binding(get: {
                !AppLayout.isDesktop && (!setupComplete || showsWhatsNew)
            }, set: { _ in })) {
                if !setupComplete {
                    SetupFlow(library: store.models, prepareRecordingModel: prepareRecordingModel, finish: completeSetup)
                        .tint(green)
                } else if showsWhatsNew {
                    WhatsNewView { completedRelease = WhatsNewView.releaseBuild }
                        .interactiveDismissDisabled()
                }
            }
            .background(NonTextKeyboardGuard().frame(width: 0, height: 0))
            .background(ShakeToUndo {
                guard UIApplication.shared.applicationSupportsShakeToEdit else { return }
                store.expireRecentlyDeleted()
                let recordingDate = store.deletedRecordings.first?.deletedAt
                let uploadDate = store.uploads.lastUploadDeletionDate
                guard recordingDate != nil || uploadDate != nil else { return }
                undoUpload = (uploadDate ?? .distantPast) > (recordingDate ?? .distantPast)
                undoPrompt = true
            }.frame(width: 0, height: 0))
            .alert("Undo delete?", isPresented: $undoPrompt) {
                Button("Undo") { if undoUpload { store.uploads.undoDelete() } else { store.undoDelete() } }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Restore the last deletion from Recently Deleted.") }
            .alert("Keep this recording?", isPresented: Binding(get: {
                store.recordingAwaitingDecisionID != nil
            }, set: { _ in }), presenting: store.recordingAwaitingDecisionID) { id in
                Button("Keep") { store.finishRecordingDecision(id, keep: true) }
                Button("Delete", role: .destructive) {
                    store.finishRecordingDecision(id, keep: false)
                    if path.last == .recording { path.removeLast() }
                }
            } message: { _ in
                Text("Deleted recordings move to Recently Deleted.")
            }
            .alert("Transcription", isPresented: Binding(get: {
                store.error != nil && store.recordingAwaitingDecisionID == nil
            }, set: { if !$0 { store.error = nil } })) {
                Button("OK") { store.error = nil }
            } message: { Text(store.error ?? "") }
    }
    private func prepareRecordingModel() {
        guard !AppLayout.isDesktop else { return }
        let model = CaptionModel.fastConformer
        if store.selectedModel != model { store.selectedModel = model }
        if !ModelCatalog.installed(model), !store.models.isPending(model) {
            store.models.issue = nil
            store.models.download(model)
        }
    }
    private func completeSetup() {
        guard !setupComplete else { return }
        prepareRecordingModel()
        // Finishing or bypassing first-run setup establishes the current release.
        completedRelease = max(completedRelease, WhatsNewView.releaseBuild)
        setupComplete = true
    }
    private func openDocument(_ url: URL) {
        tab = 3
        completeSetup()
        incomingFiles.append(url)
        guard fileOpenTask == nil else { return }
        fileOpenTask = Task {
            defer { fileOpenTask = nil }
            // The system can deliver files from one Open With action as separate URLs.
            try? await Task.sleep(nanoseconds: 200_000_000)
            while !incomingFiles.isEmpty {
                let urls = incomingFiles
                incomingFiles.removeAll()
                await store.uploads.openDocuments(urls)
            }
        }
    }

    @ToolbarContentBuilder
    private var listeningToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigationBarTrailing) {
            ListeningModeButton()
            NavigationLink { TranscriptionSettingsPage() } label: { Image(systemName: "ellipsis") }
                .accessibilityLabel("Transcription settings")
        }
    }

    private func page(notes: Bool) -> some View {
        NavigationStack(path: notes ? $path : $captionPath) {
            Group {
                if notes {
                    notesList
                } else {
                    CaptionsPanel(saveAudio: true)
                        .safeAreaInset(edge: .top, spacing: 0) {
                            if performanceStrip && tab == 0 { PerformanceMonitorView(compact: true) }
                        }
                }
            }.background(VoiceTheme.background)
                .navigationTitle(notes ? "Recordings" : "Record").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if notes {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Menu {
                                Button { path.append(.recentlyDeleted) } label: {
                                    Label("Recently Deleted", systemImage: "trash")
                                }
                            } label: {
                                Image(systemName: "ellipsis").accessibilityLabel("Recording options")
                            }
                        }
                    }
                    if !notes {
                        ToolbarItemGroup(placement: .navigationBarLeading) {
                            NavigationLink { AppearancePage() } label: { Image(systemName: "paintbrush") }
                                .accessibilityLabel("Appearance")
                            Toggle(isOn: $performanceStrip) {
                                Label("Live performance bar", systemImage: "gauge.with.dots.needle.50percent")
                            }.toggleStyle(.button)
                        }
                        listeningToolbar
                    }
                    if !notes && (!store.text.isEmpty || store.activeRecordingID != nil) {
                        ToolbarItemGroup(placement: .navigationBarTrailing) {
                            CopyTextButton(readText: store.copyableCaptionText)
                            if let item = store.recordings.first(where: { $0.id == (store.activeRecordingID ?? store.lastSavedID) }) {
                                TranscriptExportMenu(transcript: item, audio: store.audioURL(for: item))
                            }
                        }
                    }
                }
                .navigationDestination(for: VoicePage.self) { page in
                    switch page {
                    case .recording:
                        CaptionsPanel(saveAudio: true).navigationTitle("Recording").navigationBarTitleDisplayMode(.inline)
                            .toolbar { listeningToolbar }
                            .navigationBarBackButtonHidden(store.recording || store.busy)
                            .onChange(of: store.busy) { busy in
                                guard !busy, !store.recording, path.last == .recording else { return }
                                if let id = store.lastSavedID { path = [.transcript(id)] }
                                else if store.recordingAwaitingDecisionID == nil { path.removeLast() }
                            }
                            .onChange(of: store.lastSavedID) { id in
                                if let id, !store.recording { path = [.transcript(id)] }
                            }
                    case .transcript(let id): TranscriptPage(id: id)
                    case .export(let id):
                        if let item = store.recordings.first(where: { $0.id == id }) { ExportPage(transcript: item, audio: store.audioURL(for: item)) }
                    case .recentlyDeleted: RecentlyDeletedFilesPage(uploads: store.uploads)
                    }
                }
        }
    }

    private var notesList: some View {
        VStack(spacing: 0) {
            List {
                if store.recordings.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No recordings yet").font(.headline)
                        Text("Record a note or meeting to save its audio and transcript.").foregroundColor(.secondary)
                    }.padding(.vertical, 20).listRowSeparator(.hidden)
                }
                ForEach(store.recordings) { item in
                    Button { path.append(.transcript(item.id)) } label: {
                        HStack {
                            RecordingRow(item: item)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundColor(.secondary)
                        }.padding(.vertical, 8).contentShape(Rectangle())
                    }.contextMenu {
                        Button { path.append(.export(item.id)) } label: { Label("Export", systemImage: "square.and.arrow.up") }
                        Button { UIPasteboard.general.string = ProfanityFilter.apply(item.text) } label: { Label("Copy text", systemImage: "doc.on.doc") }
                        Button(role: .destructive) { store.delete(item.id) } label: { Label("Delete", systemImage: "trash").foregroundColor(.red) }.tint(.red)
                    }.swipeActions {
                        Button(role: .destructive) { store.delete(item.id) } label: { Label("Delete", systemImage: "trash").foregroundColor(.red) }.tint(.red)
                    }
                }
            }.listStyle(.plain).scrollContentBackground(.hidden)
            VStack(spacing: 10) {
                if store.refiningID != nil { Label(store.refinementStatus, systemImage: "sparkles").font(.caption).foregroundColor(.secondary) }
                Button {
                    Task {
                        path.append(.recording)
                        await store.start(saveAudio: true)
                        if !store.recording, path.last == .recording { path.removeLast() }
                    }
                } label: {
                    Label(store.busy ? "Preparing…" : "Record", systemImage: "mic.fill")
                        .font(.headline).frame(maxWidth: .infinity).padding(20)
                        .foregroundColor(.white).background(VoiceTheme.button, in: RoundedRectangle(cornerRadius: 16)).contentShape(Rectangle())
                }.disabled(store.busy || store.recording || store.recordingAwaitingDecisionID != nil)
            }.padding(18)
        }
    }
}

private struct RecordingRow: View {
    let item: Transcript

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: item.audioFile == nil ? "doc.text" : "waveform").font(.title2).foregroundColor(green)
                .frame(width: 42, height: 48)
            VStack(alignment: .leading, spacing: 7) {
                FilteredText(item.title).font(.headline).foregroundColor(.primary).lineLimit(2)
                Text(item.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundColor(.secondary)
                Text(item.audioFile == nil ? "Text only" : "Audio · \(timeLabel(item.duration))").font(.caption).foregroundColor(.secondary)
            }
        }
    }
}

struct RecentlyDeletedFilesPage: View {
    @EnvironmentObject private var store: VoiceStore
    @ObservedObject var uploads: UploadQueue
    @State private var selecting = false
    @State private var selected: Set<Item.ID> = []
    @State private var pendingDeletion: Set<Item.ID> = []
    @State private var confirmClear = false

    private enum Item: Identifiable {
        enum ID: Hashable { case recording(UUID), upload(UUID) }
        case recording(Transcript), upload(UploadJob)

        var id: ID {
            switch self {
            case .recording(let item): return .recording(item.id)
            case .upload(let item): return .upload(item.id)
            }
        }
        var deletedAt: Date? {
            switch self {
            case .recording(let item): return item.deletedAt
            case .upload(let item): return item.deletedAt
            }
        }
    }

    private var items: [Item] {
        (store.deletedRecordings.map(Item.recording) + uploads.deletedUploads.map(Item.upload))
            .sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
    }

    var body: some View {
        let items = items
        let availableIDs = Set(items.map(\.id))
        VStack(spacing: 0) {
            List {
                Section {
                    if items.isEmpty { Text("No recently deleted files").foregroundStyle(.secondary) }
                    ForEach(items) { item in
                        if selecting {
                            Button {
                                if !selected.insert(item.id).inserted { selected.remove(item.id) }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                        .font(.title2).foregroundStyle(green)
                                    row(item)
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityAddTraits(selected.contains(item.id) ? [.isSelected] : [])
                        } else {
                            row(item)
                                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                .contextMenu { restoreButton([item.id]) }
                                .swipeActions(allowsFullSwipe: false) { restoreButton([item.id]).tint(green) }
                        }
                    }
                } footer: {
                    if !items.isEmpty { Text("Files are permanently deleted after 30 days.") }
                }
            }.listStyle(.plain).scrollContentBackground(.hidden)
            if selecting && !items.isEmpty {
                HStack {
                    Text("\(selected.count) selected").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    restoreButton(selected).disabled(selected.isEmpty)
                    Button(role: .destructive) { confirmDeletion(selected) } label: {
                        Image(systemName: "trash").accessibilityLabel("Permanently delete selected files")
                    }.tint(.red).disabled(selected.isEmpty)
                }.padding()
            }
        }
        .background(VoiceTheme.background)
        .navigationTitle("Recently Deleted").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if !items.isEmpty {
                    Button(selecting ? "Done" : "Select") { selecting.toggle(); selected = [] }
                }
                Menu {
                    if selecting { Button("Select All") { selected = availableIDs } }
                    Button(role: .destructive) { confirmDeletion(availableIDs) } label: {
                        Label("Delete All", systemImage: "trash")
                    }.disabled(items.isEmpty)
                } label: {
                    Image(systemName: "ellipsis").accessibilityLabel("Recently Deleted options")
                }
            }
        }
        .onChange(of: availableIDs) { ids in
            selected.formIntersection(ids)
            if ids.isEmpty { selecting = false }
        }
        .onAppear { store.expireRecentlyDeleted() }
        .alert("Permanently delete \(pendingDeletion.count) file(s)?", isPresented: $confirmClear) {
            Button("Delete", role: .destructive) {
                let (recordingIDs, uploadIDs) = split(pendingDeletion)
                store.clearDeletedRecordings(recordingIDs)
                uploads.clearDeletedUploads(uploadIDs)
                pendingDeletion = []
            }
            Button("Cancel", role: .cancel) { pendingDeletion = [] }
        } message: {
            Text("This removes the selected files and their transcripts from Recently Deleted.")
        }
        .alert("Recently Deleted", isPresented: Binding(get: { uploads.issue != nil }, set: { if !$0 { uploads.issue = nil } })) {
            Button("OK") { uploads.issue = nil }
        } message: { Text(uploads.issue ?? "") }
    }

    @ViewBuilder private func row(_ item: Item) -> some View {
        switch item {
        case .recording(let recording):
            RecordingRow(item: recording).padding(.vertical, 8)
        case .upload(let upload):
            Label {
                VStack(alignment: .leading, spacing: 7) {
                    Text(upload.name).font(.headline).lineLimit(2)
                    Text("Upload").font(.caption).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "doc").font(.title2).foregroundStyle(green).frame(width: 42, height: 48)
            }.padding(.vertical, 8)
        }
    }

    private func confirmDeletion(_ ids: Set<Item.ID>) {
        pendingDeletion = ids
        confirmClear = true
    }

    private func restoreButton(_ ids: Set<Item.ID>) -> some View {
        Button {
            let (recordingIDs, uploadIDs) = split(ids)
            store.restoreDeletedRecordings(recordingIDs)
            uploads.restoreDeletedUploads(uploadIDs)
        } label: {
            Label("Restore", systemImage: "arrow.uturn.backward")
        }
    }

    private func split(_ ids: Set<Item.ID>) -> (recordings: Set<UUID>, uploads: Set<UUID>) {
        var recordings = Set<UUID>()
        var uploads = Set<UUID>()
        for id in ids {
            switch id {
            case .recording(let id): recordings.insert(id)
            case .upload(let id): uploads.insert(id)
            }
        }
        return (recordings, uploads)
    }
}

private struct LiveCaptionScroll: View {
    @ObservedObject var display: LiveCaptionDisplay
    @State private var following = true
    @GestureState private var dragging = false
    @State private var position = CaptionScrollTracker()
    @EnvironmentObject private var store: VoiceStore
    @AppStorage("captionSize") private var captionSize = 36.0
    @AppStorage("transcriptFont") private var family = "system"
    @AppStorage("transcriptBold") private var bold = false
    @AppStorage("transcriptItalic") private var italic = false
    var body: some View {
        GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    Color.clear.frame(height: 0).background(GeometryReader { marker in
                        Color.clear.preference(key: TranscriptionScrollPosition.self,
                            value: TranscriptionScrollMetrics(top: marker.frame(in: .named("captions")).minY))
                    })
                    if display.blocks.isEmpty {
                        FilteredText(store.text.isEmpty ? (store.recording ? "Listening…" : "Start a recording to see speech here.") : store.text)
                            .font(TranscriptTypography.font(size: AppLayout.isDesktop ? min(captionSize, 32) : captionSize, family: family, bold: bold, italic: italic)).lineSpacing(8)
                            .foregroundColor(store.text.isEmpty ? .secondary : .primary)
                            .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(20)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            ForEach(display.blocks) { block in
                                StableCaptionParagraph(block: block,
                                                       size: AppLayout.isDesktop ? min(captionSize, 32) : captionSize,
                                                       family: family, bold: bold, italic: italic)
                                    .equatable()
                            }
                        }.padding(20).transaction { $0.animation = nil }
                    }
                    Color.clear.frame(height: 1).id("end")
                        .background(GeometryReader { marker in
                            Color.clear.preference(key: TranscriptionScrollPosition.self,
                                value: TranscriptionScrollMetrics(bottom: marker.frame(in: .named("captions")).maxY))
                        })
                }
                .coordinateSpace(name: "captions")
                .simultaneousGesture(DragGesture().updating($dragging) { _, reading, _ in reading = true })
                .onPreferenceChange(TranscriptionScrollPosition.self) { metrics in
                    guard let top = metrics.top, let bottom = metrics.bottom else { return }
                    if let next = position.following(top: top, bottom: bottom, height: viewport.size.height,
                                                     dragging: dragging, current: following) {
                        following = next
                    }
                }
                .background(VoiceTheme.surface, in: RoundedRectangle(cornerRadius: 16))
                    .overlay {
                        if store.preparingLiveCaptions {
                            VoiceTheme.surface.clipShape(RoundedRectangle(cornerRadius: 16))
                            ProgressView().accessibilityLabel("Preparing live transcription")
                        }
                    }
                    .onChange(of: store.recording) { active in if active { following = true } }
                    .onChange(of: display.scrollVersion) { _ in
                        if following && !dragging { proxy.scrollTo("end", anchor: .bottom) }
                    }
            }
        }
    }
}

struct CaptionsPanel: View {
    @EnvironmentObject private var store: VoiceStore
    let saveAudio: Bool
    var body: some View {
        VStack(spacing: 14) {
            LiveCaptionScroll(display: store.captionDisplay)
            RecordingMeterView(meter: store.recordingMeter, status: store.status,
                               active: store.recording && !store.paused && !store.muted)
            if !store.refinementStatus.isEmpty && !store.recording {
                Text(store.refinementStatus).font(.caption).foregroundColor(.secondary)
            }
            if store.captionsSkipped {
                Text("Some live captions were skipped while processing caught up. The full audio is saved.").font(.caption).foregroundColor(.secondary)
            }
            if store.recording {
                HStack(spacing: 14) {
                    control(store.paused ? "play.fill" : "pause.fill", label: store.paused ? "Resume recording" : "Pause recording", fill: VoiceTheme.surface, color: green) { store.togglePause() }
                    control(store.muted ? "mic.slash.fill" : "mic.fill", label: store.muted ? "Unmute microphone" : "Mute microphone", fill: store.muted ? Color.red.opacity(0.15) : VoiceTheme.surface, color: store.muted ? .red : green) { store.toggleMute() }
                    control("stop.fill", label: "Stop recording", fill: VoiceTheme.button, color: .white) { store.stop(askToKeep: true) }
                }.frame(maxWidth: AppLayout.isDesktop ? 300 : .infinity)
            } else {
                Button { Task { await store.start(saveAudio: true) } } label: {
                    HStack { if store.busy { ProgressView().tint(.white) }; Image(systemName: "mic.fill"); Text(store.busy ? (store.status == "Loading captions…" ? "Preparing…" : "Finishing…") : "Record") }
                        .font(AppLayout.isDesktop ? .headline : .title3.bold()).frame(maxWidth: AppLayout.isDesktop ? 220 : .infinity).padding(AppLayout.isDesktop ? 14 : 20)
                        .foregroundColor(.white).background(VoiceTheme.button, in: RoundedRectangle(cornerRadius: 16)).contentShape(Rectangle())
                }.disabled(store.busy || store.recordingAwaitingDecisionID != nil)
            }

        }.padding(AppLayout.isDesktop ? 28 : 18)
    }
    private func control(_ icon: String, label: String, fill: Color, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.title2).frame(maxWidth: .infinity).frame(height: AppLayout.isDesktop ? 46 : 62).foregroundColor(color).background(fill, in: RoundedRectangle(cornerRadius: 16)).contentShape(Rectangle()) }
            .accessibilityLabel(label)
    }

}

private struct RecordingMeterView: View {
    @ObservedObject var meter: RecordingMeter
    let status: String
    let active: Bool

    var body: some View {
        HStack(spacing: 12) {
            Text(status).font(.caption).foregroundColor(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            MicrophoneLevel(level: meter.reading.level, active: active, hint: meter.reading.hint)
            Text(timeLabel(Double(meter.reading.seconds))).font(.caption.monospacedDigit())
        }
        if active && meter.reading.hint != "Microphone active" {
            Text(meter.reading.hint).font(.caption).foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct MicrophoneLevel: View {
    let level: Float
    let active: Bool
    let hint: String
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "mic.fill").font(.system(size: 10)).foregroundColor(.secondary)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color(.systemGray4))
                    Capsule().fill(level > 0.9 ? Color.orange : green)
                        .frame(width: geometry.size.width * CGFloat(active ? min(max(level, 0), 1) : 0))
                }
            }.frame(width: 64, height: 5).animation(.easeOut(duration: 0.08), value: level)
        }.accessibilityElement(children: .ignore).accessibilityLabel("Microphone level")
            .accessibilityValue(active ? "\(Int(level * 100)) percent. \(hint)" : "Off")
    }
}

struct TranscriptPage: View {
    @EnvironmentObject private var store: VoiceStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var playback = MediaPlayback(recording: true)
    let id: UUID
    @State private var confirmDelete = false
    @State private var renaming = false
    @State private var titleDraft = ""
    @State private var processing = false
    @State private var processingModel = CaptionModel.whisperSmall
    private var item: Transcript? { store.recordings.first { $0.id == id } }
    var body: some View {
        Group {
            if let item {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        FilteredText(item.title).font(.title.bold())
                        Text(item.date.formatted(date: .long, time: .shortened)).font(.subheadline).foregroundColor(.secondary)
                        if item.audioFile != nil && store.activeRecordingID != id {
                            MediaPlayerCard(playback: playback, name: ProfanityFilter.apply(item.title), disabled: store.recording || store.busy)
                        }
                        if store.refiningID == id {
                            Label(store.refinementStatus, systemImage: "sparkles").font(.subheadline).foregroundColor(.secondary)
                            PercentageBar(value: store.refinementProgress)
                        } else if store.lastProcessedRecordingID == id, !store.refinementStatus.isEmpty {
                            Text(store.refinementStatus).font(.caption).foregroundStyle(.secondary)
                        }
                        if store.generatingNotesID == id {
                            HStack { ProgressView(); Text(store.notesAIMessage.isEmpty ? "Processing notes…" : store.notesAIMessage).font(.caption).foregroundColor(.secondary) }
                        }
                        if let summary = item.summary {
                            VStack(alignment: .leading, spacing: 10) {
                                Label("Summary", systemImage: "sparkles").font(.headline)
                                FilteredText(summary).font(.body).textSelection(.enabled)
                            }
                        }
                        if item.cues?.contains(where: { $0.text == "…" }) == true {
                            Text("Some speech is missing from these captions. Listen to the saved audio, or use Process recording to transcribe it again.").font(.callout).foregroundColor(.secondary)
                        }
                        if !store.notesAIMessage.isEmpty && store.generatingNotesID == nil {
                            Text(store.notesAIMessage).font(.caption).foregroundColor(.secondary)
                        }
                        TranscriptTextArea(text: item.text, cues: item.cues ?? [], playback: playback, editable: store.activeRecordingID != id && item.unfinished != true) { text, cues, urgent in
                            store.saveEdit(id, text: text, cues: cues, urgent: urgent)
                        }.id(id).frame(maxWidth: .infinity, alignment: .leading)
                        if let original = item.originalText {
                            DisclosureGroup("Original live text") { FilteredText(original).font(.body).textSelection(.enabled).padding(.top, 8) }
                        }
                    }.padding(AppLayout.isDesktop ? 32 : 24).desktopReadingWidth(980)
                }.scrollDismissesKeyboard(.interactively).appPageTitle("Transcript", root: AppLayout.isDesktop) {
                    transcriptActions(item)
                }
                    .toolbar {
                        if !AppLayout.isDesktop {
                            ToolbarItemGroup(placement: .navigationBarTrailing) { transcriptActions(item) }
                        }
                    }
                    .alert("Rename recording", isPresented: $renaming) {
                        TextField("Title", text: $titleDraft)
                        Button("Save") {
                            var title = TranscriptDocument(text: item.title, cues: [], filter: ProfanityFilter.enabled)
                            title.reconcile(titleDraft)
                            store.rename(id, title: title.text)
                        }
                        Button("Cancel", role: .cancel) {}
                    }
                    .confirmationDialog("Delete this transcript and its audio recording?", isPresented: $confirmDelete, titleVisibility: .visible) {
                        Button("Delete recording", role: .destructive) { playback.stop(); store.delete(id); dismiss() }
                    }
                    .sheet(isPresented: $processing) {
                        NavigationStack {
                            UploadModelPicker(library: store.models, selection: $processingModel, recordingAction: {
                                store.refineRecording(id, model: processingModel)
                                processing = false
                            })
                        }
                    }
                    .task(id: id) { playback.load(store.audioURL(for: item)) }
                    .onChange(of: processing) { if !$0 { playback.load(store.audioURL(for: item)) } }
                    .onDisappear { playback.stop() }
                    .onChange(of: store.recording) { recording in if recording { playback.stop() } }
            } else { Text("Recording unavailable") }
        }
    }
    @ViewBuilder private func transcriptActions(_ item: Transcript) -> some View {
                            CopyTextButton(text: item.text)
                            TranscriptExportMenu(transcript: item, audio: store.audioURL(for: item))
                                Menu {
                                    Button { titleDraft = ProfanityFilter.apply(item.title); renaming = true } label: { Label("Rename", systemImage: "character.cursor.ibeam") }
                                    Button {
                                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                                        playback.stop()
                                        processingModel = UploadPreferences.model
                                        processing = true
                                    } label: { Label("Process recording", systemImage: "sparkles") }
                                    .disabled(store.audioURL(for: item) == nil || store.generatingNotesID != nil || store.refiningID != nil || store.recording || store.busy || store.uploads.activeModel != nil)
                                    Button("Generate title · Beta") { store.generateNotes(id, force: true, title: true, summary: false) }
                                    Button("Generate summary · Beta") { store.generateNotes(id, force: true, title: false, summary: true) }
                                    Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash").foregroundColor(.red) }.tint(.red)
                                } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("Recording options")

    }
}

struct SettingsView: View {
    @EnvironmentObject private var store: VoiceStore
    var body: some View { SettingsForm(library: store.models) }
}
private struct SettingsForm: View {
    @EnvironmentObject private var store: VoiceStore
    @ObservedObject var library: ModelLibrary
    @State private var confirmReset = false
    @State private var finalReset = false
    @State private var resetting = false
    var body: some View {
        Form {
            Section {
                NavigationLink { ModelLibraryView(library: library, notesAI: store.notesAISettings) } label: { Label("Models", systemImage: "square.stack.3d.up") }
                if !AppLayout.isDesktop { NavigationLink { TranscriptionSettingsPage() } label: { Label("Transcription settings", systemImage: "waveform") } }
            }
            Section {
                NavigationLink { PerformanceMonitorView() } label: { Label("Performance Monitor", systemImage: "gauge.with.dots.needle.50percent") }
                NavigationLink { AppearancePage() } label: { Label("Appearance", systemImage: "paintbrush") }
                NavigationLink { BetaPage(notesAI: store.notesAISettings, library: library) } label: { Label("Beta", systemImage: "flask") }
                NavigationLink { ManageDataPage(library: library) } label: {
                    Label("Manage Data · " + ByteCountFormatter.string(fromByteCount: library.downloadedBytes, countStyle: .decimal), systemImage: "internaldrive")
                }
            }
            Section { ProfanityFilterSetting() }
            ICloudSyncSection(sync: store.cloudSync)
            Section {
                NavigationLink { PrivacyAndLicensesPage() } label: { Label("Privacy & licenses", systemImage: "hand.raised") }
            }
            Section {
                Button(resetting ? "Resetting…" : "Reset app", role: .destructive) { confirmReset = true }.disabled(resetting)
            } footer: { Text("Reset removes local recordings, downloaded models and preferences. Existing iCloud copies are kept and restore automatically.") }
        }.scrollContentBackground(.hidden).background(VoiceTheme.background).desktopReadingWidth(780).appPageTitle("Settings", root: true)
            .alert("Reset iScribr?", isPresented: $confirmReset) {
                Button("Continue", role: .destructive) { Task { try? await Task.sleep(nanoseconds: 300_000_000); finalReset = true } }
                Button("Cancel", role: .cancel) {}
            } message: { Text("This removes all recordings, model downloads and settings from this app.") }
            .alert("Erase local app data?", isPresented: $finalReset) {
                Button("Erase and restart setup", role: .destructive) { Task { resetting = true; _ = await store.resetApp(); resetting = false } }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Files that have finished syncing stay in iCloud. Unsynced files will be lost. Check iCloud status or export them before resetting.") }
    }
}

private func timeLabel(_ seconds: Double) -> String {
    String(format: "%02d:%02d", Int(max(0, seconds)) / 60, Int(max(0, seconds)) % 60)
}


private struct CaptionHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
private struct StableCaptionParagraph: View, Equatable {
    let block: LiveCaptionBlock
    let size: Double
    let family: String
    let bold: Bool
    let italic: Bool
    @State private var reservedHeight: CGFloat = 0

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.size == rhs.size && lhs.family == rhs.family && lhs.bold == rhs.bold && lhs.italic == rhs.italic &&
            lhs.block.text == rhs.block.text && lhs.block.speaker == rhs.block.speaker
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let speaker = block.speaker { Text("Speaker \(speaker + 1)").font(.caption.bold()).foregroundColor(VoiceTheme.speaker(speaker)) }
            FilteredText(block.text).foregroundColor(VoiceTheme.speaker(block.speaker)).font(TranscriptTypography.font(size: size, family: family, bold: bold, italic: italic)).lineSpacing(8)
            .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            .background(GeometryReader { geometry in Color.clear.preference(key: CaptionHeightKey.self, value: geometry.size.height) })
            .onPreferenceChange(CaptionHeightKey.self) { reservedHeight = max(reservedHeight, $0) }
            .frame(minHeight: reservedHeight, alignment: .topLeading)
            .onChange(of: size) { _ in reservedHeight = 0 }
            .onChange(of: family) { _ in reservedHeight = 0 }
            .onChange(of: bold) { _ in reservedHeight = 0 }
            .onChange(of: italic) { _ in reservedHeight = 0 }
            .transaction { $0.animation = nil }
        }
    }
}

private struct ICloudSyncSection: View {
    @ObservedObject var sync: ICloudSync
    var body: some View {
        Section {
            Label("iCloud backup & sync", systemImage: "icloud")
            Text(sync.status).font(.footnote).foregroundStyle(.secondary)
            Button("Sync now") { sync.syncNow() }.disabled(sync.syncing)
        } footer: {
            Text("Files are stored in Files → iCloud Drive → iScribr, including audio, readable Markdown transcripts, titles, summaries, and original text. Recently deleted files are recoverable for 30 days. Reinstall with the same Apple Account to restore synced files. Audio uploads after you stop recording. Downloaded models can be downloaded again.")
        }
    }
}
