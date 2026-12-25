import AVFoundation
import Foundation

@MainActor
extension MacStore {
    func runSubtitleQualityTestIfRequested() async {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("--subtitle-quality-test"), Bundle.main.bundleIdentifier == "com.iscribr.macqa" else { return }
        let root = AppStoragePaths.directory
        var report: [String: Any] = [:]
        do {
            let source = root.appendingPathComponent("word-boundaries.wav")
            let expected = try JSONDecoder().decode([TranscriptWord].self, from: Data(contentsOf: root.appendingPathComponent("word-boundaries-reference.json")))
            let result = try await FileTranscriber().transcribe(source, model: .whisperSmall) { _, _ in }
            let actual = result.cues.flatMap { $0.words ?? [] }
            func normalized(_ word: String) -> String { word.lowercased().filter { $0.isLetter || $0.isNumber } }
            report["all_reference_words_recognized"] = actual.map { normalized($0.text) } == expected.map { normalized($0.text) }
            if actual.count == expected.count {
                let errors = zip(actual, expected).flatMap { [abs($0.start - $1.start), abs($0.end - $1.end)] }
                report["maximum_word_boundary_error_seconds"] = errors.max() ?? 0
                report["mean_word_boundary_error_seconds"] = errors.reduce(0, +) / Double(errors.count)
                report["all_known_boundaries_within_100ms"] = errors.allSatisfy { $0 <= 0.1 }
            }
            report["all_captions_have_audio_word_timing"] = !result.cues.isEmpty && result.cues.allSatisfy { $0.words?.isEmpty == false }
            let transcript = Transcript(text: result.text, cues: result.cues, duration: result.duration)
            try TranscriptExports.data(transcript, format: .json).write(to: root.appendingPathComponent("aligned-result.json"))
            try TranscriptExports.data(transcript, format: .srt).write(to: root.appendingPathComponent("aligned-result.srt"))
            let asset = AVURLAsset(url: source)
            let composition = AVMutableComposition()
            if let track = try await asset.loadTracks(withMediaType: .audio).first,
               let output = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                let assetDuration = try await asset.load(.duration)
                try output.insertTimeRange(CMTimeRange(start: .zero, duration: assetDuration), of: track, at: CMTime(seconds: 2, preferredTimescale: 16000))
                guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else { throw CaptionError.message("Couldn't export the delayed-audio fixture") }
                let delayed = root.appendingPathComponent("Delayed audio.mov")
                exporter.outputURL = delayed; exporter.outputFileType = .mov
                await withCheckedContinuation { continuation in exporter.exportAsynchronously { continuation.resume() } }
                guard exporter.status == .completed else { throw exporter.error ?? CaptionError.message("Delayed-audio fixture failed") }
                let delayedResult = try await FileTranscriber().transcribe(delayed, model: .whisperSmall) { _, _ in }
                let first = delayedResult.cues.first?.words?.first?.start ?? -100
                report["media_audio_offset_preserved"] = abs(first - (expected[0].start + 2)) < 0.1
                report["delayed_audio_first_word_seconds"] = first
            }
            let long = root.appendingPathComponent("Boundary context check.caf")
            let reader = try AVAudioFile(forReading: root.appendingPathComponent("streaming-fixture.wav"))
            do {
                let writer = try AVAudioFile(forWriting: long, settings: reader.processingFormat.settings)
                for _ in 0..<3 {
                    reader.framePosition = 0
                    let buffer = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: AVAudioFrameCount(reader.length))!
                    try reader.read(into: buffer); try writer.write(from: buffer)
                }
            }
            let joined = try await FileTranscriber().transcribe(long, model: .whisperSmall) { _, _ in }
            let referenceText = "Good morning everyone The community garden meeting starts at 10 on Saturday Please bring a notebook and your ideas We will choose flowers for the front entrance and make a plan for watering them"
            let reference = Array(repeating: referenceText, count: 3).joined(separator: " ").split(whereSeparator: \.isWhitespace).map { normalized(String($0)) }
            let recognized = joined.text.split(whereSeparator: \.isWhitespace).map { normalized(String($0)) }
            var previous = Array(0...recognized.count)
            for (index, word) in reference.enumerated() {
                var row = [index + 1]
                for (other, candidate) in recognized.enumerated() { row.append(min(row.last! + 1, previous[other + 1] + 1, previous[other] + (word == candidate ? 0 : 1))) }
                previous = row
            }
            report["chunk_boundary_word_error_rate"] = Double(previous.last ?? 0) / Double(reference.count)
            report["overlap_captions"] = zip(joined.cues, joined.cues.dropFirst()).filter { $0.end > $1.start }.count
            report["max_line_characters"] = joined.cues.flatMap { $0.text.split(separator: "\n").map(\.count) }.max() ?? 0
            try JSONEncoder().encode(joined.cues).write(to: root.appendingPathComponent("chunk-boundary-cues.json"))
        } catch { report["error"] = error.localizedDescription }
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: root.appendingPathComponent("subtitle-quality-result.json"), options: .atomic) }
        #endif
    }

    func runMacSmokeTestIfRequested() async {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("--mac-smoke-test"), Bundle.main.bundleIdentifier == "com.iscribr.macqa" else { return }
        var report: [String: Any] = [:]
        let root = AppStoragePaths.directory
        if ProcessInfo.processInfo.arguments.contains("--moonshine-parity"),
           ProcessInfo.processInfo.environment["ISCRIBR_QA_DIRECTORY"] != nil {
            do {
                let fixture = root.appendingPathComponent("streaming-fixture.wav")
                let worker = FileTranscriber(reusesModels: true)
                var outputs: [[TranscriptCue]] = []
                for _ in 0..<2 {
                    for model in [CaptionModel.moonshineTiny, .moonshineSmall, .moonshineMedium] {
                        for current in [model, .fastConformer] {
                            let pass = try await worker.transcribe(fixture, model: current) { _, _ in }
                            guard !pass.text.isEmpty, !pass.cues.isEmpty else { throw CaptionError.message("No speech in fixture") }
                            outputs.append(pass.cues)
                        }
                    }
                }
                let data = try JSONEncoder().encode(outputs)
                try data.write(to: root.appendingPathComponent("parity.json"), options: .atomic)
            } catch {
                try? error.localizedDescription.write(to: root.appendingPathComponent("failed.txt"), atomically: true, encoding: .utf8)
            }
            return
        }
        do {
            let fixture = root.appendingPathComponent("streaming-fixture.wav")
            for model in [CaptionModel.whisperTiny, .fastConformer, .moonshineTiny] {
                let result = try await FileTranscriber().transcribe(fixture, model: model) { _, _ in }
                report[model.id + "_native_mac_transcription"] = !result.text.isEmpty && !result.cues.isEmpty && result.duration > 5
            }
            let folder = root.appendingPathComponent("Watch Test", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: fixture, to: folder.appendingPathComponent("Existing.wav"))
            try await watcher.add(folder, processExisting: false)
            guard var rule = watcher.folders.first else { throw CaptionError.message("Watch folder wasn't added") }
            rule.model = .whisperTiny; rule.formats = [.txt, .vtt]; watcher.update(rule)
            try FileManager.default.copyItem(at: fixture, to: folder.appendingPathComponent("Meeting.wav"))
            if ProcessInfo.processInfo.arguments.contains("--fail-final-save-once") {
                let limit = Date().addingTimeInterval(90)
                while Date() < limit, !uploads.contains(where: { $0.job.status == .failed }) {
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                guard let failed = uploads.first(where: { $0.watch?.filename == "Meeting.wav" && $0.job.status == .failed }) else {
                    throw CaptionError.message("The watched save failure was not observed.")
                }
                let checkpoint = Self.directory.appendingPathComponent(failed.id.uuidString + ".checkpoint.json")
                let audio = Self.directory.appendingPathComponent(failed.id.uuidString + ".audio.caf")
                let completed = await FileCheckpointStore.complete(checkpoint, model: failed.job.model)
                let restored = MacStore()
                report["failed_save_keeps_work"] = completed && FileManager.default.fileExists(atPath: audio.path)
                    && restored.item(failed.id)?.job.status == .queued && FileManager.default.fileExists(atPath: self.source(failed).path)
                report["no_export_before_commit"] = !["Meeting.txt", "Meeting.vtt"].contains {
                    FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
                }
                issue = nil
                enqueue([failed.id])
            }
            let deadline = Date().addingTimeInterval(90)
            while Date() < deadline, !FileManager.default.fileExists(atPath: folder.appendingPathComponent("Meeting.vtt").path) { try await Task.sleep(for: .milliseconds(100)) }
            report["watch_exports_same_basename"] = FileManager.default.fileExists(atPath: folder.appendingPathComponent("Meeting.txt").path) && FileManager.default.fileExists(atPath: folder.appendingPathComponent("Meeting.vtt").path)
            report["watch_caption_export_has_timing"] = (try? String(contentsOf: folder.appendingPathComponent("Meeting.vtt")))?.contains("-->") == true
            report["existing_files_not_queued_by_default"] = !uploads.contains { $0.watch?.filename == "Existing.wav" }
            await watcher.scan(); await watcher.scan()
            report["watch_does_not_duplicate_files"] = uploads.filter { $0.watch?.filename == "Meeting.wav" }.count == 1
            let restored = MacStore()
            report["native_queue_survives_relaunch"] = restored.uploads.contains { $0.watch?.filename == "Meeting.wav" && $0.job.status == .complete }
            let reloadedWatcher = WatchFolderService(store: self)
            report["watch_configuration_survives_relaunch"] = reloadedWatcher.folders.first?.formats == [.txt, .vtt] && reloadedWatcher.folders.first?.model == .whisperTiny
            try Data("Keep this existing output".utf8).write(to: folder.appendingPathComponent("Collision.txt"))
            try FileManager.default.copyItem(at: fixture, to: folder.appendingPathComponent("Collision.wav"))
            let collisionLimit = Date().addingTimeInterval(60)
            while Date() < collisionLimit, !FileManager.default.fileExists(atPath: folder.appendingPathComponent("Collision (2).vtt").path) { try await Task.sleep(for: .milliseconds(100)) }
            report["watch_preserves_existing_outputs"] = try String(contentsOf: folder.appendingPathComponent("Collision.txt")) == "Keep this existing output" && FileManager.default.fileExists(atPath: folder.appendingPathComponent("Collision (2).txt").path)
            let source = try AVAudioFile(forReading: fixture)
            let long = root.appendingPathComponent("Cancel Check.caf")
            do {
                let writer = try AVAudioFile(forWriting: long, settings: source.processingFormat.settings)
                for _ in 0..<30 {
                    source.framePosition = 0
                    let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: AVAudioFrameCount(source.length))!
                    try source.read(into: buffer); try writer.write(from: buffer)
                }
            }
            let id = await importFiles([long], enqueue: true, model: .whisperTiny).first!
            let cancelLimit = Date().addingTimeInterval(60)
            while Date() < cancelLimit, (item(id)?.job.progress ?? 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
            await delete([id])
            report["deleted_native_job_stays_deleted"] = item(id) == nil && MacStore().item(id) == nil
            watcher.stop()
            if let first = uploads.first(where: { $0.watch?.filename == "Meeting.wav" }) { selection = [first.id] }
        } catch { report["error"] = error.localizedDescription }
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: root.appendingPathComponent("mac-smoke-result.json"), options: .atomic) }
        #endif
    }
}
