import SwiftUI
import UIKit
import AudioToolbox

enum TranscriptTypography {
    static func font(size: Double, family: String, bold: Bool, italic: Bool) -> Font {
        let design: Font.Design = family == "rounded" ? .rounded : family == "serif" ? .serif : family == "monospaced" ? .monospaced : .default
        let font = Font.system(size: size, weight: bold ? .bold : .medium, design: design)
        return italic ? font.italic() : font
    }
}
struct AppearancePage: View {
    @AppStorage("captionSize") private var size = 36.0
    @AppStorage("appearanceMode") private var appearance = "system"
    @AppStorage("transcriptFont") private var family = "system"
    @AppStorage("transcriptBold") private var bold = false
    @AppStorage("transcriptItalic") private var italic = false
    var body: some View {
        Form {
            Section("Preview") {
                Text("The garden meeting starts on Saturday at ten. Bring a notebook and your ideas.")
                    .font(TranscriptTypography.font(size: size, family: family, bold: bold, italic: italic)).lineSpacing(8).padding(.vertical, 16)
            }.listRowBackground(VoiceTheme.surface)
            Section("Transcript size") {
                Slider(value: $size, in: 20...64, step: 1).accessibilityLabel("Transcript text size")
                Text("\(Int(size)) pt").font(.caption).foregroundColor(.secondary)
            }
            Section("Appearance") {
                Picker("Theme", selection: $appearance) { Text("Automatic").tag("system"); Text("Light").tag("light"); Text("Dark green").tag("dark") }.pickerStyle(.menu)
                Picker("Font", selection: $family) { Text("System").tag("system"); Text("Rounded").tag("rounded"); Text("Serif").tag("serif"); Text("Monospaced").tag("monospaced") }.pickerStyle(.menu)
                Toggle("Bold", isOn: $bold)
                Toggle("Italic", isOn: $italic)
            }
        }.scrollContentBackground(.hidden).background(VoiceTheme.background).desktopReadingWidth(820).appPageTitle("Appearance")
    }
}

struct BetaPage: View {
    @ObservedObject var notesAI: NotesAISettings
    @ObservedObject var library: ModelLibrary
    var body: some View {
        Form {
            Section { Text("Experimental features. All start switched off.").font(.footnote).foregroundColor(.secondary) }
            Section("Local notes AI") {
                Toggle("Automatic titles", isOn: $notesAI.automaticTitles)
                Toggle("Automatic summaries", isOn: $notesAI.automaticSummaries)
                NavigationLink { ModelLibraryView(library: library, notesAI: notesAI, titlesAndSummaries: true) } label: {
                    Label("Local language model", systemImage: "sparkles")
                }
                Text("Both use the same selected model, after transcription processing finishes. You can also generate either from a recording. Summaries may miss or misinterpret details.").font(.footnote).foregroundColor(.secondary)
            }
            if library.isPending(notesAI.selectedModel) {
                Section { ModelDownloadState(library: library, model: notesAI.selectedModel) }
            }
        }.scrollContentBackground(.hidden).background(VoiceTheme.background).desktopReadingWidth(820).appPageTitle("Beta")
            .alert("Model download", isPresented: Binding(get: { library.issue != nil }, set: { if !$0 { library.issue = nil } })) { Button("OK") { library.issue = nil } } message: { Text(library.issue ?? "") }
    }
}

struct ListeningModeButton: View {
    @EnvironmentObject private var store: VoiceStore
    @AppStorage("didExplainListeningToggle") private var didExplain = false
    @State private var showingHelp = false

    private static let sound: SystemSoundID? = {
        guard let url = Bundle.main.url(forResource: "ListeningMode", withExtension: "wav") else { return nil }
        var id: SystemSoundID = 0
        return AudioServicesCreateSystemSoundID(url as CFURL, &id) == noErr ? id : nil
    }()

    var body: some View {
        Button {
            store.ambientListening.toggle()
            if let sound = Self.sound { AudioServicesPlaySystemSound(sound) }
            if !didExplain { didExplain = true; showingHelp = true }
        } label: {
            Label(store.ambientListening ? "Ambient" : "Conversation",
                  systemImage: store.ambientListening ? "ear" : "person.2")
                .labelStyle(.iconOnly).frame(minWidth: 32, minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityHint("Switches between ambient and conversation listening")
        .popover(isPresented: $showingHelp, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Listening mode").font(.headline)
                Text("Conversation is for nearby voices. Ambient boosts quieter, more distant voices and picks up more background sound.")
                    .font(.subheadline)
                Button("Got it") { showingHelp = false }.buttonStyle(.bordered)
            }
            .padding().frame(idealWidth: 280, maxWidth: 310)
            .presentationCompactAdaptation(.popover)
        }
    }
}
struct ListeningModeOptions: View {
    @EnvironmentObject private var store: VoiceStore
    var body: some View {
        Picker("Listening mode", selection: $store.ambientListening) { Text("Conversation").tag(false); Text("Ambient").tag(true) }
        Text("Ambient lifts quiet and distant sound for rooms, TV and public spaces. It also picks up more background noise. Both modes use unfiltered microphone input.").font(.footnote).foregroundColor(.secondary)
    }
}
