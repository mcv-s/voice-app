import AVFoundation
import MediaToolbox
import os
import SwiftUI

/// The audio mix tap applies gain above unity while keeping peaks below full scale.
final class PlaybackGain: Sendable {
    static let preferenceKey = "playbackGain"
    static let range = 0.0...2.5
    private let level: OSAllocatedUnfairLock<Float>

    init(_ value: Double) { level = OSAllocatedUnfairLock(initialState: Float(value)) }
    func set(_ value: Double) { level.withLock { $0 = Float(value) } }

    func mix(for tracks: [AVAssetTrack]) -> AVAudioMix? {
        let inputs = tracks.compactMap { track -> AVAudioMixInputParameters? in
            let state = TapState(level: level)
            var callbacks = MTAudioProcessingTapCallbacks(
                version: kMTAudioProcessingTapCallbacksVersion_0,
                clientInfo: Unmanaged.passUnretained(state).toOpaque(),
                init: { _, info, storage in
                    if let info { storage.pointee = Unmanaged<TapState>.fromOpaque(info).retain().toOpaque() }
                },
                finalize: { tap in Unmanaged<TapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
                prepare: { tap, _, format in
                    let state = Unmanaged<TapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                    state.format = format.pointee
                },
                unprepare: nil,
                process: { tap, frames, _, buffers, framesOut, flagsOut in
                    let status = MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, nil, framesOut)
                    guard status == noErr else { framesOut.pointee = 0; return }
                    let state = Unmanaged<TapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                    state.process(UnsafeMutableAudioBufferListPointer(buffers))
                }
            )
            var tap: MTAudioProcessingTap?
            guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr,
                  let tap else { return nil }
            let input = AVMutableAudioMixInputParameters(track: track)
            input.audioTapProcessor = tap
            return input
        }
        guard !inputs.isEmpty else { return nil }
        let mix = AVMutableAudioMix()
        mix.inputParameters = inputs
        return mix
    }

    private final class TapState {
        let level: OSAllocatedUnfairLock<Float>
        var format = AudioStreamBasicDescription()
        var gain: Float
        init(level: OSAllocatedUnfairLock<Float>) {
            self.level = level
            gain = level.withLock { $0 }
        }
        func process(_ buffers: UnsafeMutableAudioBufferListPointer) {
            guard format.mFormatID == kAudioFormatLinearPCM else { return }
            let target = level.withLockIfAvailable { $0 } ?? gain
            guard target != 1 || gain != 1 else { return }
            let rampFrames = max(1, Float(format.mSampleRate) * 0.025)
            var frameCount = 0
            for buffer in buffers {
                guard let data = buffer.mData else { continue }
                let channels = max(1, Int(buffer.mNumberChannels))
                if format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 {
                    let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                    let samples = data.assumingMemoryBound(to: Float.self)
                    for index in 0..<count {
                        let amount = gain + (target - gain) * min(1, Float(index / channels + 1) / rampFrames)
                        samples[index] = Self.scale(samples[index], by: amount)
                    }
                    frameCount = max(frameCount, count / channels)
                } else if format.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0, format.mBitsPerChannel == 16 {
                    let count = Int(buffer.mDataByteSize) / MemoryLayout<Int16>.size
                    let samples = data.assumingMemoryBound(to: Int16.self)
                    for index in 0..<count {
                        let amount = gain + (target - gain) * min(1, Float(index / channels + 1) / rampFrames)
                        samples[index] = Int16(Self.scale(Float(samples[index]) / 32768, by: amount) * 32767)
                    }
                    frameCount = max(frameCount, count / channels)
                }
            }
            gain += (target - gain) * min(1, Float(frameCount) / rampFrames)
        }
        private static func scale(_ sample: Float, by gain: Float) -> Float {
            let value = sample * gain
            let magnitude = abs(value)
            guard gain > 1, magnitude > 0.85 else { return min(1, max(-1, value)) }
            let excess = magnitude - 0.85
            let limited = 0.85 + 0.15 * excess / (0.15 + excess)
            return value < 0 ? -limited : limited
        }
    }
}

struct PlaybackVolumeButton: View {
    @Binding var gain: Double
    @State private var showingVolume = false
    var body: some View {
        Button { showingVolume.toggle() } label: {
            Image(systemName: gain == 0 ? "speaker.slash" : "speaker.wave.2")
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.borderless)
            .accessibilityLabel("Playback volume")
            .popover(isPresented: $showingVolume, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Playback volume").font(.headline)
                        Spacer()
                        Text(gain, format: .percent.precision(.fractionLength(0)))
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    Slider(value: $gain, in: PlaybackGain.range, step: 0.05).accessibilityLabel("Playback volume")
                    Button("Done") { showingVolume = false }.frame(maxWidth: .infinity, alignment: .trailing)
                }.padding(20).frame(width: 270)
                #if os(iOS)
                .presentationCompactAdaptation(.popover)
                #endif
            }
    }
}
