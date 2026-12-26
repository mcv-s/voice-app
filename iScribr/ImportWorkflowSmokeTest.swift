#if DEBUG
import AVFoundation
import Foundation
import UniformTypeIdentifiers

@MainActor
extension VoiceStore {
    func runUploadDeletionTestIfRequested() async {
        guard ProcessInfo.processInfo.arguments.contains("--upload-deletion-test"), Bundle.main.bundleIdentifier == "com.voiceapp.setupqa" else { return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var report: [String: Any] = [:]
        do {
            let fixture = docs.appendingPathComponent("streaming-fixture.wav")
            let long = docs.appendingPathComponent("Delete during transcription.caf")
            try makeLongFixture(fixture, destination: long, repeats: 40)
            if uploads.paused { uploads.togglePause() }
            guard let id = await uploads.importFiles([long], model: .whisperTiny, enqueue: true).first else { throw CaptionError.message("Import failed") }
            let limit = Date().addingTimeInterval(120)
            while Date() < limit, try FileCheckpointStore.position(uploads.checkpointURL(id), model: .whisperTiny) == nil {
                if let job = uploads.job(id), job.status == .failed {
                    throw CaptionError.message(job.message ?? "The test upload failed.")
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            guard let active = uploads.job(id), active.status == .transcribing else { throw CaptionError.message("The test didn't reach active inference") }
            await uploads.toggleTranscriptionPause(id)
            report["pause_survives_relaunch"] = UploadQueue().job(id)?.status == .paused
            report["pause_retains_checkpoint"] = FileManager.default.fileExists(atPath: uploads.checkpointURL(id).path)
            await uploads.toggleTranscriptionPause(id)
            let resumed = Date().addingTimeInterval(30)
            while uploads.job(id)?.status == .queued && Date() < resumed { try await Task.sleep(nanoseconds: 20_000_000) }
            report["resumed_active_job"] = uploads.job(id)?.status == .transcribing
            let next = await uploads.importFiles([fixture], model: .fastConformer, enqueue: true).first!
            let start = Date()
            let deletion = Task { await uploads.delete([id]) }
            await Task.yield()
            try await Task.sleep(nanoseconds: 10_000_000)
            report["active_upload_removed_immediately"] = uploads.job(id) == nil
            report["removal_durable_while_cancelling"] = UploadQueue().job(id) == nil
            await deletion.value
            report["cancellation_seconds"] = Date().timeIntervalSince(start)
            let deadline = Date().addingTimeInterval(90)
            while Date() < deadline, uploads.job(next)?.status != .complete { try await Task.sleep(nanoseconds: 100_000_000) }
            report["remaining_queue_continues"] = uploads.job(next)?.status == .complete
            report["late_results_cannot_restore_deleted_upload"] = uploads.job(id) == nil && UploadQueue().job(id) == nil
            report["deleted_work_checkpoint_removed"] = !FileManager.default.fileExists(atPath: uploads.checkpointURL(id).path)
            report["original_retained_for_explicit_undo"] = FileManager.default.fileExists(atPath: uploads.source(active).path)
            uploads.undoDelete()
            report["undo_does_not_restart_transcription"] = uploads.job(id)?.status == .ready
            await uploads.delete([id])
        } catch { report["error"] = error.localizedDescription }
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: docs.appendingPathComponent("upload-deletion-result.json"), options: .atomic) }
    }

    func runImportWorkflowTestIfRequested() async {
        guard ProcessInfo.processInfo.arguments.contains("--import-workflow-test"), Bundle.main.bundleIdentifier == "com.voiceapp.setupqa" else { return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var report: [String: Any] = [:]
        do {
            let source = docs.appendingPathComponent("streaming-fixture.wav")
            report["kroko_default"] = UploadPreferences.defaultModel == .zipformerKroko
            let savedChoice = UserDefaults.standard.string(forKey: "uploadModel")
            defer { UserDefaults.standard.set(savedChoice, forKey: "uploadModel") }
            UserDefaults.standard.removeObject(forKey: "uploadDefaultWhisperSmallV1")
            UserDefaults.standard.set(CaptionModel.whisperTiny.rawValue, forKey: "uploadModel")
            UploadPreferences.migrateDefault()
            report["existing_file_model_choice_survives_migration"] = UploadPreferences.model == .whisperTiny
            if let savedChoice { UserDefaults.standard.set(savedChoice, forKey: "uploadModel") }
            else { UserDefaults.standard.removeObject(forKey: "uploadModel") }
            let streaming: [CaptionModel] = [.parakeetUnifiedLive, .nemotron35Fast]
            report["additional_speech_routes"] = [CaptionModel.voxtralRealtime, .qwenLarge].allSatisfy {
                $0.isLive && $0.spec?.family == "crispasr" && $0.canTranscribeFiles
            } && CaptionModel.voxNexus.isLive && CaptionModel.voxNexus.spec?.featureDim == 80 &&
                [CaptionModel.phonon2, .ribbon1].allSatisfy {
                    $0.usesCoreMLTransducer && !$0.isLive && $0.supportsSecondPass == $0.isSupported
                }
            let native = CaptionModel.parakeetUnifiedNative
            report["native_parakeet_streaming"] = CaptionModel.speechModels.contains(native) &&
                native.isLive && native.canTranscribeFiles == native.isSupported &&
                native.personalRatingKey != CaptionModel.parakeetUnifiedLive.personalRatingKey &&
                native.spec?.files.contains { $0.path == "parakeet_unified_encoder_streaming_70_7_7_int8.mlmodelc/weights/weight.bin" } == true
            let ultra = CaptionModel.parakeetUltra
            report["new_live_model_routes"] = streaming.allSatisfy { $0.isLive && $0.spec?.family == "transducer" } &&
                !ultra.isLive && ultra.spec?.family == "offlineTransducer" && ultra.supportsSecondPass
            report["new_models_available_for_uploads"] = (streaming + [ultra]).allSatisfy { model in
                guard CaptionModel.speechModels.contains(model), model.canTranscribeFiles,
                      let spec = model.spec, spec.featureDim == 128 else { return false }
                var paths = Set(["encoder.int8.onnx", "decoder.int8.onnx", "joiner.int8.onnx", "tokens.txt"])
                if model == .parakeetUnifiedLive { paths.insert("encoder.int8.weights") }
                return Set(spec.files.map(\.path)) == paths && spec.files.allSatisfy { $0.size > 0 && $0.checksum.count == 64 }
            }
            let previousRecordingModel = selectedModel
            selectModel(.apple)
            let groups = ModelGroups(CaptionModel.speechModels, selection: currentSpeechModel)
            report["models_page_selects_live_recording_model"] = recordingModel == .apple && groups.using == [.apple]
            selectModel(.fastConformer)
            let downloadedGroups = ModelGroups(CaptionModel.speechModels, sort: .speed, selection: currentSpeechModel)
            report["downloaded_model_becomes_live_selection"] = recordingModel == .fastConformer && downloadedGroups.using == [.fastConformer] && downloadedGroups.downloaded.contains(.apple)
            let linked = CaptionModel.linked(UUID())
            let linkedFolder = ModelCatalog.directory(linked)
            try FileManager.default.createDirectory(at: linkedFolder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: linkedFolder) }
            let fixture = ModelSpec(id: linked.id, title: "Linked selection fixture", family: "crispasr", live: false,
                                    detail: "", featureDim: 0, arch: nil, source: source, license: "",
                                    files: [], neuralEngineFiles: nil)
            try JSONEncoder().encode(fixture).write(to: linkedFolder.appendingPathComponent("model.json"))
            try fixture.receipt.write(to: linkedFolder.appendingPathComponent("installed.txt"), atomically: true, encoding: .utf8)
            UserDefaults.standard.set(CaptionModel.fastConformer.id, forKey: "uploadModel")
            selectModel(linked)
            let liveGroups = ModelGroups(CaptionModel.speechModels, selection: currentSpeechModel)
            let uploadGroups = ModelGroups(CaptionModel.speechModels, selection: UploadPreferences.model)
            report["live_and_upload_pickers_each_have_one_selection"] = liveGroups.using == [linked] &&
                liveGroups.downloaded.contains(.fastConformer) && uploadGroups.using == [.fastConformer] &&
                uploadGroups.downloaded.contains(linked)
            report["linked_model_can_record"] = recordingModel == linked &&
                UserDefaults.standard.string(forKey: "captionModel") == linked.id
            UserDefaults.standard.set(savedChoice, forKey: "uploadModel")
            selectModel(.whisperTiny)
            report["upload_oriented_model_becomes_live_selection"] = currentSpeechModel == .whisperTiny
            report["live_selection_preserves_file_default"] = UserDefaults.standard.string(forKey: "uploadModel") == savedChoice
            let matchingGroups = ModelGroups(CaptionModel.speechModels, sort: .speed, selection: currentSpeechModel)
            let accuracyGroups = ModelGroups(CaptionModel.speechModels, sort: .accuracy, selection: currentSpeechModel)
            report["sort_preserves_group_membership"] = matchingGroups.using == [.whisperTiny] &&
                matchingGroups.using == accuracyGroups.using &&
                Set(matchingGroups.downloaded) == Set(accuracyGroups.downloaded) &&
                Set(matchingGroups.available) == Set(accuracyGroups.available)
            report["chosen_sort_applies_within_groups"] = matchingGroups.downloaded == ModelLibrarySort.speed.ordered(matchingGroups.downloaded) &&
                matchingGroups.available == ModelLibrarySort.speed.ordered(matchingGroups.available) &&
                accuracyGroups.downloaded == ModelLibrarySort.accuracy.ordered(accuracyGroups.downloaded) &&
                accuracyGroups.available == ModelLibrarySort.accuracy.ordered(accuracyGroups.available)
            selectedModel = previousRecordingModel
            report["four_recommended_models"] = CaptionModel.recommendedForFiles == [.fastConformer, .whisperSmall, .whisperLarge, .moonshineTiny]
            report["model_sizes_have_no_decimals"] = CaptionModel.allCases.allSatisfy { !$0.sizeLabel.contains(".") }
            report["whisper_large_has_pinned_asset"] = CaptionModel.whisperLarge.spec?.files.first?.checksum == "d75795ecff3f83b5faa89d1900604ad8c780abd5739fae406de19f23ecd98ad1"
            let inbox = docs.appendingPathComponent("TestShareInbox-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: inbox) }
            if !uploads.paused { uploads.togglePause() }
            let opened = await uploads.openDocuments([source])
            if let id = opened.first, let job = uploads.job(id) {
                report["opened_document_enters_transcription_page"] = job.status == .ready && uploads.requestedDetailID == id
                uploads.selectModel(.fastConformer, for: id)
                report["detail_choice_becomes_upload_preference"] = UploadPreferences.model == .fastConformer && selectedModel == previousRecordingModel
                let copied = try Data(contentsOf: uploads.source(job))
                report["opened_document_copies_original"] = try copied == Data(contentsOf: source)
            } else {
                report["opened_document_enters_transcription_page"] = false
            }
            let openedBatch = await uploads.openDocuments([source, source])
            report["opened_documents_enter_queue"] = openedBatch.count == 2 &&
                openedBatch.allSatisfy { uploads.job($0)?.status == .queued && uploads.job($0)?.model == .fastConformer } && uploads.requestedList
            let single = try await ShareInbox.receive([NSItemProvider(item: source as NSURL, typeIdentifier: UTType.fileURL.identifier)], in: inbox)
            await uploads.receiveSharedImports(from: inbox)
            let imported = uploads.jobs.first { $0.importToken == single.id.uuidString + ":0" }
            report["single_share_enters_ready_page"] = imported?.status == .ready && imported?.model == UploadPreferences.model && imported?.name == source.lastPathComponent
            let multiple = try await ShareInbox.receive([NSItemProvider(item: source as NSURL, typeIdentifier: UTType.fileURL.identifier), NSItemProvider(item: source as NSURL, typeIdentifier: UTType.fileURL.identifier)], in: inbox)
            let originalFolder = inbox.appendingPathComponent(multiple.id.uuidString)
            let backup = docs.appendingPathComponent("TestShareBackup-" + UUID().uuidString)
            try FileManager.default.copyItem(at: originalFolder, to: backup)
            defer { try? FileManager.default.removeItem(at: backup) }
            await uploads.receiveSharedImports(from: inbox)
            let batch = uploads.jobs.filter { $0.importToken?.hasPrefix(multiple.id.uuidString) == true }
            report["multiple_shares_enter_queue"] = batch.count == 2 && batch.allSatisfy { $0.status == .queued }
            report["successful_share_is_acknowledged"] = try ShareInbox.pending(in: inbox).isEmpty
            let count = uploads.jobs.count
            try FileManager.default.copyItem(at: backup, to: originalFolder)
            await uploads.receiveSharedImports(from: inbox)
            report["share_replay_is_idempotent"] = uploads.jobs.count == count
            if uploads.paused { uploads.togglePause() }
            let long = docs.appendingPathComponent("checkpoint-fixture.caf")
            try makeLongFixture(source, destination: long, repeats: 8)
            for model in [CaptionModel.whisperTiny, .fastConformer] {
                let checkpoint = docs.appendingPathComponent("checkpoint-" + model.id + ".json")
                let normalized = docs.appendingPathComponent("checkpoint-" + model.id + ".caf")
                try? FileManager.default.removeItem(at: checkpoint); try? FileManager.default.removeItem(at: normalized)
                let work = Task { try await FileTranscriber().transcribe(long, model: model, checkpointURL: checkpoint, normalizedCache: normalized) { _, _ in } }
                let limit = Date().addingTimeInterval(120)
                while Date() < limit, try FileCheckpointStore.position(checkpoint, model: model) == nil {
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
                work.cancel()
                let outcome = await work.result
                guard let saved = try FileCheckpointStore.load(checkpoint, model: model) else {
                    if case .failure(let error) = outcome, !(error is CancellationError) { throw error }
                    throw CaptionError.message("No durable checkpoint")
                }
                report[model.id + "_commits_completed_audio"] = saved.nextSample > 0 && saved.nextSample < saved.totalSamples && !saved.cues.isEmpty
                let modification = try normalized.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                let worker = FileTranscriber(reusesModels: true)
                let final = try await worker.transcribe(long, model: model, checkpointURL: checkpoint, normalizedCache: normalized) { _, _ in }
                report[model.id + "_resume_keeps_committed_cues"] = Array(final.cues.prefix(saved.cues.count)) == saved.cues
                report[model.id + "_resume_reuses_decoded_audio"] = try normalized.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == modification
                report[model.id + "_resume_finishes_at_end"] = try FileCheckpointStore.load(checkpoint, model: model)?.nextSample == saved.totalSamples
                await worker.releaseModel()
                let retry = try await worker.transcribe(long, model: model, checkpointURL: checkpoint, normalizedCache: normalized) { _, delta in
                    if case .resume = delta { return }
                    assertionFailure("A completed checkpoint should only publish one resume event")
                }
                report[model.id + "_save_retry_reuses_complete_result"] = retry.text == final.text && retry.cues == final.cues
                let warm = try await worker.transcribe(source, model: model) { _, _ in }
                await worker.releaseModel()
                let cold = try await worker.transcribe(source, model: model) { _, _ in }
                report[model.id + "_warm_model_keeps_file_state_separate"] = !warm.text.isEmpty && warm.text == cold.text && warm.cues == cold.cues
                await worker.releaseModel()
            }
        } catch { report["error"] = error.localizedDescription }
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: docs.appendingPathComponent("import-workflow-result.json"), options: .atomic) }
    }

    func runBackgroundUploadTestIfRequested() async {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("--background-upload-test") || args.contains("--background-resume-test") else { return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        do {
            UserDefaults.standard.set(true, forKey: "setupComplete")
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let id: UUID
            if args.contains("--background-resume-test"), let value = UserDefaults.standard.string(forKey: "backgroundUploadTestID"), let existing = UUID(uuidString: value) { id = existing }
            else {
                guard ModelCatalog.installed(.whisperSmall) else { throw CaptionError.message("Whisper Small must be staged first") }
                let long = docs.appendingPathComponent("Background transcription check.caf")
                try makeLongFixture(docs.appendingPathComponent("streaming-fixture.wav"), destination: long, repeats: 30)
                guard let imported = await uploads.importFiles([long], model: .whisperSmall, enqueue: false).first else { throw CaptionError.message("Import failed") }
                id = imported; UserDefaults.standard.set(id.uuidString, forKey: "backgroundUploadTestID")
                uploads.enqueue([id])
            }
            uploads.requestUploads = true; uploads.requestedDetailID = id; uploads.resumeProcessing()
            for _ in 0..<900 {
                let report = uploads.backgroundTestSnapshot(id)
                if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { try data.write(to: docs.appendingPathComponent("background-upload-result.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
                if uploads.job(id)?.status == .complete || uploads.job(id)?.status == .failed { break }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
        } catch {
            if let data = try? JSONSerialization.data(withJSONObject: ["error": error.localizedDescription]) { try? data.write(to: docs.appendingPathComponent("background-upload-result.json"), options: .atomic) }
        }
    }

    private func makeLongFixture(_ source: URL, destination: URL, repeats: Int) throws {
        try? FileManager.default.removeItem(at: destination)
        let input = try AVAudioFile(forReading: source)
        let output = try AVAudioFile(forWriting: destination, settings: input.processingFormat.settings)
        for _ in 0..<repeats {
            input.framePosition = 0
            while input.framePosition < input.length {
                let count = AVAudioFrameCount(min(16000 * 5, input.length - input.framePosition))
                let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: count)!
                try input.read(into: buffer); try output.write(from: buffer)
            }
        }
    }
}
#endif
