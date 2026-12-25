import AppKit
import SwiftUI

@MainActor
extension MacStore {
    /// Renders this app's own native views as test artifacts, without automating other apps.
    func renderMacViewsIfRequested() async {
        #if DEBUG
        guard Bundle.main.bundleIdentifier == "com.iscribr.macqa", ProcessInfo.processInfo.arguments.contains("--mac-ui-snapshot") else { return }
        if let first = uploads.first(where: { $0.job.status == .complete }) { selection = [first.id] }
        try? await Task.sleep(for: .milliseconds(600))
        if let window = NSApp.windows.first(where: { $0.isVisible }), let frame = window.contentView?.superview,
           let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
            frame.cacheDisplay(in: frame.bounds, to: bitmap)
            if let data = bitmap.representation(using: .png, properties: [:]) { try? data.write(to: AppStoragePaths.directory.appendingPathComponent("native-window.png")) }
        }
        func save<V: View>(_ view: V, width: CGFloat, height: CGFloat, name: String) async {
            let host = NSHostingView(rootView: view.frame(width: width, height: height))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            host.wantsLayer = true; host.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            // Native lists and split views install their children after joining
            // a window. Capture after those normal layout passes have completed.
            try? await Task.sleep(for: .milliseconds(600))
            host.layoutSubtreeIfNeeded()
            defer { window.close() }
            func recordTextViews(_ view: NSView) -> [String] {
                var rows: [String] = []
                if let text = view as? NSTextView, let container = text.textContainer, let layout = text.layoutManager {
                    rows.append("frame=\(text.frame) bounds=\(text.bounds) container=\(container.containerSize) used=\(layout.usedRect(for: container)) inset=\(text.textContainerInset)")
                    precondition(text.bounds.height + 1 >= layout.usedRect(for: container).height + text.textContainerInset.height * 2, "Transcript overflows its page layout")
                }
                for child in view.subviews { rows += recordTextViews(child) }
                return rows
            }
            try? recordTextViews(host).joined(separator: "\n").write(to: AppStoragePaths.directory.appendingPathComponent(name + "-layout.txt"), atomically: true, encoding: .utf8)
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let data = bitmap.representation(using: .png, properties: [:]) { try? data.write(to: AppStoragePaths.directory.appendingPathComponent(name + ".png")) }
        }
        await save(MacLibraryView(store: self), width: 1220, height: 800, name: "native-library")
        await save(MacSettingsView(store: self), width: 730, height: 570, name: "native-settings")
        await save(MacWatchSettings(service: watcher, store: self), width: 730, height: 570, name: "native-watch-settings")
        let long = Transcript(text: Array(repeating: "A long transcript remains one editable field and the page owns scrolling.", count: 200).joined(separator: "\n"), duration: 600)
        await save(ScrollView { VStack { MacTranscriptText(transcript: long, playback: MediaPlayback(), save: { _, _, _ in Task { true } }); Text("End of transcript") }.padding(28) }, width: 800, height: 600, name: "native-long-transcript")
        NSApp.terminate(nil)
        #endif
    }
}
