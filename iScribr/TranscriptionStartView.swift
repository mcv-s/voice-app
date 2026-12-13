import SwiftUI

/// The single-file start screen is shared by Uploads and the iOS share extension.
struct TranscriptionStartView<Status: View>: View {
    let playback: MediaPlayback?
    let name: String
    let model: CaptionModel
    let installed: Bool
    var retry = false
    var disabled = false
    var working = false
    var playbackDisabled = false
    var contentPadding: CGFloat = 22
    var message: String?
    let showModelPicker: () -> Void
    let start: () -> Void
    @ViewBuilder let status: () -> Status

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if let playback {
                    MediaPlayerCard(playback: playback, name: name, disabled: playbackDisabled)
                } else {
                    Label(name, systemImage: "waveform").font(.headline)
                }
                Button(action: showModelPicker) {
                    HStack {
                        Image(systemName: "cpu")
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Transcription model").font(.caption).foregroundStyle(.secondary)
                            Text(model.title).font(.headline)
                        }
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }.padding(18).background(VoiceTheme.surface, in: RoundedRectangle(cornerRadius: 16))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                if let message { Text(message).font(.callout).foregroundStyle(.red) }
                VStack(spacing: 10) {
                    Button(action: start) {
                        HStack {
                            if working { ProgressView().tint(.white) }
                            Label(working ? "Downloading model…" : !installed ? "Download model & transcribe" : retry ? "Try again" : "Transcribe",
                                  systemImage: installed ? "text.bubble" : "arrow.down.circle")
                        }.font(.headline).frame(maxWidth: .infinity).padding(20).foregroundStyle(.white)
                            .background(VoiceTheme.button, in: RoundedRectangle(cornerRadius: 16)).contentShape(Rectangle())
                    }.disabled(disabled)
                    status()
                    if !disabled, !installed {
                        Text(model.sizeLabel + " download").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.padding(contentPadding)
        }.scrollDismissesKeyboard(.interactively)
            .background(VoiceTheme.background)
    }
}
