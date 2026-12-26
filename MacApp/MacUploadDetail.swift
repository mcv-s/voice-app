import AppKit
import AVKit
import SwiftUI

struct MacUploadDetail: View {
    @ObservedObject var store: MacStore
    let id: UUID
    @ObservedObject private var library: ModelLibrary
    @StateObject private var playback = MediaPlayback()
    @State private var models = false
    @AppStorage("uploadModel") private var preferredModel = UploadPreferences.defaultModel.rawValue
    @State private var copied = false
    init(store: MacStore, id: UUID) {
        self.store = store
        self.id = id
        library = store.models
    }

    var body: some View {
        if let item = store.item(id) {
            Group {
                if item.job.status.canPauseOrResume {
                    if item.job.status == .transcribing, library.isPending(item.job.model) {
                        VStack(alignment: .leading, spacing: 16) {
                            Text(item.job.model.title).font(.title2.bold())
                            ModelDownloadState(library: library, model: item.job.model)
                        }.padding(28).frame(maxWidth: 940).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    } else {
                        TranscriptionProgressView(preview: store.preview, job: item.job, paused: store.paused, backgroundStatus: "")
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            MacMediaControls(playback: playback)
                            if let transcript = item.job.transcript, item.job.status == .complete {
                                MacTranscriptText(transcript: transcript, playback: playback) { text, cues, urgent in store.saveEdit(id, text: text, cues: cues, urgent: urgent) }.id(id)
                                if let previous = transcript.originalText { DisclosureGroup("Previous Transcription") { FilteredText(previous).textSelection(.enabled).font(.body) } }
                                if let issue = item.exportIssue {
                                    GroupBox("Watch-Folder Export") { Text(issue).foregroundStyle(.red); Button("Retry Export") { Task { await store.exportWatched(id) } } }
                                } else if !item.exported.isEmpty {
                                    HStack { Label("Saved to watch folder", systemImage: "checkmark.circle"); Spacer(); Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(item.exported.map { URL(fileURLWithPath: $0) }) } }.font(.callout).foregroundStyle(.secondary)
                                }
                            } else {
                                Form {
                                    LabeledContent("Transcription model") {
                                        Button { models = true } label: { HStack { Text(item.job.model.title); Image(systemName: "chevron.up.chevron.down").font(.caption) } }
                                    }
                                }.formStyle(.grouped).fixedSize(horizontal: false, vertical: true)
                                if let message = item.job.message { Text(message).foregroundStyle(.red).textSelection(.enabled) }
                                HStack { Spacer(); Button(item.job.status == .failed ? "Try Again" : "Transcribe") { store.enqueue([id]) }.buttonStyle(.borderedProminent).controlSize(.large); Spacer() }
                            }
                        }.padding(28).frame(maxWidth: 940).frame(maxWidth: .infinity)
                    }
                }
            }
            .toolbar {
                if item.job.status == .complete {
                    ToolbarItem {
                        Button {
                            NSApp.keyWindow?.makeFirstResponder(nil)
                            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(ProfanityFilter.apply(store.item(id)?.job.transcript?.text ?? ""), forType: .string)
                            copied = true
                            Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                        } label: { Label(copied ? "Copied" : "Copy Transcript", systemImage: copied ? "checkmark" : "doc.on.doc") }
                    }
                }
            }
            .sheet(isPresented: $models) {
                VStack(spacing: 0) {
                    HStack { Text("Transcription Model").font(.headline); Spacer(); Button("Done") { models = false }.keyboardShortcut(.defaultAction) }.padding(16)
                    Divider()
                    MacModelsView(store: store, purpose: .transcription, selection: Binding(get: { store.item(id)?.job.model ?? UploadPreferences.defaultModel }, set: { store.setModel($0, for: id) }))
                }.frame(width: 630, height: 600)
            }
            .safeAreaInset(edge: .bottom) {
                if item.job.status.canPauseOrResume {
                    Button(item.job.status == .paused ? "Resume transcription" : "Pause transcription") { Task { await store.toggleTranscriptionPause(id) } }.padding()
                }
            }
            .task(id: preferredModel + item.job.status.rawValue) {
                if item.watch == nil, item.job.status == .ready, item.job.model != UploadPreferences.model { store.setModel(UploadPreferences.model, for: id) }
            }
            .task(id: item.job.status) {
                if item.job.status != .queued && item.job.status != .transcribing { playback.load(store.source(item)) } else { playback.stop() }
            }.onDisappear { playback.stop() }
        }
    }
}

private struct MacMediaControls: View {
    @ObservedObject var playback: MediaPlayback
    var body: some View {
        VStack(spacing: 12) {
            if playback.isVideo, let player = playback.player { VideoPlayer(player: player).aspectRatio(16 / 9, contentMode: .fit).frame(maxHeight: 300) }
            HStack(spacing: 12) {
                Button { NSApp.keyWindow?.makeFirstResponder(nil); playback.toggle() } label: { Image(systemName: playback.playing ? "pause.fill" : "play.fill") }.help(playback.playing ? "Pause playback" : "Play media")
                Text(mediaTime(playback.position)).monospacedDigit().font(.caption).frame(width: 45)
                Slider(value: Binding(get: { playback.position }, set: { playback.seek($0) }), in: 0...max(0.01, playback.duration)).accessibilityLabel("Playback position")
                Text(mediaTime(playback.duration)).monospacedDigit().font(.caption).frame(width: 45)
                PlaybackVolumeButton(gain: Binding(get: { playback.gain }, set: playback.setGain))
            }.disabled(playback.player == nil)
            if let error = playback.error { Text(error).font(.caption).foregroundStyle(.red) }
        }
    }
}


struct MacJobProgress: View {
    @ObservedObject var library: ModelLibrary
    let job: UploadJob
    var body: some View {
        if library.downloading == job.model {
            PercentageBar(value: library.progress).controlSize(.small)
        } else if library.queued.contains(job.model) {
            Text("Model download queued").font(.caption).foregroundStyle(.secondary)
        } else {
            PercentageBar(value: job.progress).controlSize(.small)
        }
    }
}
