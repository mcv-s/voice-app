#if DEBUG
import Foundation
import Darwin
import AVFoundation

private actor FirstOutput {
    private(set) var time: Double?
    func receive(_ delta: PreviewDelta) {
        guard time == nil else { return }
        switch delta {
        case .draft(let s) where !s.isEmpty: break
        case .commit(let lines) where !lines.isEmpty: break
        default: return
        }
        time = ProcessInfo.processInfo.systemUptime
    }
}

enum SpeechBenchmark {
    private static func wordError(_ text: String, repeats: Int) -> Double {
        let phrase = "and so my fellow americans ask not what your country can do for you ask what you can do for your country"
        let reference = Array(repeating: phrase, count: repeats).joined(separator: " ").split(separator: " ")
        let words = text.lowercased().split { !$0.isLetter }
        var row = Array(0...reference.count)
        for (i, word) in words.enumerated() {
            var next = [i + 1]
            for (j, target) in reference.enumerated() {
                next.append(min(row[j] + (word == target ? 0 : 1), row[j + 1] + 1, next[j] + 1))
            }
            row = next
        }
        return Double(row.last!) / Double(reference.count)
    }

    // Run in the isolated QA app, with the same task-local signal as a live recording.
    // The watchdog must be independent of the actor blocked inside Core ML.
    private static func testLiveLoad(_ model: CaptionModel, clip: URL, attempt: Int) async throws -> [String: Any] {
        let trial = attempt == 1 ? "live_cold" : "live_start_\(attempt)"
        let label = "\(model.rawValue) \(trial)"
        let process = ProcessInfo.processInfo
        let file = try AVAudioFile(forReading: clip)
        guard file.processingFormat.sampleRate == 16_000,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1_600) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let watchdog = DispatchWorkItem {
            FileHandle.standardError.write(Data("Timed out after 60 seconds in \(label)\n".utf8))
            Darwin._exit(124)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: watchdog)
        defer { watchdog.cancel() }
        let engine = CaptionEngine()
        let start = process.systemUptime
        print(label, "loading live encoder")
        fflush(stdout)
        if attempt == 1 { await NativeTransducer.prepareSelection(model) }
        return try await CaptureHealth.$windowEvent.withValue({ _ in }) {
            try await engine.start(model: model, incremental: true)
            let startup = process.systemUptime - start
            print(label, "ready after", startup, "s")
            fflush(stdout)
            var lines = [RecognitionLine]()
            var firstText: Double?
            var firstAudio: Double?
            while file.framePosition < file.length {
                let pcm = try FileTranscriber.read(file, into: buffer, count: min(1_600, file.length - file.framePosition))
                let batch = try await engine.accept(pcm)
                lines += batch.lines.filter(\.complete)
                if firstText == nil, batch.lines.contains(where: { $0.text.contains(where: \.isLetter) }) {
                    firstText = process.systemUptime - start
                    firstAudio = Double(file.framePosition) / file.processingFormat.sampleRate
                    print(label, "first live caption", batch.lines.map(\.text).joined(separator: " "))
                    fflush(stdout)
                }
            }
            let tail = try await engine.accept([], final: true)
            lines += tail.lines.filter(\.complete)
            await engine.cancel()
            let error = wordError(lines.map(\.text).joined(separator: " "), repeats: 1)
            let ok = (firstAudio ?? .infinity) <= (model.isLive ? 3.0 : 6.1) && (firstText ?? .infinity) < 30 && error < 0.35
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return ["model": model.rawValue, "trial": trial, "startup": startup,
                    "process_peak_bytes": usage.ru_maxrss,
                    "audio_seconds_per_second": Double(file.length) / 16000 / max(0.000001, process.systemUptime - start - startup),
                    "first_text": firstText ?? -1, "audio_at_first_text": firstAudio ?? -1,
                    "elapsed": process.systemUptime - start, "word_error_rate": error, "pass": ok]
        }
    }

    static func run() async {
        let root = AppStoragePaths.directory
        let process = ProcessInfo.processInfo
        guard Bundle.main.bundleIdentifier == "com.iscribr.macqa",
              process.environment["ISCRIBR_QA_DIRECTORY"] != nil else { exit(2) }
        var records = [[String: Any]]()
        var passed = true
        do {
            let hardware = await HardwareMonitor.snapshot()
            print("Core ML provider linked", RuntimeSelection.coreMLProvider, "Neural Engine", hardware.neural, "Metal", hardware.metal)
            for id in (process.environment["QA_MODELS"] ?? "zipformerKroko").split(separator: " ") {
                guard let model = CaptionModel(rawValue: String(id)), ModelCatalog.installed(model) else {
                    throw CaptionError.message("Missing benchmark weights for \(id)")
                }
                let parakeet = model == .parakeetUnifiedNative || model == .parakeetUnifiedLive
                if model.usesSeparateEncoder || parakeet {
                    for attempt in 1...4 {
                        let record = try await testLiveLoad(model, clip: root.appendingPathComponent("clip-1.wav"), attempt: attempt)
                        records.append(record)
                        if record["pass"] as? Bool != true { passed = false }
                    }
                    if parakeet {
                        let start = process.systemUptime
                        let result = try await FileTranscriber().transcribe(root.appendingPathComponent("clip-1.wav"), model: model) { _, _ in }
                        let error = wordError(result.text, repeats: 1)
                        let ok = !result.cues.isEmpty && error < 0.35
                        records.append(["model": model.rawValue, "trial": "upload", "word_error_rate": error,
                                        "elapsed": process.systemUptime - start, "pass": ok])
                        passed = passed && ok
                    }
                    continue
                }
                if model.spec?.family == "unifiedCoreML" || model.spec?.family == "cachedRNNT" {
                    let file = try AVAudioFile(forReading: root.appendingPathComponent("clip-1.wav"))
                    let engine = CaptionEngine()
                    let streaming = model.spec?.family == "cachedRNNT"
                    let started = process.systemUptime
                    try await engine.start(model: model, incremental: streaming)
                    let startup = process.systemUptime - started
                    var inputSeconds: Double?
                    var finalized: [RecognitionLine] = []
                    var firstPartial: Double?
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) else {
                        throw CaptionError.message("Failed to allocate streaming benchmark audio.")
                    }
                    while file.framePosition < file.length {
                        let samples = try FileTranscriber.read(file, into: buffer, count: min(4096, file.length - file.framePosition))
                        let batch = try await engine.accept(samples)
                        if firstPartial == nil && !batch.lines.isEmpty {
                            firstPartial = process.systemUptime - started
                            inputSeconds = Double(file.framePosition) / file.processingFormat.sampleRate
                        }
                        if streaming { finalized.append(contentsOf: batch.lines.filter(\.complete)) }
                    }
                    let live = try await engine.accept([], final: true)
                    finalized += live.lines
                    let error = wordError(finalized.map(\.text).joined(separator: " "), repeats: 1)
                    let ok = error < 0.35 && !finalized.isEmpty && (!streaming || firstPartial != nil)
                    records.append(["model": String(id), "trial": "stream", "startup": startup,
                                    "first_text": firstPartial ?? -1, "audio_at_first_text": inputSeconds ?? -1,
                                    "time_after_startup": firstPartial.map { $0 - startup } ?? -1, "elapsed": process.systemUptime - started, "word_error_rate": error, "pass": ok])
                    passed = passed && ok
                    if streaming && ModelCatalog.installed(.graniteTurbo) {
                        // Keep the live model resident while checking the actual corrected phrase windows.
                        var timeline = CaptionTimeline()
                        _ = timeline.update(finalized, sentenceCase: false)
                        let correction = ProgressiveRecognizer(model: .graniteTurbo)
                        var attempted = 0
                        let begin = process.systemUptime
                        for block in timeline.blocks where block.complete && block.end - block.start >= 0.35 {
                            let a = Int64((block.start * 16000).rounded())
                            let b = Int64((block.end * 16000).rounded())
                            guard a >= 0, b <= file.length, b > a else { throw CocoaError(.fileReadCorruptFile) }
                            file.framePosition = a
                            let pcm = try FileTranscriber.read(file, into: buffer, count: b - a)
                            let cues = try await correction.decode(pcm, block: block)
                            if cues.contains(where: { !$0.text.isEmpty }) { attempted += 1 }
                            _ = timeline.refine(block, with: cues)
                        }
                        let wer = wordError(timeline.text, repeats: 1)
                        let accepted = timeline.blocks.filter { $0.firstPass != nil }.count
                        let good = attempted > 0 && wer < 0.35
                        records.append(["model": String(id), "trial": "granite_second_pass", "phrases": attempted,
                                        "changed": accepted, "elapsed": process.systemUptime - begin,
                                        "word_error_rate": wer, "pass": good])
                        passed = passed && good
                        await correction.release()
                    }
                    await engine.cancel()
                }
                let worker = FileTranscriber(reusesModels: true)
                var baseline: FileTranscription?
                var shortText = ""
                for (trial, copies) in [1, 1, 5, 5].enumerated() {
                    let source = root.appendingPathComponent("clip-\(copies).wav")
                    let checkpoint = root.appendingPathComponent("\(id)-\(trial).checkpoint")
                    let first = FirstOutput()
                    let start = process.systemUptime
                    let result = try await RuntimeSelection.$serialAudio.withValue(trial == 2) {
                        try await worker.transcribe(source, model: model, checkpointURL: checkpoint) {
                            _, delta in await first.receive(delta)
                        }
                    }
                    let elapsed = process.systemUptime - start
                    var usage = rusage()
                    getrusage(RUSAGE_SELF, &usage)
                    let retry = try await FileTranscriber().transcribe(source, model: model, checkpointURL: checkpoint) { _, _ in }
                    let recovered = result.cues == retry.cues && result.text == retry.text
                    let wer = wordError(result.text, repeats: copies)
                    let valid = result.cues.allSatisfy { $0.start >= 0 && $0.end > $0.start && $0.end <= result.duration + 0.01 }
                    let latency = await first.time.map { $0 - start }
                    if trial == 0 { shortText = result.text }
                    if trial == 2 { baseline = result }
                    let parity = baseline.map { wordError($0.text, repeats: copies) >= wer } ?? true
                    let ok = recovered && valid && latency != nil && wer < 0.35 && parity
                    let record: [String: Any] = [
                        "model": String(id), "trial": ["cold","repeat","serial_gaps","gaps"][trial], "pass": ok,
                        "duration": result.duration, "elapsed": elapsed, "first_text": latency ?? -1,
                        "audio_seconds_per_second": result.duration / max(elapsed, 0.000001),
                        "process_peak_bytes": usage.ru_maxrss, "word_error_rate": wer,
                        "no_accuracy_loss": parity, "cue_offsets_valid": valid, "recovered": recovered, "thermal": process.thermalState.rawValue
                    ]
                    records.append(record)
                    passed = passed && ok
                    if trial == 1, model == .zipformerKroko,
                       let candidate = await InferenceCoordinator.shared.options(model, on: hardware).first(where: { $0.device == .coreMLProvider }) {
                        let probe = FileTranscriber(reusesModels: true)
                        let clock = process.systemUptime
                        do {
                            let accelerated = try await RuntimeSelection.$calibration.withValue(candidate) {
                                try await probe.transcribe(source, model: model) { _, _ in }
                            }
                            let matches = accelerated.text == result.text
                            records.append(["model": String(id), "trial": "ort_coreml_request", "elapsed": process.systemUptime - clock,
                                            "equivalent": matches, "word_error_rate": wordError(accelerated.text, repeats: 1)])
                        } catch {
                            records.append(["model": String(id), "trial": "ort_coreml_request", "rejected": true])
                        }
                    }
                }
                await worker.releaseModel()
                let plans = await InferenceCoordinator.shared.options(model, on: hardware)
                let forceFailure = model == .whisperTiny && plans.first?.useGPU == true
                if model.usesCoreMLTransducer || model.spec?.family == "cachedRNNT" || forceFailure {
                    let route = forceFailure ? "metal_failure_retry" : "cpu_only"
                    let source = root.appendingPathComponent("clip-1.wav")
                    let checkpoint = root.appendingPathComponent("\(id)-fallback.checkpoint")
                    let start = process.systemUptime
                    let candidate = forceFailure ? nil : plans.first(where: { $0.device == .cpu })
                    let result = try await FileTranscriber.$simulateGPUFailure.withValue(forceFailure) {
                        try await RuntimeSelection.$calibration.withValue(candidate) {
                            try await FileTranscriber().transcribe(source, model: model, checkpointURL: checkpoint) { _, _ in }
                        }
                    }
                    let wer = wordError(result.text, repeats: 1)
                    let ok = wer <= wordError(shortText, repeats: 1) && !result.cues.isEmpty
                    records.append(["model": String(id), "trial": route, "word_error_rate": wer,
                                    "elapsed": process.systemUptime - start, "equivalent": result.text == shortText, "pass": ok])
                    passed = passed && ok
                }
                if model == .nemotron35 {
                    // The second repetition starts after 11 s of speech and 12 s
                    // of silence. An off-by-one window or a whole-file pass fails.
                    let before = TranscriptCue(start: 0, end: 11, text: "Keep before", speaker: 1)
                    let after = TranscriptCue(start: 46, end: 57, text: "Keep after", speaker: 2)
                    let damaged = Transcript(text: "Keep before\n…\nKeep after", cues: [
                        before, TranscriptCue(start: 23, end: 34, text: "…", gapLine: 1), after
                    ], duration: 115)
                    let start = process.systemUptime
                    guard let result = try await GapDecoder.recover(damaged, at: root.appendingPathComponent("clip-5.wav"),
                                                                    using: model, progress: { _ in }),
                          result.cues.count == 3 else { throw CocoaError(.fileReadCorruptFile) }
                    let gap = result.cues[1]
                    let error = wordError(gap.text, repeats: 1)
                    let ok = result.cues[0] == before && result.cues[2] == after && gap.start == 23 && gap.end == 34 &&
                        gap.gapLine == nil && error < 0.35 && result.text == "Keep before\n" + gap.text + "\nKeep after"
                    records.append(["model": String(id), "trial": "saved_gap_recovery", "elapsed": process.systemUptime - start,
                                    "word_error_rate": error, "pass": ok])
                    passed = passed && ok
                }
            }
        } catch {
            print("Speech benchmark failed", error)
            passed = false
        }
        let report: [String: Any] = ["os": process.operatingSystemVersionString,
            "cores": process.activeProcessorCount, "memory": process.physicalMemory,
            "commit": process.environment["GITHUB_SHA"] ?? "local", "results": records]
        do {
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                .write(to: root.appendingPathComponent("metrics.json"), options: .atomic)
        } catch { exit(2) }
        exit(passed && !records.isEmpty ? 0 : 1)
    }
}
#endif
