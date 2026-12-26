import SwiftUI
import UIKit

/// Desktop presentation is independent of the iPhone layout and its preferences.
enum AppLayout {
    static var isDesktop: Bool {
        if ProcessInfo.processInfo.isiOSAppOnMac { return true }
        #if DEBUG
        return Bundle.main.bundleIdentifier == "com.voiceapp.setupqa" && ProcessInfo.processInfo.arguments.contains("--desktop-layout")
        #else
        return false
        #endif
    }
}

/// Keep navigation and action controls in the system toolbar on every platform.
private struct AppPageTitle<Actions: View>: ViewModifier {
    let title: String
    let root: Bool
    let actions: Actions
    func body(content: Content) -> some View {
        if AppLayout.isDesktop {
            content.navigationTitle(title).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItemGroup(placement: .primaryAction) { actions } }
        } else { content.navigationTitle(title).navigationBarTitleDisplayMode(.inline) }
    }
}
extension View {
    @ViewBuilder func desktopSearch(text: Binding<String>, prompt: String) -> some View {
        if AppLayout.isDesktop { searchable(text: text, prompt: prompt) }
        else { self }
    }
    func appPageTitle(_ title: String, root: Bool = false) -> some View {
        modifier(AppPageTitle(title: title, root: root, actions: EmptyView()))
    }
    func appPageTitle<Actions: View>(_ title: String, root: Bool = false, @ViewBuilder actions: () -> Actions) -> some View {
        modifier(AppPageTitle(title: title, root: root, actions: actions()))
    }
    @ViewBuilder func desktopReadingWidth(_ width: CGFloat = 820) -> some View {
        if AppLayout.isDesktop { frame(maxWidth: width).frame(maxWidth: .infinity) }
        else { self }
    }
}

struct DesktopShell<Detail: View>: View {
    @EnvironmentObject private var store: VoiceStore
    @Binding var selection: Int
    @ViewBuilder var detail: Detail
    private let sections: [(id: Int, title: String, icon: String)] = [
        (3, "Uploads", "plus.circle"), (2, "Settings", "gearshape")
    ]
    var body: some View {
        NavigationSplitView {
            List(selection: Binding<Int?>(get: { selection }, set: { if let value = $0 { selection = value } })) {
                ForEach(sections, id: \.id) { section in
                    Label(section.title, systemImage: section.icon).tag(section.id)
                }
            }.listStyle(.sidebar).navigationTitle("iScribr")
                .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 280)
        } detail: {
            detail.frame(maxWidth: .infinity, maxHeight: .infinity).background(VoiceTheme.background)
        }.toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button { selection = 3; store.uploads.requestImport(batch: false) } label: { Label("Upload file…", systemImage: "arrow.up.doc") }.keyboardShortcut("o", modifiers: .command)
                    Button { selection = 3; store.uploads.requestImport(batch: true) } label: { Label("Add files to queue…", systemImage: "text.badge.plus") }.keyboardShortcut("o", modifiers: [.command, .shift])
                } label: { Label("Add", systemImage: "plus") }
            }
        }.background(DesktopWindowSizing().frame(width: 0, height: 0))
    }
}

/// Use the normal resizable Mac window, with enough room for its sidebar and content.
private struct DesktopWindowSizing: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { SizingView() }
    func updateUIView(_ uiView: UIView, context: Context) {}
    private final class SizingView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard ProcessInfo.processInfo.isiOSAppOnMac else { return }
            window?.windowScene?.sizeRestrictions?.minimumSize = CGSize(width: 900, height: 620)
        }
    }
}

struct DesktopRecordView: View {
    @EnvironmentObject private var store: VoiceStore
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                CaptionsPanel(saveAudio: true).frame(maxWidth: 1000).frame(maxWidth: .infinity)
            }.appPageTitle("Record", root: true) {
                NavigationLink { AppearancePage() } label: { Label("Appearance", systemImage: "paintbrush") }
                NavigationLink { TranscriptionSettingsPage() } label: { Image(systemName: "slider.horizontal.3") }.help("Transcription settings")
                if !store.text.isEmpty { CopyTextButton(text: store.text) }
                if let item = store.recordings.first(where: { $0.id == (store.activeRecordingID ?? store.lastSavedID) }) {
                    TranscriptExportMenu(transcript: item, audio: store.audioURL(for: item))
                }
            }
        }
    }
}

struct DesktopRecordingsView: View {
    @EnvironmentObject private var store: VoiceStore
    @State private var selected: UUID?
    @State private var search = ""
    @State private var sharing: Transcript?
    @FocusState private var searchFocused: Bool
    private var recordings: [Transcript] {
        store.recordings.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.text.localizedCaseInsensitiveContains(search) }
    }
    var body: some View {
        HStack(spacing: 0) {
            List(selection: $selected) {
                ForEach(recordings) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        FilteredText(item.title).font(.headline).lineLimit(2)
                        Text(item.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundColor(.secondary)
                        Text(mediaTime(item.duration)).font(.caption.monospacedDigit()).foregroundColor(.secondary)
                    }.padding(.vertical, 6).tag(item.id)
                        .contextMenu {
                            Button("Export…") { sharing = item }
                            Button("Delete", role: .destructive) { store.delete(item.id) }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) { store.delete(item.id) } label: { Label("Delete", systemImage: "trash") }
                        }
                }
            }.listStyle(.inset).frame(minWidth: 230, idealWidth: 275, maxWidth: 320)
            Divider()
            NavigationStack {
                if let selected, store.recordings.contains(where: { $0.id == selected }) { TranscriptPage(id: selected).id(selected) }
                else { DesktopEmptyDetail(title: "Your recordings", detail: "Choose a recording to listen, edit, or export.", icon: "waveform") }
            }.frame(maxWidth: .infinity)
        }.navigationTitle("Recordings").searchable(text: $search, prompt: "Search recordings")
            .toolbar {
                if !store.deletedRecordings.isEmpty { ToolbarItem(placement: .primaryAction) { Button { store.undoDelete() } label: { Label("Undo delete", systemImage: "arrow.uturn.backward") } } }
            }
            .onChange(of: store.recordings.map(\.id)) { ids in if let selected, !ids.contains(selected) { self.selected = nil } }
            .sheet(item: $sharing) { item in NavigationStack { ExportPage(transcript: item, audio: store.audioURL(for: item)) } }
    }
}
struct DesktopEmptyDetail: View {
    let title: String
    let detail: String
    let icon: String
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 40, weight: .light)).foregroundColor(VoiceTheme.accent)
            Text(title).font(.title2.weight(.semibold))
            Text(detail).font(.callout).foregroundColor(.secondary)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

