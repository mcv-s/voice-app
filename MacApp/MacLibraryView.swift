import AppKit
import CoreTransferable
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

private enum LibraryFilter: String, CaseIterable, Identifiable {
    case all = "Uploads", queue = "Queue", complete = "Completed"
    var id: Self { self }
    var icon: String { self == .all ? "tray" : self == .queue ? "list.bullet.rectangle" : "checkmark.circle" }
}
struct MacLibraryView: View {
    @ObservedObject var store: MacStore
    @Environment(\.undoManager) private var undoManager
    @State private var filter: LibraryFilter? = .all
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var search = ""
    @State private var linkSheet = false
    @State private var link = ""
    @State private var targeted = false
    @State private var photos: [PhotosPickerItem] = []
    private var visible: [MacUpload] {
        let hits = store.matching(search)
        return store.uploads.filter { item in
            let matches = filter == .queue ? [.queued, .transcribing].contains(item.job.status) : filter == .complete ? item.job.status == .complete : true
            return matches && (search.isEmpty || item.job.name.localizedCaseInsensitiveContains(search) || (hits?.contains(item.id) ?? (item.job.transcript?.text.localizedCaseInsensitiveContains(search) == true)))
        }.sorted { $0.job.date > $1.job.date }
    }
    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(selection: $filter) {
                Section("Library") {
                    ForEach(LibraryFilter.allCases) { item in
                        Label { HStack { Text(item.rawValue); Spacer(); if item == .queue && store.pendingCount > 0 { Text(store.pendingCount, format: .number).foregroundStyle(.secondary) } } } icon: { Image(systemName: item.icon) }.tag(item)
                    }
                }
            }.listStyle(.sidebar).navigationTitle("iScribr").navigationSplitViewColumnWidth(min: 150, ideal: 180, max: 240)
        } content: {
            VStack(spacing: 0) {
                List(selection: $store.selection) {
                    ForEach(visible) { item in
                        fileRow(item).tag(item.id)
                            .contextMenu {
                                    if item.job.status.canPauseOrResume {
                                        Button { Task { await store.toggleTranscriptionPause(item.id) } } label: { Label(item.job.status == .paused ? "Resume transcription" : "Pause transcription", systemImage: item.job.status == .paused ? "play" : "pause") }
                                    }
                                if item.job.status == .complete {
                                    Menu("Transcribe Again") { ForEach(CaptionModel.recommendedForFiles) { model in Button(model.title) { store.transcribeAgain(actionIDs(item.id), model: model) } } }
                                } else { Button("Transcribe") { store.enqueue(actionIDs(item.id)) }.disabled(item.job.status == .transcribing) }
                                Button("Export…") { store.export(actionIDs(item.id)) }.disabled(item.job.status == .transcribing)
                                Button("Show Original in Finder") { NSWorkspace.shared.activateFileViewerSelecting([store.source(item)]) }
                                Divider()
                                Button("Delete", role: .destructive) { store.confirmDelete(actionIDs(item.id), undoManager: undoManager) }
                            }
                    }
                }.listStyle(.inset).onDeleteCommand { store.confirmDelete(store.selection, undoManager: undoManager) }
                Divider()
                HStack { Text("\(visible.count) files"); Spacer(); if store.importing { ProgressView().controlSize(.mini) }; if store.canUndoDelete { Button("Undo Delete") { store.undoDelete() }.buttonStyle(.borderless) } }.font(.caption).foregroundStyle(.secondary).padding(10)
            }.navigationTitle(filter?.rawValue ?? "Uploads").navigationSplitViewColumnWidth(min: 240, ideal: 310, max: 440)
                .searchable(text: $search, prompt: "Search uploads")
        } detail: {
            Group {
                if store.selected.count == 1, let item = store.selected.first { MacUploadDetail(store: store, id: item.id).id(item.id) }
                else if store.selected.count > 1 {
                    VStack(spacing: 16) {
                        Image(systemName: "doc.on.doc").font(.system(size: 38)).foregroundStyle(.secondary)
                        Text("\(store.selected.count) files selected").font(.title2)
                        HStack { Button("Transcribe") { store.enqueue(store.selection) }; Button("Export…") { store.export(store.selection) }; Button("Delete…") { store.confirmDelete(store.selection, undoManager: undoManager) } }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 16) {
                        Image(systemName: "waveform").font(.system(size: 42, weight: .light)).foregroundStyle(.secondary)
                        Text("Transcribe audio and video").font(.title2)
                        Text("Import a file or drop media into this window.").foregroundStyle(.secondary)
                        HStack(spacing: 8) { Button("Import Files…") { store.openFiles() }.buttonStyle(.borderedProminent); importMenu }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.frame(minWidth: 420).navigationTitle(store.selected.count == 1 ? store.selected[0].job.name : "iScribr")
        }
        .frame(minWidth: 960, minHeight: 620)
        .toolbar {
            ToolbarItemGroup {
                Button { store.openFiles() } label: { Label("Import Files…", systemImage: "plus") }.help("Import files (⌘O)")
                importMenu
                Button { store.togglePause() } label: { Label(store.paused ? "Resume Queue" : "Pause Queue", systemImage: store.paused ? "play" : "pause") }.help(store.paused ? "Resume queue" : "Pause after current file")
                Button { store.export(store.selection) } label: { Label("Export…", systemImage: "square.and.arrow.up") }.disabled(store.selected.isEmpty || store.selected.contains { $0.job.status == .transcribing })
            }
        }
        .onDrop(of: [.fileURL, .url], isTargeted: $targeted, perform: drop)
        .overlay { if targeted { RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: 2).padding(3).allowsHitTesting(false) } }
        .sheet(isPresented: $linkSheet) {
            VStack(alignment: .leading, spacing: 18) {
                Text("Import from Link").font(.headline)
                TextField("Direct audio or video URL", text: $link).textFieldStyle(.roundedBorder).frame(width: 440)
                Text("Use a direct downloadable media-file link.").font(.callout).foregroundStyle(.secondary)
                HStack { Spacer(); Button("Cancel") { linkSheet = false }.keyboardShortcut(.cancelAction); Button("Import") { let value = link; link = ""; linkSheet = false; Task { await store.importLink(value) } }.keyboardShortcut(.defaultAction).disabled(link.isEmpty) }
            }.padding(24)
        }
        .sheet(isPresented: $store.showingExport) { MacExportSheet(store: store, ids: store.exportSelection) }
        .alert("iScribr", isPresented: Binding(get: { store.issue != nil }, set: { if !$0 { store.issue = nil } })) { Button("OK") { store.issue = nil } } message: { Text(store.issue ?? "") }
        .onChange(of: photos) { items in
            guard !items.isEmpty else { return }
            Task {
                var urls: [URL] = []
                for item in items { if let file = try? await item.loadTransferable(type: MacPhotosFile.self) { urls.append(file.url) } }
                _ = await store.importFiles(urls, enqueue: urls.count > 1)
                for url in urls { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                photos = []
            }
        }
    }
    private var importMenu: some View {
        Menu {
            Button("Import from Link…") { linkSheet = true }
            PhotosPicker(selection: $photos, matching: .videos) { Label("Photos & Videos…", systemImage: "photo") }
            Divider()
            Button("Add Files to Queue…") { store.openFiles(queue: true) }
        } label: { Label("Other Import Sources", systemImage: "ellipsis") }.menuStyle(.borderlessButton).fixedSize().help("Other import sources")
    }
    private func actionIDs(_ id: UUID) -> Set<UUID> { store.selection.contains(id) ? store.selection : [id] }
    private func fileRow(_ upload: MacUpload) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: upload.job.status == .complete ? "checkmark.circle" : upload.job.status == .failed ? "exclamationmark.circle" : "waveform").foregroundStyle(upload.job.status == .failed ? .red : .secondary).padding(.top, 2)
            VStack(alignment: .leading, spacing: 5) {
                Text(upload.job.name).lineLimit(2)
                Text(upload.job.status.label).font(.caption).foregroundStyle(.secondary)
                if upload.job.status == .transcribing {
                    MacJobProgress(library: store.models, job: upload.job)
                }
                if upload.watch != nil { Label("Watch folder", systemImage: "folder").font(.caption2).foregroundStyle(.secondary) }
                if upload.exportIssue != nil { Text("Export needs attention").font(.caption).foregroundStyle(.red) }
            }
        }.padding(.vertical, 5)
    }
    private func drop(_ providers: [NSItemProvider]) -> Bool {
        Task {
            var urls: [URL] = []
            for provider in providers {
                let type = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) ? UTType.fileURL.identifier : UTType.url.identifier
                let url: URL? = await withCheckedContinuation { continuation in
                    provider.loadItem(forTypeIdentifier: type, options: nil) { item, _ in continuation.resume(returning: (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }) }
                }
                if let url, url.isFileURL { urls.append(url) }
                else if let url { await store.importLink(url.absoluteString) }
            }
            if !urls.isEmpty { _ = await store.importFiles(urls, enqueue: urls.count > 1) }
        }
        return !providers.isEmpty
    }
}

private struct MacPhotosFile: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("iScribrPhotos-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent(received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: destination)
            return MacPhotosFile(url: destination)
        }
    }
}
