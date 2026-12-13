import AVKit
import SwiftUI

struct MediaPlayerCard: View {
    @ObservedObject var playback: MediaPlayback
    var name: String
    var disabled = false
    var body: some View {
        VStack(spacing: 14) {
            if playback.isVideo, let player = playback.player {
                VideoPlayer(player: player).aspectRatio(16 / 9, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                HStack(spacing: 12) {
                    Image(systemName: "waveform").font(.title).foregroundColor(VoiceTheme.accent)
                    Text(name).font(.headline).lineLimit(2)
                    Spacer(minLength: 0)
                }.padding(.vertical, 8)
            }
            HStack(spacing: 12) {
                Button { playback.toggle() } label: {
                    Image(systemName: playback.playing ? "pause.fill" : "play.fill").font(.title2).frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }.accessibilityLabel(playback.playing ? "Pause playback" : "Play media")
                Slider(value: Binding(get: { playback.position }, set: { playback.seek($0) }), in: 0...max(0.01, playback.duration))
                    .accessibilityLabel("Playback position")
                PlaybackVolumeButton(gain: Binding(get: { playback.gain }, set: playback.setGain))
            }.disabled(disabled || playback.player == nil)
            HStack { Text(mediaTime(playback.position)); Spacer(); Text(mediaTime(playback.duration)) }
                .font(.caption.monospacedDigit()).foregroundColor(.secondary)
            if let error = playback.error { Text(error).font(.caption).foregroundColor(.red) }
        }.padding(16).background(VoiceTheme.surface, in: RoundedRectangle(cornerRadius: 18))
    }
}

