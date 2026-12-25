import Foundation

enum CaptionModel: String, Codable, Sendable { case whisper, fastConformer }
enum CaptionError: Error { case message(String) }
struct FileTranscription {
    let text: String
    let cues: [TranscriptCue]
    let duration: Double
}

@main
enum FileCheckpointTests {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let journal = root.appendingPathComponent("checkpoint.json")
        let legacy = root.appendingPathComponent("legacy.json")
        let empty = FileTranscriptionCheckpoint(model: .whisper, nextSample: 0, totalSamples: 64_000, cues: [])
        let timedWord = TranscriptWord(start: 0.25, end: 0.75, text: "Hello", confidence: 0.95)
        let first = TranscriptCue(start: 0.25, end: 0.75, text: "Hello", words: [timedWord])
        let last = TranscriptCue(start: 2, end: 3, text: "Good morning", speaker: 1)

        let files = FileManager.default
        try files.createDirectory(at: journal, withIntermediateDirectories: true)
        let emptyPosition = try FileCheckpointStore.position(journal, model: .whisper)
        precondition(emptyPosition == nil)

        let revised = root.appendingPathComponent("revised.json")
        var versioned = empty
        versioned.inputRevision = "audio-1-model-1"
        var versionedPass = FileTranscriptionProgress(versioned)
        try versionedPass.commit([first], through: 16_000, writer: FileCheckpointStore.Writer(revised, resume: versioned, segmented: true))
        let restored = try FileCheckpointStore.load(revised, model: .whisper)!
        try restored.validate(revision: "audio-1-model-1")
        for change in ["audio-2-model-1", "audio-1-model-2"] {
            do {
                try restored.validate(revision: change)
                preconditionFailure("Checkpoint reused after input changed")
            } catch is CaptionError {}
        }
        try empty.validate(revision: "legacy")
        let index = revised.appendingPathComponent("index.json")
        let firstHead = try Data(contentsOf: index)
        let secondPart = revised.appendingPathComponent("part-2.json")
        let versionedWriter = try FileCheckpointStore.Writer(revised, resume: restored, segmented: true)
        try versionedPass.commit([last], through: 64_000, writer: versionedWriter)
        let lastHead = try Data(contentsOf: index)
        // Recreate a process exit after writing the segment, before publishing the index.
        try firstHead.write(to: index, options: .atomic)
        let prefix = try FileCheckpointStore.load(revised, model: .whisper)!
        precondition(prefix.nextSample == 16_000 && prefix.cues == [first])
        try lastHead.write(to: index, options: .atomic)
        try Data("{".utf8).write(to: secondPart)
        let partial = try FileCheckpointStore.load(revised, model: .whisper)!
        let partialPosition = try FileCheckpointStore.position(revised, model: .whisper)!
        precondition(partialPosition.nextSample == 16_000 && partial.cues == [first])
        let retryWriter = try FileCheckpointStore.Writer(revised, resume: partial, segmented: true)
        var retry = FileTranscriptionProgress(partial)
        try retry.commit([last], through: 64_000, writer: retryWriter)
        let recovered = try FileCheckpointStore.load(revised, model: .whisper)!
        precondition(recovered.cues == [first, last] && recovered.nextSample == 64_000 && recovered.committedWindows == 2)
        try files.removeItem(at: secondPart)
        let missing = try FileCheckpointStore.load(revised, model: .whisper)!
        precondition(missing.nextSample == 16_000 && missing.cues == [first])
        try files.removeItem(at: revised.appendingPathComponent("part-1.json"))
        do {
            _ = try FileCheckpointStore.load(revised, model: .whisper)
            preconditionFailure("An interior gap cannot be recovered by dropping the tail")
        } catch {}
        print("PASS: versioned index, unpublished tail, missing or truncated last segment, retry, interior gap")

        let journalWriter = try FileCheckpointStore.Writer(journal, resume: empty, segmented: true)
        var progress = FileTranscriptionProgress(empty)
        try progress.commit([first], through: 16_000, language: "en", writer: journalWriter)
        let firstWindow = journal.appendingPathComponent("16000.json")
        let originalWindow = try Data(contentsOf: firstWindow)
        try Data("{ incomplete write".utf8).write(to: journal.appendingPathComponent(".interrupted-write"))
        let initialRecovery = try FileCheckpointStore.load(journal, model: .whisper)!
        precondition(initialRecovery.cues == [first] && initialRecovery.nextSample == 16_000)
        precondition(initialRecovery.detectedLanguage == "en")

        let resumedWriter = try FileCheckpointStore.Writer(journal, resume: initialRecovery, segmented: true)
        var resumed = FileTranscriptionProgress(initialRecovery)
        try resumed.commit([], through: 32_000, writer: resumedWriter)
        try resumed.commit([last], through: 64_000, writer: resumedWriter)
        let recovery = try FileCheckpointStore.load(journal, model: .whisper)!
        let position = try FileCheckpointStore.position(journal, model: .whisper)!
        precondition(recovery.nextSample == 64_000 && position.fraction == 1)
        precondition(recovery.cues == [first, last] && recovery.detectedLanguage == "en")
        precondition(recovery.text == resumed.result(duration: 4).text)
        let currentWindow = try Data(contentsOf: firstWindow)
        precondition(originalWindow == currentWindow)
        let foreignModel = try FileCheckpointStore.load(journal, model: .fastConformer)
        precondition(foreignModel == nil)

        // A write failure cannot advance in-memory state or discard a retryable window.
        let blocked = root.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        let failing = try FileCheckpointStore.Writer(blocked.appendingPathComponent("job"), resume: initialRecovery, segmented: true)
        var interrupted = FileTranscriptionProgress(initialRecovery)
        do {
            try interrupted.commit([last], through: 64_000, language: "fr", writer: failing)
            preconditionFailure("Saving inside a regular file should fail")
        } catch {
            precondition(interrupted.state.nextSample == 16_000 && interrupted.state.cues == [first])
            precondition(interrupted.text == "Hello" && interrupted.state.detectedLanguage == "en")
        }
        do {
            _ = try FileCheckpointStore.Writer(journal, resume: empty, segmented: true)
            preconditionFailure("A fresh pass erased existing windows")
        } catch is CaptionError {}
        let stillComplete = try FileCheckpointStore.load(journal, model: .whisper)
        precondition(stillComplete?.nextSample == 64_000)

        try files.removeItem(at: journal.appendingPathComponent("32000.json"))
        do {
            _ = try FileCheckpointStore.load(journal, model: .whisper)
            preconditionFailure("Recovery accepted a gap in committed audio")
        } catch is CaptionError {}

        let legacyJSON = """
        {"model":"whisper","nextSample":16000,"totalSamples":64000,"cues":[{"start":0,"end":1,"text":"Hello"}]}
        """
        try Data(legacyJSON.utf8).write(to: legacy)
        let legacyRecovery = try FileCheckpointStore.load(legacy, model: .whisper)!
        precondition(legacyRecovery.detectedLanguage == nil && legacyRecovery.text == "Hello")
        let legacyWriter = try FileCheckpointStore.Writer(legacy, resume: legacyRecovery, segmented: true)
        var legacyProgress = FileTranscriptionProgress(legacyRecovery)
        try legacyProgress.commit([last], through: 64_000, writer: legacyWriter)
        let legacyResult = try FileCheckpointStore.load(legacy, model: .whisper)!
        precondition(legacyResult.cues == legacyRecovery.cues + [last] && legacyResult.nextSample == 64_000)
        print("PASS: atomic checkpoint windows, interrupted writes, silence, timing, recovery continuity, model isolation, and legacy checkpoints")
    }
}
