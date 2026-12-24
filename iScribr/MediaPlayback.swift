import AVFoundation
import SwiftUI

@MainActor
final class MediaPlayback: ObservableObject {
    @Published var player: AVPlayer?
    @Published var isVideo = false
    @Published var position = 0.0
    private(set) var seekRevision = 0
    @Published var duration = 0.0
    @Published var playing = false
    @Published var error: String?
    @Published private(set) var gain: Double
    private let amplification: PlaybackGain
    private let defaultGain: Double
    private var observer: Any?

    init(recording: Bool = false) {
        defaultGain = recording ? 1.8 : 1.5
        let saved = UserDefaults.standard.object(forKey: PlaybackGain.preferenceKey) as? Double
        let initialGain = saved.flatMap { PlaybackGain.range.contains($0) ? $0 : nil } ?? defaultGain
        gain = initialGain
        amplification = PlaybackGain(initialGain)
    }

    private var loadTask: Task<Void, Never>?

    func setGain(_ value: Double) {
        guard PlaybackGain.range.contains(value) else { return }
        gain = value
        amplification.set(value)
        UserDefaults.standard.set(value, forKey: PlaybackGain.preferenceKey)
    }

    func load(_ url: URL?) {
        stop()
        error = nil
        guard let url else { return }
        let saved = UserDefaults.standard.object(forKey: PlaybackGain.preferenceKey) as? Double
        gain = saved.flatMap { PlaybackGain.range.contains($0) ? $0 : nil } ?? defaultGain
        amplification.set(gain)
        let asset = AVURLAsset(url: url)
        loadTask = Task { [weak self] in
            do {
                async let duration = asset.load(.duration)
                async let video = asset.loadTracks(withMediaType: .video)
                async let audio = asset.loadTracks(withMediaType: .audio)
                let (length, videoTracks, audioTracks) = try await (duration, video, audio)
                guard let self, !Task.isCancelled else { return }
                let item = AVPlayerItem(asset: asset)
                item.audioMix = self.amplification.mix(for: audioTracks)
                let player = AVPlayer(playerItem: item)
                self.duration = length.seconds.isFinite ? max(0, length.seconds) : 0
                self.isVideo = !videoTracks.isEmpty
                self.player = player
                self.observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.08, preferredTimescale: 600), queue: .main) { [weak self, weak player] time in
                    Task { @MainActor in
                        guard let self, let player, self.player === player else { return }
                        if time.seconds.isFinite { self.position = max(0, time.seconds) }
                        self.playing = player.timeControlStatus == .playing
                        if player.currentItem?.status == .failed { self.error = player.currentItem?.error?.localizedDescription }
                    }
                }
            } catch { if !Task.isCancelled { self?.error = error.localizedDescription } }
        }
    }
    func toggle() {
        guard let player else { return }
        if player.rate != 0 { player.pause(); playing = false }
        else {
            #if os(iOS)
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
                try AVAudioSession.sharedInstance().setActive(true)
            } catch {
                self.error = error.localizedDescription
                return
            }
            #endif
            if duration > 0 && position >= duration - 0.05 { seek(0) }
            player.play()
            playing = true
        }
    }
    func seek(_ seconds: Double) {
        seekRevision += 1
        position = max(0, min(seconds, duration))
        player?.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }
    func stop() {
        loadTask?.cancel(); loadTask = nil
        player?.pause()
        if let observer { player?.removeTimeObserver(observer) }
        observer = nil; player = nil; position = 0; duration = 0; playing = false; isVideo = false
    }
}

func mediaTime(_ seconds: Double) -> String {
    let value = seconds.isFinite ? Int(max(0, seconds)) : 0
    return value >= 3600 ? String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60) : String(format: "%d:%02d", value / 60, value % 60)
}

