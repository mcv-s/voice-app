#if DEBUG
import AVFoundation
import Foundation

// Debug-only deterministic test. Does not request the mic or transmit audio.
@MainActor
extension VoiceStore {
    func runStreamingSmokeTestIfRequested() async {
        if ProcessInfo.processInfo.arguments.contains("--recording-lifecycle-test") {
            await runRecordingLifecycleSmokeTest()
        }
        guard ProcessInfo.processInfo.arguments.contains("--streaming-smoke-test") else { return }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let output = documents.appendingPathComponent("streaming-result.json")
        let decoder = StreamingRecognizer()
        var report: [String: Any] = [:]
        busy = true
        defer { busy = false }
        do {
            let formatted = CaptionFormatter.sentenceCase("IT HAS LIVE TRANSCRIPTION. I THINK IT WORKS!\nCAN I USE MY USB MIC ON IPHONE?")
            let formattingOK = formatted == "It has live transcription. I think it works!\nCan I use my USB mic on iPhone?"
            report["sentence_case_passed"] = formattingOK
            let conversionOK = try AudioCapture.conversionSmokeTest()
            report["microphone_conversion_passed"] = conversionOK
            let load = Date()
            try await decoder.start(model: .fastConformer)
            report["load_seconds"] = Date().timeIntervalSince(load)
            let file = try AVAudioFile(forReading: documents.appendingPathComponent("streaming-fixture.wav"))
            guard file.processingFormat.sampleRate == 16000, file.processingFormat.channelCount == 1,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
                throw CaptionError.message("Fixture must be 16 kHz mono WAV.")
            }
            try file.read(into: buffer)
            guard let channel = buffer.floatChannelData?[0] else { throw CaptionError.message("No fixture samples") }
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            let writer = RefinementAudio()
            try await writer.start()
            for offset in stride(from: 0, to: samples.count, by: 1600) {
                try await writer.append(Array(samples[offset..<min(offset + 1600, samples.count)]))
            }
            guard let savedAudio = await writer.close() else { throw CaptionError.message("Audio file wasn't created") }
            defer { try? FileManager.default.removeItem(at: savedAudio) }
            let roundTrip = try AVAudioFile(forReading: savedAudio)
            let player = try AVAudioPlayer(contentsOf: savedAudio)
            let recordingOK = roundTrip.length == AVAudioFramePosition(samples.count) && abs(player.duration - Double(samples.count) / 16000) < 0.01
            report["recording_playback_file_passed"] = recordingOK
            var firstPartialAudio: Double?
            var firstPartialWall: Double?
            var updates = 0
            var processing = 0.0
            let start = Date()
            // Pace the input as a live microphone: one 100-ms buffer per 100 ms.
            for offset in stride(from: 0, to: samples.count, by: 1600) {
                let end = min(offset + 1600, samples.count)
                let target = Double(end) / 16000
                let wait = target - Date().timeIntervalSince(start)
                if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                let result = try await decoder.accept(Array(samples[offset..<end]))
                processing += result.decodeSeconds
                if result.text != text { updates += 1 }
                text = result.text
                if firstPartialAudio == nil && !text.isEmpty {
                    firstPartialAudio = target
                    firstPartialWall = Date().timeIntervalSince(start)
                }
            }
            let final = try await decoder.accept([], final: true)
            text = final.text
            processing += final.decodeSeconds
            report["text"] = text
            report["audio_seconds"] = Double(samples.count) / 16000
            report["decode_seconds"] = processing
            report["real_time_factor"] = processing / (Double(samples.count) / 16000)
            report["partial_updates"] = updates
            report["first_partial_audio_seconds"] = firstPartialAudio
            report["first_partial_wall_seconds"] = firstPartialWall
            // A fresh session must not leak previous captions or hallucinate on silence.
            try await decoder.start(model: .fastConformer)
            let silent = try await decoder.accept([Float](repeating: 0, count: 32000), final: true)
            report["silence_text"] = silent.text
            // Repeat lifecycle and ensure streaming state resets without reloading the model.
            try await decoder.start(model: .fastConformer)
            var repeatText = ""
            for offset in stride(from: 0, to: samples.count, by: 1600) {
                repeatText = try await decoder.accept(Array(samples[offset..<min(offset + 1600, samples.count)])).text
            }
            repeatText = try await decoder.accept([], final: true).text
            report["repeat_matches"] = repeatText == text
            // Two utterances separated by silence exercise endpoint/reset behavior.
            try await decoder.start(model: .fastConformer)
            var endpointText = ""
            let conversation = samples + [Float](repeating: 0, count: 48000) + samples
            for offset in stride(from: 0, to: conversation.count, by: 1600) {
                endpointText = try await decoder.accept(Array(conversation[offset..<min(offset + 1600, conversation.count)])).text
            }
            endpointText = try await decoder.accept([], final: true).text
            report["endpoint_text"] = endpointText
            let lines = endpointText.split(separator: "\n").map(String.init)
            // Endpoint padding changes the acoustic context of the second turn.
            // Require both complete turns and an unchanged committed first turn,
            // without requiring identical ASR spelling for the second rendition.
            let endpointsOK = lines.count == 2 && lines.first == text && lines.allSatisfy {
                let lower = $0.lowercased()
                return lower.contains("community garden") && lower.contains("saturday") && lower.contains("watering")
            }
            report["endpoints_preserve_both_utterances"] = endpointsOK
            report["passed"] = formattingOK && recordingOK && conversionOK && !text.isEmpty && updates > 1 && silent.text.isEmpty && repeatText == text && endpointsOK
            if ProcessInfo.processInfo.arguments.contains("--test-refinement") {
                let refined = try await TranscriptRefiner().refine(audio: savedAudio, model: documents.appendingPathComponent("refinement-model.bin"))
                report["refined_text"] = refined
                let refinementOK = refined.lowercased().contains("good morning") && refined.lowercased().contains("garden")
                report["refinement_passed"] = refinementOK
                report["passed"] = (report["passed"] as? Bool == true) && refinementOK
            }
            let legacyJSON = "{\"id\":\"A260FF02-02F3-4038-90B0-9B7705357709\",\"date\":0,\"text\":\"Earlier note\",\"duration\":2}"
            let legacy = try JSONDecoder().decode(Transcript.self, from: Data(legacyJSON.utf8))
            report["legacy_history_passed"] = legacy.audioFile == nil && legacy.originalText == nil
            report["passed"] = (report["passed"] as? Bool == true) && legacy.audioFile == nil
            status = "Streaming sample test complete"
        } catch {
            report["passed"] = false
            report["error"] = error.localizedDescription
            self.error = error.localizedDescription
        }
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: output, options: .atomic)
        }
    }

    private func runRecordingLifecycleSmokeTest() async {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--microphone-fixture") else { return }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let output = documents.appendingPathComponent("recording-lifecycle-result.json")
        var report: [String: Any] = [:]
        let previousModel = selectedModel
        selectedModel = .fastConformer
        defer {
            selectedModel = previousModel
            if let data = try? JSONSerialization.data(withJSONObject: report, options: .prettyPrinted) {
                try? data.write(to: output, options: .atomic)
            }
        }
        do {
            let writer = RefinementAudio()
            try await writer.start()
            let accepted = writer.enqueue([Float](repeating: 0, count: 1600))
            let overflow = !writer.enqueue([Float](repeating: 0, count: 16_000 * 21))
            guard let audio = await writer.close() else { throw CaptionError.message("Audio backlog test did not create a file.") }
            defer { try? FileManager.default.removeItem(at: audio) }
            let savedBeforeOverflow = try AVAudioFile(forReading: audio).length == 1600
            let backlogPassed = accepted && overflow && writer.recordingError() != nil && savedBeforeOverflow
            report["overflow_preserves_accepted_audio"] = backlogPassed
            report["capture_backlog_preserves_full_audio"] = try await AudioCapture.backlogRecordingSmokeTest()
            report["pause_and_mute"] = try await AudioCapture.controlSmokeTest()

            let leaveOpen = arguments.contains("--leave-recording-open")
            #if targetEnvironment(simulator)
            let checksTrash = arguments.contains("--recording-trash-test") &&
                recordings.isEmpty && deletedRecordings.isEmpty && uploads.deletedUploads.isEmpty
            #else
            let checksTrash = false
            #endif
            var sessionsPassed = true
            for session in 0..<(leaveOpen ? 1 : 2) {
                await start()
                guard let id = activeRecordingID, recording else {
                    throw CaptionError.message(error ?? "Recording could not start.")
                }
                let checkpoint = RecordingCheckpoint.metadata(in: VoiceStore.directory, id: id)
                let staged = RecordingCheckpoint.stagedAudio(in: VoiceStore.directory, named: id.uuidString + ".caf")
                var checkpointReady = false
                for _ in 0..<100 {
                    let item = try RecordingCheckpoint.recover(checkpoint)
                    if item.duration >= 2, !item.text.isEmpty, FileManager.default.fileExists(atPath: staged.path) {
                        checkpointReady = true
                        break
                    }
                    try await Task.sleep(nanoseconds: 250_000_000)
                }
                let library = VoiceStore.directory.appendingPathComponent("transcripts.json")
                let saved = (try? JSONDecoder().decode([Transcript].self, from: Data(contentsOf: library))) ?? []
                let activePassed = checkpointReady && !saved.contains { $0.id == id }
                report["active_checkpoint"] = activePassed
                report["recording_id"] = id.uuidString
                if leaveOpen {
                    report["passed"] = activePassed && backlogPassed
                    return
                }
                stop(askToKeep: checksTrash)
                for _ in 0..<100 where busy { try await Task.sleep(nanoseconds: 100_000_000) }
                let finished = recordings.first { $0.id == id }
                if arguments.contains("--fail-audio-close") || arguments.contains("--fail-final-save-once") {
                    let pending = try RecordingCheckpoint.recover(checkpoint)
                    let kept = finished?.unfinished == true && lastSavedID == nil &&
                        recordingAwaitingDecisionID == nil && generatingNotesID != id &&
                        pending.id == id && !pending.text.isEmpty && status == "Recovery pending" &&
                        (audioURL(for: pending).map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
                    report["failure_keeps_recovery_only"] = kept
                    report["passed"] = activePassed && backlogPassed && kept
                    return
                }
                if checksTrash {
                    guard recordingAwaitingDecisionID == id, lastSavedID == nil else {
                        throw CaptionError.message("Stopping did not queue a Keep or Delete choice.")
                    }
                    finishRecordingDecision(id, keep: session == 0)
                    if session == 1 {
                        guard !recordings.contains(where: { $0.id == id }),
                              let item = deletedRecordings.first(where: { $0.id == id }),
                              let url = audioURL(for: item) else {
                            throw CaptionError.message("Deleting after Stop did not move the recording to Recently Deleted.")
                        }
                        let audioLength = try AVAudioFile(forReading: url).length
                        restoreDeletedRecording(id)
                        guard audioLength > 0, recordings.contains(where: { $0.id == id }), deletedRecordings.isEmpty else {
                            throw CaptionError.message("Restoring did not return the recording and its audio.")
                        }
                        delete(id)
                        guard let deletionDate = deletedRecordings.first?.deletedAt else {
                            throw CaptionError.message("The deleted recording is missing its deletion date.")
                        }
                        let expiration = deletionDate.addingTimeInterval(RecentlyDeletedRetention.duration)
                        expireDeletedRecordings(now: expiration.addingTimeInterval(-1))
                        guard deletedRecordings.contains(where: { $0.id == id }) else {
                            throw CaptionError.message("A recording expired before 30 days.")
                        }
                        expireDeletedRecordings(now: expiration)
                        let cleared = deletedRecordings.isEmpty && recordings.contains { $0.id != id } &&
                            !FileManager.default.fileExists(atPath: url.path)
                        report["delete_restore_and_clear"] = cleared
                        sessionsPassed = sessionsPassed && activePassed && cleared
                        continue
                    }
                }
                let savedAudio = try finished.flatMap(audioURL(for:)).map { try AVAudioFile(forReading: $0) }
                sessionsPassed = sessionsPassed && activePassed && lastSavedID == id &&
                    finished?.unfinished == false && (savedAudio?.length ?? 0) > 0 &&
                    !FileManager.default.fileExists(atPath: checkpoint.path) &&
                    !FileManager.default.fileExists(atPath: staged.path)
            }
            if checksTrash {
                let fixture = documents.appendingPathComponent("streaming-fixture.wav")
                let ids = await uploads.importFiles([fixture], model: UploadPreferences.model, enqueue: false)
                guard let id = ids.first, let job = uploads.job(id) else {
                    throw CaptionError.message("The upload fixture could not be imported.")
                }
                let source = uploads.source(job)
                await uploads.delete([id])
                uploads.restoreDeletedUploads([id])
                guard uploads.job(id) != nil, FileManager.default.fileExists(atPath: source.path) else {
                    throw CaptionError.message("Restoring a deleted upload did not return its original media.")
                }
                await uploads.delete([id])
                guard let deletionDate = uploads.deletedUploads.first(where: { $0.id == id })?.deletedAt else {
                    throw CaptionError.message("The deleted upload is missing its deletion date.")
                }
                let expiration = deletionDate.addingTimeInterval(RecentlyDeletedRetention.duration)
                uploads.expireDeletedUploads(now: expiration.addingTimeInterval(-1))
                let retained = uploads.deletedUploads.contains { $0.id == id }
                uploads.expireDeletedUploads(now: expiration)
                let expired = !uploads.deletedUploads.contains { $0.id == id } &&
                    !FileManager.default.fileExists(atPath: source.path)
                report["upload_restore_and_expiration"] = retained && expired
                sessionsPassed = sessionsPassed && retained && expired
            }
            report["two_sessions_saved"] = sessionsPassed
            report["passed"] = backlogPassed && sessionsPassed &&
                report["capture_backlog_preserves_full_audio"] as? Bool == true &&
                report["pause_and_mute"] as? Bool == true
        } catch {
            if recording { stop() }
            report["passed"] = false
            report["error"] = error.localizedDescription
        }
    }
}
#endif
