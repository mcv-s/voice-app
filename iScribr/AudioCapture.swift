import AVFoundation
import Foundation

struct LiveAudioSlice: Sendable {
    let samples: [Float]
    let startFrame: Int
    let skippedFrames: Int
    var restartStream = false
}

struct MicrophoneSnapshot: Sendable {
    let level: Float
    let decibels: Float
    let peakDecibels: Float?
    let receivedBuffers: Int
    let convertedFrames: Int
    let skippedFrames: Int
    let peakBacklog: Int
    let inputName: String
}

// The audio callback measures the actual input before conversion. The held peak
// survives until the UI polls it, so short taps are visible rather than missed.
final class AudioCapture: @unchecked Sendable {
    private var engine: AVAudioEngine?
    private let lock = NSLock()
    private var samples: [Float] = []
    private var readOffset = 0
    var backlog: Int { lock.withLock { samples.count - readOffset } }
    private var heldPeak: Float = 0
    private var recordingPeak: Float = 0
    private var receivedBuffers = 0
    private var convertedFrames = 0
    private var inputName = "Microphone"
    private(set) var diagnosticInput = "Microphone"
    private var captureError: String?
    private var tapped = false
    private var skippedFrames = 0
    private var bufferLimit = LiveBuffer.capacity
    private var peakBacklog = 0
    private var firstBufferedFrame = 0
    private var lastReadFrame = 0
    private var paused = false
    private var muted = false
    private var profile: ListeningProfile = .original
    private var leveler = SpeechLeveler()
    private let processing = NSLock()
    private let chunkFrames = LiveBuffer.slice
    private var restartRequested = false
    #if DEBUG
    private var fixtureTask: Task<Void, Never>?
    #endif
    private var audioSink: (@Sendable ([Float]) -> Bool)?

    private func reset() {
        lock.lock(); defer { lock.unlock() }
        leveler = SpeechLeveler()
        skippedFrames = 0; peakBacklog = 0
        samples = []; readOffset = 0; firstBufferedFrame = 0; lastReadFrame = 0; heldPeak = 0; recordingPeak = 0; receivedBuffers = 0; convertedFrames = 0; captureError = nil
    }

