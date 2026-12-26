import AVFoundation
import Speech

actor CaptionEngine {
    private var sherpa: StreamingRecognizer?
    private var moonshine: MoonshineRecognizer?
    private var recurrent: CachedSpeechStream?
    private var unified: UnifiedStream?
    private var eou: ParakeetEOURecognizer?
    private var buffered: BufferedCaptionRecognizer?
    private let apple = AppleCaptionEngine()
    private var model: CaptionModel = .zipformer
    private var history: [RecognitionLine] = []
    private var epochLines: [RecognitionLine] = []
    private var epoch = 0
    private var offset = 0.0
    private var acceptedEnd = 0.0
    private var incremental = false
    private var livePartial: RecognitionLine?
    private var coveredEnd = 0.0

    func start(model: CaptionModel, incremental: Bool = false, at seconds: Double = 0) async throws {
        await cancel()
        self.model = model
        self.incremental = incremental
        epoch = 0; offset = seconds; acceptedEnd = seconds; coveredEnd = seconds
        guard model.isSpeechModel, model.isSupported else { throw CaptionError.message("Choose a supported voice model for live captions.") }
        if model == .apple { try await apple.start(incremental: incremental) }
        else if model.spec?.family == "moonshine" {
            let engine = MoonshineRecognizer(); moonshine = engine
            try await engine.start(model: model)
        } else if model == .parakeetEOU {
            let engine = ParakeetEOURecognizer(); eou = engine
            try await engine.start(model: model)
        } else if model.spec?.family == "cachedRNNT" {
            recurrent = try await CachedSpeechStream(model: model, streaming: incremental)
        } else if model.spec?.family == "unifiedCoreML" || model == .parakeetUnifiedNative {
            unified = try await UnifiedStream(model: model, live: incremental)
        } else if model.isLive && model.spec?.family != "crispasr" {
            let engine = StreamingRecognizer(); sherpa = engine
            try await engine.start(model: model, live: incremental)
        } else {
            let engine = BufferedCaptionRecognizer(model: model)
            try await engine.prepare()
            buffered = engine
        }
    }
    func accept(_ samples: [Float], final: Bool = false) async throws -> CaptionResult {
        acceptedEnd += Double(samples.count) / 16000
        let result: CaptionResult
        if let moonshine { result = try await moonshine.accept(samples, final: final, incremental: incremental) }
        else if let recurrent { result = try await recurrent.accept(samples, final: final, incremental: incremental) }
        else if let unified { result = try await unified.accept(samples, final: final, incremental: incremental) }
        else if let eou { result = try await eou.accept(samples, final: final, incremental: incremental) }
        else if let sherpa { result = try await sherpa.accept(samples, final: final, incremental: incremental) }
        else if let buffered { result = try await buffered.accept(samples, final: final, incremental: incremental) }
        else { result = try await apple.accept(samples, final: final) }
        var update = wrap(result)
        if incremental, !final, let moonshine, acceptedEnd - offset >= 120, await moonshine.canRotateLiveStream {
            let flushed = wrap(try await moonshine.accept([], final: true, incremental: true))
            update.lines.append(contentsOf: flushed.lines)
            try await restartStream(at: acceptedEnd)
        }
        return update
    }
    private func wrap(_ result: CaptionResult) -> CaptionResult {
        let adjusted = result.lines.map { RecognitionLine(id: "\(epoch)-" + $0.id, text: $0.text, start: offset + $0.start, end: offset + $0.end, complete: $0.complete, speaker: $0.speaker) }
        if incremental {
            for line in adjusted {
                coveredEnd = max(coveredEnd, line.end)
                if !line.complete { livePartial = line }
                else if livePartial?.id == line.id { livePartial = nil }
            }
            return CaptionResult(text: "", decodeSeconds: result.decodeSeconds, lines: adjusted)
        }
        epochLines = adjusted
        let lines = history + epochLines
        return CaptionResult(text: lines.isEmpty ? result.text : lines.map(\.text).joined(separator: "\n"), decodeSeconds: result.decodeSeconds, lines: lines)
    }
    func skip(to seconds: Double) async throws -> CaptionResult {
        if incremental {
            var lines: [RecognitionLine] = []
            if let buffered { lines = wrap(try await buffered.accept([], final: true, incremental: true)).lines }
            if let partial = livePartial {
                lines.append(RecognitionLine(id: partial.id, text: partial.text, start: partial.start, end: partial.end, complete: true, speaker: partial.speaker))
            }
            if seconds > coveredEnd {
                lines.append(RecognitionLine(id: "catchup-\(epoch)", text: "…", start: coveredEnd, end: seconds, complete: true))
            }
            try await restartStream(at: seconds)
            return CaptionResult(text: "", decodeSeconds: 0, lines: lines)
        }
        if let buffered { _ = wrap(try await buffered.accept([], final: true)) }
        history += epochLines.map { RecognitionLine(id: $0.id, text: $0.text, start: $0.start, end: $0.end, complete: true, speaker: $0.speaker) }
        let coveredEnd = epochLines.map(\.end).max() ?? offset
        if seconds > coveredEnd {
            history.append(RecognitionLine(id: "catchup-\(epoch)", text: "…", start: coveredEnd, end: seconds, complete: true))
        }
        try await restartStream(at: seconds)
        return CaptionResult(text: history.map(\.text).joined(separator: "\n"), decodeSeconds: 0, lines: history)
    }
    private func restartStream(at seconds: Double) async throws {
        epoch += 1; offset = seconds; acceptedEnd = seconds; epochLines = []
        coveredEnd = seconds; livePartial = nil
        if let moonshine { try await moonshine.resetStream() }
        else if let sherpa { try await sherpa.start(model: model) }
        else if let eou { try await eou.resetStream() }
        else if let unified { await unified.reset() }
        else if let recurrent { await recurrent.reset() }
        else if let buffered { await buffered.reset() }
        else { try await apple.start(incremental: incremental) }
    }
    /// Finish and restart bounded file windows while retaining native model allocations.
    func beginFileWindow(at seconds: Double) async throws {
        history = []; epochLines = []; epoch = 0; offset = seconds; acceptedEnd = seconds
        if let moonshine { try await moonshine.resetStream() }
        else if let sherpa { try await sherpa.start(model: model) }
        else if let eou { try await eou.resetStream() }
        else if let unified { await unified.reset() }
        else if let recurrent { await recurrent.reset() }
        else if let buffered { await buffered.reset() }
        else { try await apple.start() }
    }
    func poll() async throws -> CaptionResult? {
        if model == .apple { return wrap(try await apple.currentResult()) }
        return nil
    }
    func cancel() async {
        sherpa = nil; moonshine = nil; eou = nil; recurrent = nil; unified = nil; buffered = nil
        history = []; epochLines = []; livePartial = nil
        await apple.cancel()
    }
}

