import AppKit
import SwiftUI

struct MacTranscriptText: View {
    let transcript: Transcript
    @ObservedObject var playback: MediaPlayback
    let save: (String, [TranscriptCue], Bool) -> Task<Bool, Never>
    @AppStorage("macTranscriptSize") private var size = 17.0
    @AppStorage("macTranscriptFont") private var family = "system"
    @AppStorage(ProfanityFilter.key) private var filter = ProfanityFilter.defaultEnabled
    @State private var revision = 0
    var body: some View {
        MacExpandingTextView(text: transcript.text, cues: transcript.cues ?? [], filter: filter, position: playback.position, playing: playback.playing, seekRevision: playback.seekRevision, size: size, family: family, revision: revision, changed: { revision += 1 }, save: save)
    }
}

private struct MacExpandingTextView: NSViewRepresentable {
    let text: String
    let cues: [TranscriptCue]
    let filter: Bool
    let position: Double
    let playing: Bool
    let seekRevision: Int
    let size: Double
    let family: String
    let revision: Int
    let changed: () -> Void
    let save: (String, [TranscriptCue], Bool) -> Task<Bool, Never>
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSTextView {
        let storage = NSTextStorage(), layout = NSLayoutManager(), container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        storage.addLayoutManager(layout); layout.addTextContainer(container)
        container.widthTracksTextView = true; container.heightTracksTextView = false; container.lineFragmentPadding = 0
        let view = NSTextView(frame: .zero, textContainer: container)
        view.isRichText = false; view.isEditable = true; view.isSelectable = true; view.allowsUndo = true
        view.isVerticallyResizable = false; view.isHorizontallyResizable = false
        view.drawsBackground = false; view.textContainerInset = NSSize(width: 0, height: 8)
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.setAccessibilityLabel("Transcript"); view.setAccessibilityHelp("Editable transcript. Changes are saved automatically.")
        view.delegate = context.coordinator; context.coordinator.attach(view)
        return view
    }
    func updateNSView(_ view: NSTextView, context: Context) { context.coordinator.update(self, view: view) }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        return context.coordinator.fittingSize(width: width, view: nsView)
    }
    static func dismantleNSView(_ view: NSTextView, coordinator: Coordinator) { coordinator.detach() }

    final class Coordinator: NSObject, NSTextViewDelegate {
        private var source: MacExpandingTextView
        private var document: TranscriptDocument
        private weak var view: NSTextView?
        private var highlight: NSRange?
        private var highlightGeometry: (width: CGFloat, rect: CGRect)?
        private var follow = TranscriptScrollFollow()
        private var glide: Task<Void, Never>?
        private var lastOffset: CGFloat?
        private weak var page: NSScrollView?
        private var userScrolling = false
        private var scrollObservers: [NSObjectProtocol] = []
        private var pending: DispatchWorkItem?
        private var dirty = false
        private var editRevision: UInt64 = 0
        private var width: CGFloat = 0
        private var height: CGFloat?
        private var lifecycle: NSObjectProtocol?
        init(_ source: MacExpandingTextView) { self.source = source; document = TranscriptDocument(text: source.text, cues: source.cues, filter: source.filter) }
        private var attributes: [NSAttributedString.Key: Any] {
            let base = source.family == "monospaced" ? NSFont.monospacedSystemFont(ofSize: source.size, weight: .regular) : NSFont.systemFont(ofSize: source.size)
            let font = source.family == "serif" ? NSFont(descriptor: base.fontDescriptor.withDesign(.serif) ?? base.fontDescriptor, size: source.size) ?? base : base
            let paragraph = NSMutableParagraphStyle(); paragraph.lineSpacing = 5; paragraph.paragraphSpacing = 8
            return [.font: font, .foregroundColor: NSColor.textColor, .paragraphStyle: paragraph]
        }
        func attach(_ view: NSTextView) {
            self.view = view; view.textStorage?.setAttributedString(NSAttributedString(string: document.displayedText, attributes: attributes)); view.typingAttributes = attributes
            updateHighlight()
            lifecycle = NotificationCenter.default.addObserver(forName: NSApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.flush() }
        }
        func update(_ next: MacExpandingTextView, view: NSTextView) {
            let external = next.text != source.text || next.cues != source.cues
            let restyle = next.size != source.size || next.family != source.family
            if next.seekRevision != source.seekRevision || next.position < source.position || external && next.text != document.text {
                stopFollowing()
            }
            let filterChanged = source.filter != next.filter
            source = next
            if external, !dirty, next.text != document.text {
                pending?.cancel(); dirty = false; document = TranscriptDocument(text: next.text, cues: next.cues, filter: next.filter)
                clearHighlight(); height = nil
                view.textStorage?.setAttributedString(NSAttributedString(string: document.displayedText, attributes: attributes))
            } else if external, !dirty { document.updateCues(next.cues) }
            if filterChanged { refreshFilter(view) }
            if restyle { view.textStorage?.setAttributes(attributes, range: NSRange(location: 0, length: (view.string as NSString).length)); height = nil }
            if external || restyle { view.typingAttributes = attributes }
            if restyle { highlightGeometry = nil }
            updateHighlight()
            updateFollow()
        }
        func fittingSize(width: CGFloat, view: NSTextView) -> CGSize {
            if self.width != width || height == nil, let text = view.textStorage {
                // SwiftUI probes several widths before choosing a frame. Measure
                // separately so the last probe cannot resize the visible text.
                let storage = NSTextStorage(attributedString: text)
                let layout = NSLayoutManager()
                let container = NSTextContainer(size: NSSize(width: width, height: CGFloat.greatestFiniteMagnitude))
                container.lineFragmentPadding = 0
                storage.addLayoutManager(layout); layout.addTextContainer(container)
                self.width = width
                layout.ensureLayout(for: container)
                height = ceil(layout.usedRect(for: container).height + view.textContainerInset.height * 2)
            }
            return CGSize(width: width, height: max(40, height ?? 40))
        }
        private func clearHighlight() {
            if let highlight { view?.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: highlight) }
            highlight = nil
            highlightGeometry = nil
        }
        private func updateHighlight() {
            let next = document.activeRange(at: source.position)
            guard highlight != next else { return }; clearHighlight()
            if let next { view?.layoutManager?.addTemporaryAttribute(.backgroundColor, value: NSColor.controlAccentColor.withAlphaComponent(0.2), forCharacterRange: next); highlight = next }
        }
        private func stopFollowing() {
            follow.reset()
            pauseGlide()
        }

        private func pauseGlide() {
            follow.hold()
            glide?.cancel()
            glide = nil
        }

        private func observeScroll(_ scroll: NSScrollView) {
            for observer in scrollObservers { NotificationCenter.default.removeObserver(observer) }
            page = scroll
            lastOffset = nil
            userScrolling = false
            stopFollowing()
            scrollObservers = [
                NotificationCenter.default.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: scroll, queue: .main) { [weak self] _ in
                    self?.userScrolling = true
                    self?.stopFollowing()
                },
                NotificationCenter.default.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: scroll, queue: .main) { [weak self] _ in
                    self?.userScrolling = false
                }
            ]
        }

        private func updateFollow() {
            guard let view, let scroll = view.enclosingScrollView else { return }
            if page !== scroll { observeScroll(scroll) }
            let clip = scroll.contentView
            let offset = clip.bounds.minY
            if userScrolling || view.window?.firstResponder === view || lastOffset.map({ abs(offset - $0) > 1 }) == true {
                lastOffset = offset
                stopFollowing()
                return
            }
            lastOffset = offset
            guard let highlight, highlight.length > 0 else { pauseGlide(); return }
            if highlightGeometry?.width != view.bounds.width {
                guard let layout = view.layoutManager, let container = view.textContainer else { pauseGlide(); return }
                let first = NSRange(location: highlight.location, length: 1)
                let glyph = layout.glyphRange(forCharacterRange: first, actualCharacterRange: nil)
                guard glyph.length > 0 else { pauseGlide(); return }
                let rect = layout.boundingRect(forGlyphRange: glyph, in: container)
                let origin = view.textContainerOrigin
                if !rect.isEmpty && !rect.isInfinite {
                    highlightGeometry = (view.bounds.width, rect.offsetBy(dx: origin.x, dy: origin.y))
                }
            }
            guard let geometry = highlightGeometry else { pauseGlide(); return }
            let line = clip.convert(geometry.rect, from: view)
            let sign: CGFloat = clip.isFlipped ? 1 : -1
            let readingLine = clip.isFlipped ? line : CGRect(x: line.minX, y: -line.maxY, width: line.width, height: line.height)
            let visibleTop = clip.isFlipped ? offset : -clip.bounds.maxY
            let movement = follow.movement(lineTop: readingLine.minY, lineBottom: readingLine.maxY, top: visibleTop,
                                           bottom: clip.isFlipped ? clip.bounds.maxY : -offset,
                                           playing: source.playing && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            guard let movement else {
                if !source.playing || readingLine.maxY <= visibleTop { pauseGlide() }
                return
            }
            let proposed = clip.bounds.offsetBy(dx: 0, dy: movement * sign)
            follow.destination = clip.constrainBoundsRect(proposed).minY
            guard glide == nil else { return }
            glide = Task { @MainActor [weak self, weak scroll, weak clip] in
                while !Task.isCancelled, let self, let scroll, let clip {
                    guard !self.userScrolling, self.source.playing, self.view?.window?.firstResponder !== self.view else {
                        self.stopFollowing()
                        return
                    }
                    let offset = clip.bounds.minY
                    guard self.lastOffset.map({ abs(offset - $0) <= 1 }) == true else { self.stopFollowing(); return }
                    guard let step = self.follow.nextOffset(from: offset) else { self.glide = nil; return }
                    clip.scroll(to: NSPoint(x: clip.bounds.minX, y: step))
                    scroll.reflectScrolledClipView(clip)
                    self.lastOffset = clip.bounds.minY
                    try? await Task.sleep(nanoseconds: 16_666_667)
                }
            }
        }

        func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
            if let replacementString { clearHighlight(); document.replace(affectedCharRange, with: replacementString) }; return true
        }
        func textDidChange(_ notification: Notification) {
            guard let view else { return }; document.reconcile(view.string); editRevision &+= 1; dirty = true; height = nil
            source.changed(); view.invalidateIntrinsicContentSize(); updateHighlight()
            pending?.cancel(); let work = DispatchWorkItem { [weak self] in self?.flush(urgent: false) }; pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        }
        func textDidEndEditing(_ notification: Notification) {
            flush()
            if let view { refreshFilter(view) }
        }
        private func refreshFilter(_ view: NSTextView) {
            document.setFilter(source.filter)
            guard view.string != document.displayedText else { return }
            clearHighlight()
            view.textStorage?.setAttributedString(NSAttributedString(string: document.displayedText, attributes: attributes))
            height = nil
            view.invalidateIntrinsicContentSize()
            updateHighlight()
        }
        func flush(urgent: Bool = true) {
            pending?.cancel(); pending = nil
            guard dirty else { return }
            editRevision &+= 1
            let revision = editRevision
            let write = source.save(document.text, document.cues, urgent)
            Task { @MainActor [weak self] in
                let saved = await write.value
                guard let self, self.editRevision == revision else { return }
                self.dirty = !saved
            }
        }
        func detach() {
            flush()
            stopFollowing()
            for observer in scrollObservers { NotificationCenter.default.removeObserver(observer) }
            scrollObservers.removeAll()
            if let lifecycle { NotificationCenter.default.removeObserver(lifecycle) }
            lifecycle = nil
        }
    }
}