    func start(keepStartupAudio: Bool = false, audioSink: (@Sendable ([Float]) -> Bool)? = nil) throws {
        lock.withLock {
            self.audioSink = audioSink
            bufferLimit = keepStartupAudio ? LiveBuffer.startupCapacity : LiveBuffer.capacity
        }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--microphone-fixture") {
            let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("streaming-fixture.wav")
            let file = try AVAudioFile(forReading: url)
            guard file.processingFormat.sampleRate == 16000, file.processingFormat.channelCount == 1 else { throw CaptionError.message("Fixture must be 16-kHz mono.") }
            let data = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
            try file.read(into: data)
            let values = Array(UnsafeBufferPointer(start: data.floatChannelData![0], count: Int(data.frameLength)))
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
            let (target, converter) = try Self.makeConverter(format)
            reset(); inputName = "Test audio fixture"
            fixtureTask = Task.detached { [weak self] in
                var offset = 0
                while !Task.isCancelled {
                    guard let self else { return }
                    let count = min(1600, values.count - offset)
                    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
                    buffer.frameLength = AVAudioFrameCount(count)
                    for i in 0..<count { buffer.floatChannelData![0][i] = values[offset + i] }
                    self.consume(buffer, target: target, converter: converter)
                    offset = (offset + count) % values.count
                    try? await Task.sleep(nanoseconds: UInt64(Double(count) / 16000 * 1_000_000_000))
                }
            }
            return
        }
        #endif
        let session = AVAudioSession.sharedInstance()
        let mode = lock.withLock { profile }
        try startMicrophone(session, requested: mode, fallback: false)
    }

    private func startMicrophone(_ session: AVAudioSession, requested mode: ListeningProfile,
                                 fallback: Bool) throws {
        var engine = AVAudioEngine()
        var applied: ListeningProfile = fallback ? .automatic : mode
        let priorInput = session.currentRoute.inputs.first
        var options: AVAudioSession.CategoryOptions = []
        if priorInput?.portType == .bluetoothHFP {
            if #available(iOS 26, *) { options.insert(.allowBluetoothHFP) }
            else { options.insert(.allowBluetooth) }
        }
        func configure(_ requested: ListeningProfile) throws {
            if requested == .speakerphone {
                try session.setCategory(.playAndRecord, mode: .videoChat, options: [.defaultToSpeaker])
            } else {
                try session.setCategory(.record, mode: requested == .original ? .measurement : .default, options: options)
            }
            try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try session.setActive(true)
            if requested == .speakerphone {
                guard session.currentRoute.inputs.first?.portType == .builtInMic else {
                    throw CaptionError.message("Voice processing requires the built-in microphone.")
                }
                try engine.inputNode.setVoiceProcessingEnabled(true)
                guard engine.inputNode.isVoiceProcessingEnabled else { throw CaptionError.message("Voice processing unavailable.") }
            }
        }
        if mode == .speakerphone, let port = priorInput, port.portType != .builtInMic {
            applied = .automatic
        }
        do { try configure(applied) }
        catch {
            guard applied == .speakerphone || applied == .original else { throw error }
            engine = AVAudioEngine()
            applied = .automatic
            try configure(applied)
        }
        var route = session.currentRoute.inputs.first
        if let port = route, port.portType == .builtInMic {
            let sources = port.dataSources ?? []
            var request: (AVAudioSessionDataSourceDescription, AVAudioSession.PolarPattern)?
            if applied == .meeting, let source = sources.first(where: { $0.supportedPolarPatterns?.contains(.omnidirectional) == true }) {
                request = (source, .omnidirectional)
            } else if applied == .lecture {
                for pattern in [AVAudioSession.PolarPattern.cardioid, .subcardioid] {
                    if let rear = sources.first(where: { $0.orientation == .back && $0.supportedPolarPatterns?.contains(pattern) == true }) {
                        request = (rear, pattern)
                        break
                    }
                }
            }
            if let (source, pattern) = request {
                do {
                    try source.setPreferredPolarPattern(pattern)
                    try port.setPreferredDataSource(source)
                } catch {
                    try? source.setPreferredPolarPattern(nil)
                    try? port.setPreferredDataSource(nil)
                }
            } else if applied != .speakerphone {
                try? port.selectedDataSource?.setPreferredPolarPattern(nil)
                try? port.setPreferredDataSource(nil)
            }
            route = session.currentRoute.inputs.first
        }
        let selected = route?.selectedDataSource
        let pattern = selected?.selectedPolarPattern
        let description = pattern == .omnidirectional ? "Omni" :
            pattern == .cardioid || pattern == .subcardioid ? "Directional" :
            applied == .speakerphone ? "Voice processing" : "System"
        self.engine = engine
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let (target, converter) = try Self.makeConverter(format)
        reset()
        lock.lock()
        profile = applied
        diagnosticInput = [route?.portType == .builtInMic ? "Built-in" : "External", applied.title, description].joined(separator: " · ")
        inputName = [route?.portName, selected?.dataSourceName, description, applied == mode ? nil : "Automatic fallback"]
            .compactMap { $0 }.joined(separator: " · ")
        lock.unlock()
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.consume(buffer, target: target, converter: converter)
        }
        tapped = true
        engine.prepare()
        do { try engine.start() }
        catch {
            guard !fallback, applied == .speakerphone || applied == .original,
                  lock.withLock({ convertedFrames == 0 }) else { stop(); throw error }
            engine.stop()
            input.removeTap(onBus: 0)
            tapped = false
            self.engine = nil
            try? session.setActive(false)
            try startMicrophone(session, requested: mode, fallback: true)
        }
    }

    private static func makeConverter(_ format: AVAudioFormat) throws -> (AVAudioFormat, AVAudioConverter) {
        guard format.sampleRate > 0, format.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: target) else {
            throw CaptionError.message("No microphone is available. Check the audio input and try again.")
        }
        // USB interfaces may carry the microphone only on the right channel.
        converter.downmix = true
        return (target, converter)
    }

    func setControls(paused: Bool, muted: Bool, profile: ListeningProfile) {
        lock.lock(); defer { lock.unlock() }
        if self.paused && !paused { restartRequested = true }
        self.paused = paused; self.muted = muted
        if !tapped { self.profile = profile }
        if paused || muted { heldPeak = 0 }
    }
    private func consume(_ buffer: AVAudioPCMBuffer, target: AVAudioFormat, converter: AVAudioConverter) {
        lock.lock()
        let paused = self.paused, muted = self.muted
        lock.unlock()
        guard !paused else { return }
        var peak: Float = 0
        if let channels = buffer.floatChannelData {
            let channelCount = Int(buffer.format.channelCount)
            let stride = buffer.format.isInterleaved ? channelCount : 1
            for channel in 0..<channelCount {
                let data = channels[buffer.format.isInterleaved ? 0 : channel]
                let offset = buffer.format.isInterleaved ? channel : 0
                for frame in 0..<Int(buffer.frameLength) { peak = max(peak, abs(data[frame * stride + offset])) }
            }
        }
        lock.lock()
        if !muted && !self.muted && !self.paused {
            heldPeak = max(heldPeak, peak)
            recordingPeak = max(recordingPeak, peak)
        }
        receivedBuffers += 1
        lock.unlock()
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16000 / buffer.format.sampleRate + 32)
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            lock.withLock { captureError = "Not enough memory to continue recording." }
            return
        }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true; status.pointee = .haveData; return buffer
        }
        lock.lock(); defer { lock.unlock() }
        guard !self.paused else { return }
        if let error { captureError = "Microphone audio conversion failed: \(error.localizedDescription)"; return }
        guard let channel = output.floatChannelData?[0] else { return }
        let count = Int(output.frameLength)
        let values = muted || self.muted ? [Float](repeating: 0, count: count) :
            Array(UnsafeBufferPointer(start: channel, count: count))
        // Persist every frame independently, even when recognition is slow.
        guard audioSink?(values) != false else { return }
        convertedFrames += values.count
        samples.append(contentsOf: values)
        let unread = samples.count - readOffset
        peakBacklog = max(peakBacklog, min(unread, bufferLimit))
        let discard = LiveBuffer.discard(unread, limit: bufferLimit)
        if discard > 0 {
            skippedFrames += discard
            readOffset += discard; firstBufferedFrame += discard
        }
        compactSamples()
    }

    func takeLatest(final: Bool = false) throws -> LiveAudioSlice? {
        lock.lock()
        if let captureError { lock.unlock(); throw CaptionError.message(captureError) }
        let unread = samples.count - readOffset
        let count = final ? min(unread, chunkFrames) : chunkFrames
        guard count > 0, unread >= count else { lock.unlock(); return nil }
        let start = firstBufferedFrame
        let result = LiveAudioSlice(samples: Array(samples[readOffset..<(readOffset + count)]), startFrame: start, skippedFrames: max(0, start - lastReadFrame), restartStream: restartRequested)
        readOffset += count; firstBufferedFrame += count; lastReadFrame = firstBufferedFrame; restartRequested = false
        if bufferLimit != LiveBuffer.capacity && LiveBuffer.caughtUp(consumed: lastReadFrame, unread: unread - count) {
            bufferLimit = LiveBuffer.capacity
        }
        compactSamples()
        let mode = profile
        lock.unlock()
        return processing.withLock {
            if result.restartStream || result.skippedFrames > 0 || result.samples.allSatisfy({ $0 == 0 }) {
                leveler = SpeechLeveler()
            }
            return LiveAudioSlice(samples: leveler.process(result.samples, mode: mode), startFrame: result.startFrame,
                                  skippedFrames: result.skippedFrames, restartStream: result.restartStream)
        }
    }

    func take(final: Bool = false) throws -> [Float]? {
        try takeLatest(final: final)?.samples
    }

    private func compactSamples() {
        if readOffset >= 3200 && readOffset >= samples.count / 2 {
            samples.removeFirst(readOffset)
            readOffset = 0
        }
    }

    var refinementAvailable: Bool {
        lock.withLock { !paused && !muted && captureError == nil && samples.count - readOffset < 4800 }
    }

    func microphoneSnapshot() -> MicrophoneSnapshot {
        lock.lock(); defer { lock.unlock() }
        let db = max(-60, min(0, 20 * log10(max(heldPeak, 0.000001))))
        heldPeak = 0
        return MicrophoneSnapshot(level: (db + 60) / 60, decibels: db,
                                  peakDecibels: recordingPeak > 0 ? 20 * log10(recordingPeak) : nil,
                                  receivedBuffers: receivedBuffers,
                                  convertedFrames: convertedFrames, skippedFrames: skippedFrames,
                                  peakBacklog: peakBacklog, inputName: inputName.isEmpty ? "Microphone" : inputName)
    }

    func stop() {
        #if DEBUG
        fixtureTask?.cancel(); fixtureTask = nil
        #endif
        engine?.stop()
        if tapped { engine?.inputNode.removeTap(onBus: 0); tapped = false }
        engine = nil
        lock.withLock { audioSink = nil }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func clearBufferedAudio() {
        lock.withLock { samples = []; readOffset = 0 }
    }

    #if DEBUG
    static func conversionSmokeTest() throws -> Bool {
        // Exercise the same callback/converter path with common Mac input formats.
        for (rate, channels) in [(48000.0, AVAudioChannelCount(2)), (44100.0, AVAudioChannelCount(1)), (16000.0, AVAudioChannelCount(1))] {
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: channels, interleaved: false)!
            let (target, converter) = try makeConverter(format)
            let capture = AudioCapture()
            let frames = AVAudioFrameCount(rate / 10)
            for block in 0..<10 {
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
                buffer.frameLength = frames
                for ch in 0..<Int(channels) {
                    for i in 0..<Int(frames) {
                        buffer.floatChannelData![ch][i] = (channels == 2 && ch == 0 ? 0 : 0.1) * sin(Float(2 * Double.pi * 440 * Double(block * Int(frames) + i) / rate))
                    }
                }
                capture.consume(buffer, target: target, converter: converter)
            }
            let snapshot = capture.microphoneSnapshot()
            guard snapshot.receivedBuffers == 10, snapshot.convertedFrames > 15000,
                  abs(snapshot.decibels - (-20)) < 0.2, snapshot.level > 0.6 else { return false }
            var output: [Float] = []
            while let block = try capture.take(final: true) { output += block }
            let rms = sqrt(output.reduce(Float(0)) { $0 + $1 * $1 } / Float(output.count))
            let quiet = capture.microphoneSnapshot()
            guard rms > 0.02, rms < 0.09, quiet.level == 0,
                  let peak = quiet.peakDecibels, abs(peak + 20) < 0.2 else { return false }
            capture.reset()
            guard capture.microphoneSnapshot().peakDecibels == nil else { return false }
        }
        return true
    }
    #endif
}