private actor BufferedCaptionRecognizer {
    private let model: CaptionModel
    private let decoder = OfflineRecognizer()
    private let sampleRate = 16_000
    private var pending: [Float] = []
    private var lines: [RecognitionLine] = []
    private var turnFrames = 0
    private var quietFrames = 0
    private var partial = ""
    private var measuredFrames = 0
    private var measuredTime = 0.0
    private var decodedSamples = 0

    init(model: CaptionModel) { self.model = model }

    func prepare() async throws { try await decoder.prepareBuffered(model: model) }

    func accept(_ samples: [Float], final: Bool, incremental: Bool = false) async throws -> CaptionResult {
        let started = Date()
        if model.isLive {
            return try await stream(samples, final: final, incremental: incremental)
        }
        let window = sampleRate * 6
        var updates: [RecognitionLine] = []
        pending.append(contentsOf: samples)
        while pending.count >= window || (final && !pending.isEmpty) {
            let count = pending.count >= window ? windowEnd(near: window) : pending.count
            let text = try await decoder.decodeBuffered(Array(pending.prefix(count)), model: model)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                updates.append(RecognitionLine(id: "batch-\(decodedSamples)", text: text,
                                             start: Double(decodedSamples) / Double(sampleRate),
                                             end: Double(decodedSamples + count) / Double(sampleRate), complete: true))
            }
            decodedSamples += count
            pending.removeFirst(count)
        }
        if !incremental { lines.append(contentsOf: updates); updates = lines }
        return CaptionResult(text: incremental ? "" : updates.map(\.text).joined(separator: "\n"), decodeSeconds: Date().timeIntervalSince(started), lines: updates)
    }

    // CrispASR maintains the acoustic cache and revises the current turn.
    // Limit context on continuous speech and finalize at pauses when possible.
    private func stream(_ samples: [Float], final: Bool, incremental: Bool) async throws -> CaptionResult {
        let began = ProcessInfo.processInfo.systemUptime
        pending.append(contentsOf: samples)
        let step = model == .qwenLarge ? 32000 : 7680
        var updates: [RecognitionLine] = []
        while pending.count >= step || (final && (!pending.isEmpty || turnFrames > 0)) {
            let count = min(step, pending.count)
            let chunk = Array(pending.prefix(count))
            if turnFrames == 0 && !GGUFSpeechRecognizer.audible(chunk) {
                pending.removeFirst(count)
                decodedSamples += count
                await CaptureHealth.windowEvent?(.silence(frames: count))
                continue
            }
            let energy = chunk.reduce(Float.zero) { $0 + $1 * $1 }
            quietFrames = energy < Float(count) * 0.00001 ? quietFrames + count : 0
            turnFrames += count
            let end = (final && count == pending.count) || turnFrames >= 24 * sampleRate ||
                (turnFrames >= 3 * sampleRate && quietFrames >= 12000)
            await CaptureHealth.windowEvent?(.started)
            let start = ProcessInfo.processInfo.systemUptime
            let text = try await decoder.streamGGUF(chunk, final: end)
            try Task.checkCancellation()
            measuredTime += ProcessInfo.processInfo.systemUptime - start
            measuredFrames += count
            pending.removeFirst(count)
            if text != partial || end {
                if !text.isEmpty { partial = text }
                await CaptureHealth.windowEvent?(.finished(frames: measuredFrames, seconds: measuredTime))
                measuredFrames = 0
                measuredTime = 0
                if !partial.isEmpty {
                    let line = RecognitionLine(id: "turn-\(decodedSamples)", text: partial,
                        start: Double(decodedSamples) / 16000, end: Double(decodedSamples + turnFrames) / 16000, complete: end)
                    if !incremental && lines.last?.id == line.id { lines.removeLast() }
                    if !incremental { lines.append(line) }
                    updates.append(line)
                }
            } else { await CaptureHealth.windowEvent?(.waiting) }
            if end {
                decodedSamples += turnFrames
                turnFrames = 0
                quietFrames = 0
                partial = ""
            }
        }
        return CaptionResult(text: incremental ? "" : lines.map(\.text).joined(separator: "\n"),
                             decodeSeconds: ProcessInfo.processInfo.systemUptime - began,
                             lines: incremental ? updates : lines)
    }

    private func windowEnd(near limit: Int) -> Int {
        // Prefer ending at a quiet 100ms interval within the final second.
        let step = sampleRate / 10
        var quietest = (end: limit, energy: Float.infinity)
        var peak: Float = 0
        for end in stride(from: limit, through: limit - sampleRate, by: -step) {
            let energy = pending[(end - step)..<end].reduce(Float(0)) { $0 + $1 * $1 } / Float(step)
            if energy < 0.00001 { return end }
            if energy < quietest.energy { quietest = (end, energy) }
            peak = max(peak, energy)
        }
        // Ultra can repeat a word split by the hard cutoff. On noisy audio,
        // prefer a 100 ms dip at least 15 dB below the loudest nearby interval.
        if model == .parakeetUltra && quietest.energy * 32 < peak { return quietest.end }
        return limit
    }

    func reset() async {
        if turnFrames > 0 { await decoder.discardSpeechStream() }
        pending.removeAll(keepingCapacity: true)
        lines.removeAll(keepingCapacity: true)
        decodedSamples = 0
        turnFrames = 0
        quietFrames = 0
        measuredFrames = 0
        measuredTime = 0
        partial = ""
    }
}

