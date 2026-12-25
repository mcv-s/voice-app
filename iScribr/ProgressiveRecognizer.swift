import Foundation

/// Separate model and state for optional correction. Never share a recognizer
/// between the microphone and a second pass. Cap CPU competition at one thread.
actor ProgressiveRecognizer {
    private let model: CaptionModel
    private let workingSet: Int64
    private var offline: OfflineRecognizer?
    private var aligner: TranscriptRefiner?

    init(model: CaptionModel) {
        self.model = model
        workingSet = (model.spec?.bytes ?? 0) * 2 + 192_000_000
    }

    func decode(_ samples: [Float], block: LiveCaptionBlock) async throws -> [TranscriptCue] {
        let hardware = await HardwareMonitor.snapshot()
        guard hardware.active, !hardware.constrained, hardware.cores >= (hardware.desktop ? 3 : 4),
              InferencePolicy.admits(bytes: offline == nil && aligner == nil ? workingSet : 192_000_000,
                                     available: hardware.availableBytes) else {
            offline = nil
            aligner = nil
            return []
        }
        try Task.checkCancellation()
        return try await RuntimeSelection.$plan.withValue(ExecutionPlan(device: .cpu, threads: 1)) {
            if model.spec?.family == "whisper" {
                let engine = aligner ?? TranscriptRefiner()
                aligner = engine
                let checkpoint = FileTranscriptionCheckpoint(model: model, nextSample: 0,
                    totalSamples: Int64(samples.count), cues: [])
                let writer = try FileCheckpointStore.Writer(nil, resume: checkpoint, segmented: false)
                let result = try await engine.transcribeFile(audio: WindowAudio(samples: samples),
                    model: ModelCatalog.file(model, role: "model"), progress: FileTranscriptionProgress(checkpoint),
                    writer: writer) { _, _ in }
                return result.cues.map { cue in
                    var absolute = cue
                    absolute.start += block.start
                    absolute.end += block.start
                    absolute.words = cue.words?.map {
                        TranscriptWord(start: block.start + $0.start, end: block.start + $0.end,
                                       text: $0.text, confidence: $0.confidence)
                    }
                    return absolute
                }
            }
            let engine = offline ?? OfflineRecognizer()
            if offline == nil {
                try await engine.prepareBuffered(model: model)
                offline = engine
            }
            let text = try await engine.decodeBuffered(samples, model: model)
            return [TranscriptCue(start: block.start, end: block.end, text: text)]
        }
    }

    func release() {
        offline = nil
        aligner = nil
    }
}
