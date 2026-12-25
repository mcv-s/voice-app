import AppKit
import SwiftUI

enum AppLayout { static let isDesktop = true }
enum VoiceTheme { static var accent: Color { .accentColor } }
extension View {
    func desktopReadingWidth(_ width: CGFloat = 820) -> some View { frame(maxWidth: width).frame(maxWidth: .infinity) }
}

@main
struct iScribrMacApp: App {
    @StateObject private var store = MacStore.shared
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var delegate
    @AppStorage("macAppearance") private var appearance = "system"
    var body: some Scene {
        WindowGroup {
            MacLibraryView(store: store)
                .preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
                .onOpenURL { url in if url.isFileURL { Task { _ = await store.importFiles([url], enqueue: false) } } }
        }.defaultSize(width: 1220, height: 800).windowToolbarStyle(.unified)
            .commands {
                CommandGroup(replacing: .newItem) {
                    Button("Import Files…") { store.openFiles() }.keyboardShortcut("o")
                    Button("Add Files to Queue…") { store.openFiles(queue: true) }.keyboardShortcut("o", modifiers: [.command, .shift])
                }
                CommandGroup(after: .importExport) {
                    Button("Export Selected…") { store.export(store.selection) }.keyboardShortcut("e", modifiers: [.command, .shift]).disabled(store.selected.isEmpty)
                }
                CommandMenu("Transcription") {
                    Button("Transcribe Selected") { store.enqueue(store.selection) }.keyboardShortcut(.return, modifiers: .command).disabled(store.selection.isEmpty)
                    Button(store.paused ? "Resume Queue" : "Pause After Current File") { store.togglePause() }
                    Divider()
                    Button("Undo Delete Upload") { store.undoDelete() }.disabled(!store.canUndoDelete)
                }
            }
        Settings {
            MacSettingsView(store: store).preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
        }.windowResizability(.contentSize)
    }
}

@MainActor
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    weak var store: MacStore? = MacStore.shared
    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--benchmark-speech") {
            Task { await SpeechBenchmark.run() }
            return
        }
        #endif
        store?.start()
        Task { await store?.runMacSmokeTestIfRequested(); await store?.runSubtitleQualityTestIfRequested(); await store?.renderMacViewsIfRequested() }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store else { return .terminateNow }
        NSApp.keyWindow?.makeFirstResponder(nil)
        if store.active != nil {
            let alert = NSAlert(); alert.messageText = "Quit while transcribing?"
            alert.informativeText = "Completed sections are saved. Transcription resumes when you reopen iScribr."
            alert.addButton(withTitle: "Quit"); alert.addButton(withTitle: "Keep Transcribing")
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        Task { await store.prepareToQuit(); sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}
