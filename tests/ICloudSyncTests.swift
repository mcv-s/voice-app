import Foundation

@main
struct ICloudSyncTests {
    static func check(_ condition: @autoclosure () throws -> Bool) rethrows {
        let passed = try condition()
        precondition(passed)
    }
    static func main() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("iScribrSyncTests-" + UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let cloud = base.appendingPathComponent("iCloud")
        let first = base.appendingPathComponent("FirstInstall")
        let second = base.appendingPathComponent("Reinstall")
        let third = base.appendingPathComponent("OtherDevice")
        for directory in [first, second, third] {
            try fm.createDirectory(at: directory.appendingPathComponent("Recordings"), withIntermediateDirectories: true)
        }
        let worker = ICloudFileWorker()
        let id = UUID()
        let audioName = id.uuidString + ".caf"
        let audio = Data("original audio bytes".utf8)
        try audio.write(to: first.appendingPathComponent("Recordings/" + audioName))
        var item = Transcript(id: id, text: "Edited transcript", audioFile: audioName, originalText: "Original transcript", generatedTitle: "Meeting notes", summary: "Keep all the details", cues: [TranscriptCue(start: 0, end: 2, text: "Edited transcript", speaker: 1)], unfinished: false, duration: 2)
        let version = CloudRecording(transcript: item, deleted: false, modified: Date(timeIntervalSince1970: 100), revision: UUID())
        _ = try await worker.sync([version], directory: first, discovered: [], testRoot: cloud)
        let restored = try await worker.sync([], directory: second, discovered: [], testRoot: cloud)
        precondition(restored.entries.count == 1)
        try check(try CloudRecording.payload(restored.entries[0].transcript, deleted: false) == CloudRecording.payload(item, deleted: false))
        try check(try Data(contentsOf: second.appendingPathComponent("Recordings/" + audioName)) == audio)
        let markdown = try String(contentsOf: cloud.appendingPathComponent("Transcripts/" + id.uuidString + ".md"), encoding: .utf8)
        precondition(markdown.contains("Meeting notes") && markdown.contains("Keep all the details") && markdown.contains("Original transcript"))
        print("PASS: reinstall restores audio and all transcript fields; Markdown is readable")

        var deletion = version
        deletion.deleted = true; deletion.modified = Date(timeIntervalSince1970: 200); deletion.revision = UUID()
        _ = try await worker.sync([deletion], directory: second, discovered: [], testRoot: cloud)
        let stale = try await worker.sync([version], directory: first, discovered: [], testRoot: cloud)
        precondition(stale.entries.first!.deleted)
        precondition(fm.fileExists(atPath: cloud.appendingPathComponent("Recordings/" + audioName).path))
        var undo = deletion
        undo.deleted = false; undo.modified = Date(timeIntervalSince1970: 300); undo.revision = UUID()
        _ = try await worker.sync([undo], directory: second, discovered: [], testRoot: cloud)
        let afterUndo = try await worker.sync([], directory: third, discovered: [], testRoot: cloud)
        precondition(afterUndo.entries.first!.deleted == false)
        try check(try fm.contentsOfDirectory(atPath: cloud.appendingPathComponent("History").path).count == 3)
        print("PASS: stale device cannot undo a newer deletion; undo restores; old revisions remain")

        item.id = UUID(); item.text = "New offline recording"; item.audioFile = nil
        let another = CloudRecording(transcript: item, deleted: false, modified: Date(timeIntervalSince1970: 400), revision: UUID())
        let merged = try await worker.sync([another], directory: third, discovered: [], testRoot: cloud)
        precondition(merged.entries.count == 2)
        let count = try fm.contentsOfDirectory(atPath: cloud.appendingPathComponent("History").path).count
        _ = try await worker.sync([another], directory: third, discovered: [], testRoot: cloud)
        try check(try fm.contentsOfDirectory(atPath: cloud.appendingPathComponent("History").path).count == count)
        print("PASS: libraries merge without dropping recordings; repeated sync is idempotent")

        let recordingHistory = cloud.appendingPathComponent("History")
        let latestURL = recordingHistory.appendingPathComponent("\(id.uuidString)-\(undo.revision.uuidString).json")
        let latestData = try Data(contentsOf: latestURL)
        try fm.removeItem(at: latestURL)
        let rescanned = try await worker.sync([], directory: third, discovered: [], testRoot: cloud)
        precondition(rescanned.entries.first(where: { $0.transcript.id == id })?.deleted == true)
        try latestData.write(to: latestURL, options: .atomic)
        let reappeared = try await worker.sync([], directory: third, discovered: [], testRoot: cloud)
        precondition(reappeared.entries.first(where: { $0.transcript.id == id })?.deleted == false)
        print("PASS: cached history is rebuilt when a previously read revision disappears")

        let marker = CloudRecording(transcript: Transcript(id: id, text: "", audioFile: audioName, duration: 0),
                                    deleted: true, modified: Date(timeIntervalSince1970: 250), revision: UUID(), cleared: true)
        _ = try await worker.sync([marker], directory: second, discovered: [], testRoot: cloud)
        let afterClear = try await worker.sync([undo], directory: first, discovered: [], testRoot: cloud)
        precondition(afterClear.entries.first(where: { $0.transcript.id == id })?.cleared == true)
        precondition(afterClear.entries.contains { $0.transcript.id == another.transcript.id })
        try check(try fm.contentsOfDirectory(atPath: recordingHistory.path)
            .filter { $0.hasPrefix(id.uuidString) } == ["\(id.uuidString)-\(marker.revision.uuidString).json"])
        for directory in [cloud, first, second] {
            precondition(!fm.fileExists(atPath: directory.appendingPathComponent("Recordings/" + audioName).path))
        }
        precondition(!fm.fileExists(atPath: cloud.appendingPathComponent("Transcripts/\(id.uuidString).md").path))
        print("PASS: clearing a recording removes audio and transcript revisions and beats a stale restore")

        let activeID = UUID(), activeName = UUID().uuidString + ".caf"
        try audio.write(to: first.appendingPathComponent("Recordings/" + activeName))
        var active = CloudRecording(transcript: Transcript(id: activeID, text: "In progress", audioFile: activeName, unfinished: true, duration: 1), deleted: false, modified: Date(timeIntervalSince1970: 500), revision: UUID())
        _ = try await worker.sync([active], directory: first, discovered: [], testRoot: cloud)
        precondition(!fm.fileExists(atPath: cloud.appendingPathComponent("Recordings/" + activeName).path))
        active.transcript.unfinished = false; active.modified = Date(timeIntervalSince1970: 600); active.revision = UUID()
        let fragments = first.appendingPathComponent("RecoveredAudioFragments")
        try fm.createDirectory(at: fragments, withIntermediateDirectories: true)
        try audio.write(to: fragments.appendingPathComponent("fragment.caf"))
        _ = try await worker.sync([active], directory: first, discovered: [], testRoot: cloud)
        _ = try await worker.sync([], directory: second, discovered: [], testRoot: cloud)
        try check(try Data(contentsOf: second.appendingPathComponent("Recordings/" + activeName)) == audio)
        try check(try Data(contentsOf: second.appendingPathComponent("RecoveredAudioFragments/fragment.caf")) == audio)
        print("PASS: active audio waits for close; completed audio and recovery fragments restore")

        let uploadID = UUID()
        let uploadName = uploadID.uuidString + ".m4a"
        let uploadsA = first.appendingPathComponent("Uploads")
        let uploadsB = second.appendingPathComponent("Uploads")
        try fm.createDirectory(at: uploadsA, withIntermediateDirectories: true)
        try audio.write(to: uploadsA.appendingPathComponent(uploadName))
        let uploaded = CloudUploadRevision(id: uploadID, file: uploadName, payload: Data("first transcript".utf8),
                                          modified: Date(timeIntervalSince1970: 10), revision: UUID(), restoredDeletion: nil)
        _ = try await worker.syncUploads([uploaded], directory: uploadsA, testRoot: cloud)
        let received = try await worker.syncUploads([], directory: uploadsB, testRoot: cloud)
        precondition(received.first?.payload == uploaded.payload)
        try check(try Data(contentsOf: uploadsB.appendingPathComponent(uploadName)) == audio)

        let deletedUpload = CloudUploadRevision(id: uploadID, file: uploadName, payload: nil,
                                               modified: Date(timeIntervalSince1970: 20), revision: UUID(), restoredDeletion: nil)
        _ = try await worker.syncUploads([deletedUpload], directory: uploadsA, testRoot: cloud)
        precondition(!fm.fileExists(atPath: cloud.appendingPathComponent("Uploads").appendingPathComponent(uploadName).path))
        let history = try fm.contentsOfDirectory(at: cloud.appendingPathComponent("Upload History"), includingPropertiesForKeys: nil)
        precondition(history.count == 1)
        let staleEdit = CloudUploadRevision(id: uploadID, file: uploadName, payload: Data("offline edit".utf8),
                                           modified: Date(timeIntervalSince1970: 30), revision: UUID(), restoredDeletion: nil)
        let afterDelete = try await worker.syncUploads([staleEdit], directory: uploadsB, testRoot: cloud)
        precondition(afterDelete.first?.revision == deletedUpload.revision)

        let uploadUndo = CloudUploadRevision(id: uploadID, file: uploadName, payload: uploaded.payload,
                                       modified: Date(timeIntervalSince1970: 40), revision: UUID(), restoredDeletion: deletedUpload.modified)
        _ = try await worker.syncUploads([uploadUndo], directory: uploadsA, testRoot: cloud)
        let lateOfflineEdit = CloudUploadRevision(id: uploadID, file: uploadName, payload: Data("stale after undo".utf8),
                                                  modified: Date(timeIntervalSince1970: 50), revision: UUID(), restoredDeletion: nil)
        let afterUploadUndo = try await worker.syncUploads([lateOfflineEdit], directory: uploadsB, testRoot: cloud)
        precondition(afterUploadUndo.first?.revision == uploadUndo.revision)
        print("PASS: uploads restore on a second device; deletion purges originals and transcripts; undo restores both")

        let recoverableDeletion = CloudUploadRevision(id: uploadID, file: uploadName, payload: nil,
            modified: Date(timeIntervalSince1970: 60), revision: UUID(), restoredDeletion: nil,
            trashPayload: uploaded.payload)
        _ = try await worker.syncUploads([recoverableDeletion], directory: uploadsA, testRoot: cloud)
        let recoveredTrash = try await worker.syncUploads([], directory: uploadsB, testRoot: cloud)
        precondition(recoveredTrash.first?.revision == recoverableDeletion.revision)
        precondition(recoveredTrash.first?.trashPayload == uploaded.payload)
        try check(try Data(contentsOf: uploadsB.appendingPathComponent(uploadName)) == audio)
        let clearedUpload = CloudUploadRevision(id: uploadID, file: uploadName, payload: nil,
            modified: Date(timeIntervalSince1970: 61), revision: UUID(), restoredDeletion: nil, cleared: true)
        _ = try await worker.syncUploads([clearedUpload], directory: uploadsA, testRoot: cloud)
        let staleRestore = CloudUploadRevision(id: uploadID, file: uploadName, payload: uploaded.payload,
            modified: Date(timeIntervalSince1970: 70), revision: UUID(), restoredDeletion: recoverableDeletion.modified)
        let afterUploadClear = try await worker.syncUploads([staleRestore], directory: uploadsB, testRoot: cloud)
        precondition(afterUploadClear.first?.cleared == true)
        for directory in [uploadsA, uploadsB, cloud.appendingPathComponent("Uploads")] {
            precondition(!fm.fileExists(atPath: directory.appendingPathComponent(uploadName).path))
        }
        print("PASS: recently deleted uploads retain recoverable media until cleared and cannot be restored by a stale device")

        let corrupt = cloud.appendingPathComponent("History/corrupt.json")
        try Data("invalid".utf8).write(to: corrupt)
        do {
            _ = try await worker.sync([version], directory: first, discovered: [], testRoot: cloud)
            preconditionFailure("Corrupt metadata must be reported")
        } catch {
            try check(try Data(contentsOf: first.appendingPathComponent("Recordings/" + activeName)) == audio)
        }
        print("PASS: corrupt cloud metadata reports failure and leaves local audio intact")

        let controllerDirectory = base.appendingPathComponent("Controller")
        try fm.createDirectory(at: controllerDirectory, withIntermediateDirectories: true)
        await MainActor.run {
            let sync = ICloudSync(directory: controllerDirectory)
            sync.update(recordings: [version.transcript], deleted: [])
            sync.update(recordings: [], deleted: [version.transcript])
            let data = try! Data(contentsOf: controllerDirectory.appendingPathComponent("icloud-state.json"))
            let saved = try! JSONDecoder().decode([CloudRecording].self, from: data)
            precondition(saved.count == 1 && saved[0].deleted)
            try! sync.clearRecordings([version.transcript])
            let reopened = ICloudSync(directory: controllerDirectory)
            reopened.update(recordings: [version.transcript], deleted: [])
            precondition(reopened.isRecordingCleared(id))
            precondition(reopened.clearedRecordings.first?.text == "")
        }
        print("PASS: local deletion and clear state are durably queued before network sync")
    }
}
