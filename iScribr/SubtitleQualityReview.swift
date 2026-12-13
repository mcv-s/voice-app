import SwiftUI

struct SubtitleQualityReview: View {
    let transcripts: [Transcript]
    private var cues: [TranscriptCue] { transcripts.flatMap { $0.cues ?? [] } }
    private var aligned: Bool { !cues.isEmpty && cues.allSatisfy { $0.words?.isEmpty == false } }
    private var issues: [String] { transcripts.flatMap { SubtitleLayout.issues($0.cues ?? []) } }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(aligned ? "Audio-aligned word timing" : "Phrase timing", systemImage: aligned ? "checkmark.circle" : "clock")
            if !aligned { Text("Transcribe with a Whisper model for word timing. Edits retain phrase boundaries; new wording needs another pass for word alignment.").font(.caption).foregroundStyle(.secondary) }
            Text("Up to two lines of 42 characters. Timestamps follow the audio; fast speech is flagged for review.").font(.caption).foregroundStyle(.secondary)
            if !issues.isEmpty {
                DisclosureGroup("\(issues.count) subtitle checks to review") {
                    ForEach(Array(issues.prefix(12).enumerated()), id: \.offset) { _, issue in Text(issue).font(.caption).foregroundStyle(.secondary) }
                    if issues.count > 12 { Text("\(issues.count - 12) more checks").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
    }
}
