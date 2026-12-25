#if DEBUG
import AVFoundation
import Foundation

@MainActor
extension VoiceStore {
    func runUploadFeatureTestIfRequested() async {
        guard ProcessInfo.processInfo.arguments.contains("--upload-feature-test"), Bundle.main.bundleIdentifier == "com.voiceapp.setupqa" else { return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var report: [String: Any] = [:]
        UserDefaults.standard.set(true, forKey: "setupComplete")
        do {
            let fixture = docs.appendingPathComponent("streaming-fixture.wav")
            guard ModelCatalog.installed(.fastConformer), ModelCatalog.installed(.whisperTiny) else { throw CaptionError.message("Stage FastConformer and Whisper Tiny fixtures first.") }
            uploads.togglePause()
            let single = await uploads.importFiles([fixture], model: .fastConformer, enqueue: false)
            guard let id = single.first, let job = uploads.job(id) else { throw CaptionError.message("Import failed") }
            report["single_import_waits_for_model_and_transcribe"] = job.status == .ready
            report["original_media_preserved"] = try Data(contentsOf: uploads.source(job)) == Data(contentsOf: fixture)
            report["non_speech_models_unavailable"] = !CaptionModel.notesAI.canTranscribeFiles && !CaptionModel.speakers.canTranscribeFiles && CaptionModel.whisperTiny.canTranscribeFiles
            let video = try await makeUploadVideo(audio: fixture, directory: docs)
            let batch = await uploads.importFiles([video, fixture], model: .whisperTiny, enqueue: true)
            report["multiple_files_wait_in_queue"] = batch.count == 2 && batch.allSatisfy { uploads.job($0)?.status == .queued }
            uploads.enqueue([id]); uploads.togglePause()
            let inject = ProcessInfo.processInfo.arguments.contains("--fail-final-save-once")
            if inject {
                let timeout = Date().addingTimeInterval(120)
                while Date() < timeout, !uploads.jobs.contains(where: { $0.status == .failed }) {
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                guard let failed = uploads.jobs.first(where: { (single + batch).contains($0.id) && $0.status == .failed }) else {
                    throw CaptionError.message("The upload save failure was not observed.")
                }
                let checkpoint = uploads.checkpointURL(failed.id)
                let complete = await FileCheckpointStore.complete(checkpoint, model: failed.model)
                let restored = UploadQueue()
                report["failed_save_keeps_work"] = complete && restored.job(failed.id)?.status == .queued &&
                    FileManager.default.fileExists(atPath: uploads.source(failed).path)
                uploads.issue = nil
                uploads.enqueue([failed.id])
            }
            let limit = Date().addingTimeInterval(240)
            while Date() < limit, uploads.jobs.contains(where: { $0.status == .queued || $0.status == .transcribing }) {
                try await Task.sleep(nanoseconds: 250_000_000)
            }
            report["queue_completes_without_detail_page"] = (single + batch).allSatisfy { uploads.job($0)?.status == .complete }
            report["queue_errors"] = uploads.jobs.filter { (single + batch).contains($0.id) }.compactMap(\.message)
            let restored = UploadQueue()
            report["queue_survives_relaunch"] = restored.jobs.filter { $0.status == .complete }.count >= 3
            guard let item = uploads.job(id), let transcript = item.transcript else { throw CaptionError.message("Queue didn't produce a transcript") }
            report["streaming_model_has_text_and_timing"] = !transcript.text.isEmpty && transcript.cues?.isEmpty == false
            if let videoID = batch.first, let videoJob = uploads.job(videoID), let videoTranscript = videoJob.transcript {
                report["video_audio_is_transcribed"] = !videoTranscript.text.isEmpty && videoTranscript.duration > 5
                report["whisper_has_native_segment_timing"] = videoTranscript.cues?.contains { $0.end > $0.start } == true
                let sources = [ExportSource(transcript: transcript, audio: uploads.source(item), uploadID: id), ExportSource(transcript: videoTranscript, audio: uploads.source(videoJob), uploadID: videoID)]
                let urls = try await ExportBuilder().build(sources: sources, formats: Set(ExportFormat.allCases), zip: true)
                let archive = docs.appendingPathComponent("upload-batch-export.zip")
                try? FileManager.default.removeItem(at: archive)
                try FileManager.default.copyItem(at: urls[0], to: archive)
                report["batch_export_produced_zip"] = archive.pathExtension == "zip"
            }
            var cues = transcript.cues ?? []
            if !cues.isEmpty { cues[0].text += " Reviewed." }
            let text = cues.isEmpty ? transcript.text + " Reviewed." : cues.map(\.text).joined(separator: "\n")
            uploads.update(id, cues: cues, text: text)
            report["edits_preserve_caption_timing"] = uploads.job(id)?.transcript?.cues?.first?.start == transcript.cues?.first?.start && uploads.job(id)?.transcript?.text.contains("Reviewed.") == true
            if inject {
                do {
                    try await uploads.saveToNotes([id])
                    throw CaptionError.message("Expected a failed recording library commit.")
                } catch let error as CocoaError where error.code == .fileWriteOutOfSpace {
                    report["no_link_before_library_commit"] = uploads.job(id)?.savedNoteID == nil &&
                        !recordings.contains(where: { $0.id == id })
                }
            }
            try await uploads.saveToNotes([id]); try await uploads.saveToNotes([id])
            report["save_notes_is_idempotent"] = recordings.filter { $0.id == id }.count == 1
            if let saved = recordings.first(where: { $0.id == id }), let audio = audioURL(for: saved) {
                report["notes_keep_original_media"] = try Data(contentsOf: audio) == Data(contentsOf: fixture)
            }
            await uploads.delete([id])
            report["deleting_upload_keeps_saved_note"] = recordings.contains { $0.id == id } && uploads.job(id) == nil
            let deletedSource = uploads.source(item)
            report["swipe_delete_retains_original_for_undo"] = FileManager.default.fileExists(atPath: deletedSource.path) && uploads.canUndoDelete
            let deletedReload = UploadQueue()
            report["upload_delete_recovery_survives_relaunch"] = deletedReload.canUndoDelete && deletedReload.job(id) == nil
            uploads.undoDelete()
            report["undo_restores_transcript_and_media"] = uploads.job(id)?.transcript?.text == text && FileManager.default.fileExists(atPath: deletedSource.path)
            let invalid = docs.appendingPathComponent("not-audio.txt")
            try Data("This is a document, not audio.".utf8).write(to: invalid)
            let bad = await uploads.importFiles([invalid], model: .fastConformer, enqueue: true)
            let recovery = await uploads.importFiles([fixture], model: .fastConformer, enqueue: true)
            let deadline = Date().addingTimeInterval(90)
            while Date() < deadline, (bad + recovery).contains(where: { uploads.job($0)?.status == .queued || uploads.job($0)?.status == .transcribing }) { try await Task.sleep(nanoseconds: 250_000_000) }
            report["invalid_file_fails_without_stopping_queue"] = bad.first.flatMap { uploads.job($0)?.status } == .failed && recovery.first.flatMap { uploads.job($0)?.status } == .complete
        } catch { report["error"] = error.localizedDescription }
        let data = (try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        try? data.write(to: docs.appendingPathComponent("upload-feature-result.json"), options: .atomic)
        print("UPLOAD_FEATURE_RESULT " + String(decoding: data, as: UTF8.self))
    }
    private func makeUploadVideo(audio: URL, directory: URL) async throws -> URL {
        let silent = directory.appendingPathComponent("silent-upload.mov")
        let output = directory.appendingPathComponent("upload-fixture.mp4")
        try? FileManager.default.removeItem(at: silent); try? FileManager.default.removeItem(at: output)
        let audioAsset = AVURLAsset(url: audio)
        let duration = try await audioAsset.load(.duration)
        let writer = try AVAssetWriter(outputURL: silent, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB, kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180])
        writer.add(input); writer.startWriting(); writer.startSession(atSourceTime: .zero)
        for frame in 0...Int(ceil(duration.seconds)) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 10_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            guard let buffer else { throw CaptionError.message("Couldn't make video fixture") }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), 30, CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(seconds: Double(frame), preferredTimescale: 600)) else { throw writer.error ?? CaptionError.message("Video fixture write failed") }
        }
        input.markAsFinished(); await writer.finishWriting()
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: silent)
        guard let video = try await videoAsset.loadTracks(withMediaType: .video).first,
              let audio = try await audioAsset.loadTracks(withMediaType: .audio).first else { throw CaptionError.message("Fixture tracks unavailable") }
        try composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)?.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: video, at: .zero)
        try composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)?.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: audio, at: .zero)
        let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetMediumQuality)!
        export.outputURL = output; export.outputFileType = .mp4
        await withCheckedContinuation { continuation in export.exportAsynchronously { continuation.resume() } }
        guard export.status == .completed else { throw export.error ?? CaptionError.message("Fixture export failed") }
        return output
    }
}
#endif