private actor AppleCaptionEngine {
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var failure: String?
    private var completedLines: [RecognitionLine] = []
    private var segment = 0
    private var incremental = false
    private var acceptedFrames = 0
    private var segmentStart = 0
    private var currentWords = ""
    private var finished = false
    private var stopping = false
    private var generation = UUID()

    func start(incremental: Bool = false) throws {
        cancel()
        guard let recognizer, recognizer.isAvailable else { throw CaptionError.message("Apple Speech is unavailable. Try Zipformer in Settings.") }
        guard recognizer.supportsOnDeviceRecognition else {
            throw CaptionError.message("Apple's on-device English recognition isn't available here. Choose another offline model in Settings.")
        }
        self.incremental = incremental
        failure = nil; stopping = false
        segment = 0; acceptedFrames = 0; segmentStart = 0
        beginRequest()
    }
    private func beginRequest() {
        generation = UUID()
        let token = generation
        finished = false
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = true
        request.taskHint = .dictation
        self.request = request
        task = recognizer?.recognitionTask(with: request) { [weak self] result, error in
            let words = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            let message = error?.localizedDescription
            Task { await self?.update(words: words, final: final, message: message, token: token) }
        }
    }
    private func update(words: String?, final: Bool, message: String?, token: UUID) {
        guard generation == token else { return }
        if let words { currentWords = words }
        if let message, !stopping { failure = "Apple Speech stopped: \(message). Your text will be saved."; finished = true }
        else if final {
            finished = true
            if !stopping {
                completedLines.append(RecognitionLine(id: "apple-\(segment)", text: currentWords, start: Double(segmentStart) / 16000, end: Double(acceptedFrames) / 16000, complete: true))
                segment += 1
                segmentStart = acceptedFrames; currentWords = ""
                request?.endAudio(); task = nil
                beginRequest()
            }
        }
    }
    func currentResult(final: Bool = false) throws -> CaptionResult {
        if let failure { throw CaptionError.message(failure) }
        var lines = completedLines
        if incremental { completedLines = [] }
        if !currentWords.isEmpty {
            lines.append(RecognitionLine(id: "apple-\(segment)", text: currentWords, start: Double(segmentStart) / 16000, end: Double(acceptedFrames) / 16000, complete: final))
        }
        return CaptionResult(text: incremental ? "" : lines.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n"), decodeSeconds: 0, lines: lines)
    }
    func accept(_ samples: [Float], final: Bool) async throws -> CaptionResult {
        if let failure { throw CaptionError.message(failure) }
        let start = Date()
        acceptedFrames += samples.count
        if !samples.isEmpty {
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
                  let data = buffer.floatChannelData?[0] else { throw CaptionError.message("Couldn't prepare audio for Apple Speech.") }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { data.update(from: $0.baseAddress!, count: samples.count) }
            request?.append(buffer)
        }
        if final {
            stopping = true
            request?.endAudio()
            let deadline = Date().addingTimeInterval(2)
            while !finished && Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
            var result = try currentResult(final: true)
            result = CaptionResult(text: result.text, decodeSeconds: Date().timeIntervalSince(start), lines: result.lines)
            cancel()
            return result
        }
        let result = try currentResult()
        return CaptionResult(text: result.text, decodeSeconds: Date().timeIntervalSince(start), lines: result.lines)
    }
    func cancel() {
        generation = UUID()
        task?.cancel(); task = nil; request = nil
        completedLines = []; currentWords = ""
    }
}

/// Keep acoustic context between windows and advance the predictor only for new frames.
private actor UnifiedStream {
    private let decoder: NativeTransducer
    private let window: UnifiedWindow
    private var buffer: [Float]
    private var consumed = 0
    private var received = 0
    private var start = 0
    private var current = ""
    private var committed = [RecognitionLine]()

    init(model: CaptionModel, live: Bool) async throws {
        let geometry: UnifiedWindow = model == .parakeetUnifiedNative ? .parakeet : .nemotron
        window = geometry
        buffer = [Float](repeating: 0, count: geometry.history)
        let engine = try await NativeTransducer(model, window: geometry)
        if live && model.preparesLiveEncoder { try await engine.prepareLiveEncoder() }
        decoder = engine
    }

    func reset() async {
        if received > consumed { await CaptureHealth.windowEvent?(.silence(frames: received - consumed)) }
        decoder.reset()
        buffer = [Float](repeating: 0, count: window.history)
        consumed = 0
        received = 0
        start = 0
        current = ""
        committed = []
    }

    func accept(_ samples: [Float], final: Bool, incremental: Bool) async throws -> CaptionResult {
        let began = ProcessInfo.processInfo.systemUptime
        received += samples.count
        buffer.append(contentsOf: samples)
        var changes: [RecognitionLine] = []
        if final { buffer.append(contentsOf: repeatElement(0, count: window.padding)) }
        var head = 0
        while buffer.count - head >= window.samples && consumed < received {
            try Task.checkCancellation()
            await CaptureHealth.windowEvent?(.started)
            let started = ProcessInfo.processInfo.systemUptime
            current += try await decoder.decode(Array(buffer[head..<(head + window.samples)]))
            head += window.step
            let frames = min(window.step, received - consumed)
            consumed += frames
            await CaptureHealth.windowEvent?(.finished(frames: frames, seconds: ProcessInfo.processInfo.systemUptime - started))
            let text = current.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let done = (final && consumed == received) || (text.last.map { ".?!。！？".contains($0) } == true)
                || (consumed - start > 16000 * 12 && current.last?.isWhitespace == true)
            let line = RecognitionLine(id: "unified-\(start)", text: text, start: Double(start) / 16000,
                                       end: Double(consumed) / 16000, complete: done)
            if done {
                if !incremental { committed.append(line) }
                changes.append(line)
                start = consumed
                current = ""
            } else if buffer.count - head < window.samples {
                changes.append(line)
            }
        }
        if head > 0 { buffer.removeFirst(head) }
        let rows = incremental ? changes : committed + changes.filter { !$0.complete }
        return CaptionResult(text: rows.map(\.text).joined(separator: "\n"),
            decodeSeconds: ProcessInfo.processInfo.systemUptime - began, lines: rows)
    }
}
