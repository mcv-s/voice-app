#if DEBUG
import AVFoundation
import Foundation

@MainActor
extension VoiceStore {
    func runReleaseReadinessTestIfRequested() async {
        guard ProcessInfo.processInfo.arguments.contains("--release-readiness-test"),
              Bundle.main.bundleIdentifier == "com.voiceapp.setupqa" else { return }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var report: [String: Any] = [:]
        do {
            let audio = documents.appendingPathComponent("streaming-fixture.wav")
            let transcript = Transcript(text: "A recording opened before Stop.", duration: 11.584)
            report["recording_title_ignores_leading_gap_markers"] = Transcript(text: "…\n…\nThe garden meeting", duration: 1).title == "The garden meeting"
            report["gap_only_recording_has_readable_title"] = Transcript(text: "…\n…", duration: 1).title == "Audio recording"
            let files = ExportFiles()
            await files.prepare(transcript, audio: nil)
            report["live_export_has_text_without_unfinished_audio"] = files.files["txt"] != nil && files.files["m4a"] == nil
            await files.prepare(transcript, audio: audio)
            if let url = files.files["m4a"] {
                let player = try AVAudioPlayer(contentsOf: url)
                report["audio_available_after_recording_finishes"] = player.duration > 11 && files.files["original"] == audio && !files.preparing
            } else { report["audio_available_after_recording_finishes"] = false }
            var updated = transcript
            updated.summary = "A newly generated summary."
            files.refreshText(updated)
            if let url = files.files["md"] {
                report["markdown_includes_updated_summary"] = try String(contentsOf: url).contains("A newly generated summary.")
            }
            let playback = AudioPlayback()
            playback.load(audio)
            report["playback_loads_audio"] = playback.duration > 11 && playback.error == nil
            playback.stop()
            report["playback_stop_clears_timeline"] = playback.duration == 0 && playback.position == 0 && !playback.playing
            playback.load(documents.appendingPathComponent("missing-test-audio.wav"))
            report["missing_audio_reports_error"] = playback.error != nil
            playback.load(audio)
            report["valid_audio_clears_previous_error"] = playback.error == nil && playback.duration > 11
            playback.stop()
            report["passed"] = report.values.compactMap { $0 as? Bool }.allSatisfy { $0 }
        } catch { report["passed"] = false; report["error"] = error.localizedDescription }
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: documents.appendingPathComponent("release-readiness-result.json"), options: .atomic)
        }
    }
}
#endif