#if DEBUG
extension AudioCapture {
    static func backlogRecordingSmokeTest() async throws -> Bool {
        let recorder = RefinementAudio()
        try await recorder.start()
        let capture = AudioCapture()
        capture.audioSink = { recorder.enqueue($0) }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let (target, converter) = try makeConverter(format)
        // A 12-second stall is lossless. An overrun drops live frames only.
        for block in 0..<140 {
            if block == 120 && capture.backlog != LiveBuffer.capacity { return false }
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600)!
            buffer.frameLength = 1600
            for i in 0..<1600 { buffer.floatChannelData![0][i] = 0.1 * sin(Float(block * 1600 + i) * 0.1) }
            capture.consume(buffer, target: target, converter: converter)
        }
        let beforeRead = capture.microphoneSnapshot()
        let slice = try capture.takeLatest()
        guard let url = await recorder.close() else { return false }
        defer { try? FileManager.default.removeItem(at: url) }
        let saved = try AVAudioFile(forReading: url)
        guard let slice else { return false }
        return saved.length == 224000 && slice.startFrame >= 96000 && slice.samples.count == 1600 &&
            beforeRead.peakBacklog == LiveBuffer.capacity && beforeRead.skippedFrames == slice.skippedFrames &&
            beforeRead.skippedFrames == slice.startFrame
    }
}
#endif

#if DEBUG
extension AudioCapture {
    static func controlSmokeTest() async throws -> Bool {
        let recorder = RefinementAudio(); try await recorder.start()
        let capture = AudioCapture(); capture.audioSink = { recorder.enqueue($0) }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let (target, converter) = try makeConverter(format)
        func feed(_ count: Int) {
            for _ in 0..<count {
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600)!
                buffer.frameLength = 1600
                for i in 0..<1600 { buffer.floatChannelData![0][i] = 0.002 * sin(Float(i) * 0.1) }
                capture.consume(buffer, target: target, converter: converter)
            }
        }
        func drain() throws -> [Float] {
            var values: [Float] = []
            while let block = try capture.takeLatest(final: true) { values += block.samples }
            return values
        }
        func rms(_ samples: [Float]) -> Float { sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(max(1, samples.count))) }
        feed(10); let normal = rms(try drain())
        capture.setControls(paused: false, muted: false, profile: .meeting); feed(10)
        let ambient = rms(try drain())
        capture.setControls(paused: false, muted: true, profile: .meeting); feed(10)
        let muted = rms(try drain()); let before = capture.microphoneSnapshot().convertedFrames
        capture.setControls(paused: true, muted: true, profile: .meeting); feed(5)
        let paused = capture.microphoneSnapshot().convertedFrames == before
        capture.setControls(paused: false, muted: false, profile: .conversation); feed(1)
        let resumed = try capture.takeLatest()?.restartStream == true
        guard let url = await recorder.close() else { return false }
        defer { try? FileManager.default.removeItem(at: url) }
        let audio = try AVAudioFile(forReading: url)
        return ambient > normal * 3 && muted == 0 && paused && resumed && audio.length == 49600
    }
}
#endif
