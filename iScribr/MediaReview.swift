import AVKit
import SwiftUI

/// One expanding native text view. The enclosing page owns all scrolling.
struct TranscriptTextArea: View {
    let text: String
    let cues: [TranscriptCue]
    @ObservedObject var playback: MediaPlayback
    var editable = true
    var save: (String, [TranscriptCue], Bool) -> Task<Bool, Never>
    @AppStorage("captionSize") private var size = 36.0
    @AppStorage("transcriptFont") private var family = "system"
    @AppStorage("transcriptBold") private var bold = false
    @AppStorage("transcriptItalic") private var italic = false
    @AppStorage(ProfanityFilter.key) private var filter = ProfanityFilter.defaultEnabled
    @State private var layoutRevision = 0
    var body: some View {
        NativeTranscriptTextView(text: text, cues: cues, filter: filter, position: playback.position, playing: playback.playing, seekRevision: playback.seekRevision, editable: editable,
                                 style: TranscriptTextStyle(size: AppLayout.isDesktop ? min(26, size * 0.7) : size, family: family, bold: bold, italic: italic),
                                 layoutRevision: layoutRevision, layoutChanged: { layoutRevision += 1 }, save: save)
    }
}

private struct TranscriptTextStyle: Equatable {
    var size: Double
    var family: String
    var bold: Bool
    var italic: Bool
    var attributes: [NSAttributedString.Key: Any] {
        let design: UIFontDescriptor.SystemDesign = family == "rounded" ? .rounded : family == "serif" ? .serif : family == "monospaced" ? .monospaced : .default
        let base = UIFont.systemFont(ofSize: size, weight: bold ? .bold : .medium)
        var descriptor = base.fontDescriptor.withDesign(design) ?? base.fontDescriptor
        if italic { descriptor = descriptor.withSymbolicTraits(descriptor.symbolicTraits.union(.traitItalic)) ?? descriptor }
        let paragraph = NSMutableParagraphStyle(); paragraph.lineSpacing = 8; paragraph.paragraphSpacing = 6
        return [.font: UIFont(descriptor: descriptor, size: size), .foregroundColor: UIColor.label, .paragraphStyle: paragraph]
    }
}

private struct NativeTranscriptTextView: UIViewRepresentable {
    let text: String
    let cues: [TranscriptCue]
    let filter: Bool
    let position: Double
    let playing: Bool
    let seekRevision: Int
    let editable: Bool
    let style: TranscriptTextStyle
    let layoutRevision: Int
    let layoutChanged: () -> Void
    let save: (String, [TranscriptCue], Bool) -> Task<Bool, Never>
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: true)
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: 8, left: 0, bottom: 24, right: 0)
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = false
        view.showsVerticalScrollIndicator = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.isFindInteractionEnabled = true
        view.accessibilityLabel = "Transcript"
        view.accessibilityHint = "Editable text. Changes are saved automatically."
        context.coordinator.attach(view)
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) { context.coordinator.update(self, view: view) }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        return context.coordinator.fittingSize(width: width, view: uiView)
    }
    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) { coordinator.detach() }

    final class Coordinator: NSObject, UITextViewDelegate {
        private var source: NativeTranscriptTextView
        private var document: TranscriptDocument
        private weak var view: UITextView?
        private var highlight: NSRange?
        private var changingPlaybackHighlight = false
        private var highlightGeometry: (width: CGFloat, rect: CGRect)?
        private weak var page: UIScrollView?
        private var follow = TranscriptScrollFollow()
        private var glide: Task<Void, Never>?
        private var lastOffset: CGFloat?
        private var pendingSave: DispatchWorkItem?
        private var dirty = false
        private var editRevision: UInt64 = 0
        private var lifecycle: NSObjectProtocol?
        private var measuredWidth: CGFloat = 0
        private var measuredHeight: CGFloat?
        init(_ source: NativeTranscriptTextView) {
            self.source = source; document = TranscriptDocument(text: source.text, cues: source.cues, filter: source.filter)
        }
        func attach(_ view: UITextView) {
            self.view = view
            view.attributedText = NSAttributedString(string: document.displayedText, attributes: source.style.attributes)
            view.typingAttributes = source.style.attributes
            view.isEditable = source.editable
            updateHighlight()
            lifecycle = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.flush() }
        }
        func update(_ next: NativeTranscriptTextView, view: UITextView) {
            let changedSource = next.text != source.text || next.cues != source.cues
            let changedStyle = next.style != source.style
            let changedLayout = next.layoutRevision != source.layoutRevision
            if next.seekRevision != source.seekRevision || next.position < source.position || changedSource && next.text != document.text {
                stopFollowing()
            }
            if next.editable != source.editable { view.isEditable = next.editable }
            let filterChanged = source.filter != next.filter
            source = next
            if changedSource, !dirty, next.text != document.text {
                pendingSave?.cancel(); dirty = false
                document = TranscriptDocument(text: next.text, cues: next.cues, filter: next.filter)
                clearHighlight()
                view.attributedText = NSAttributedString(string: document.displayedText, attributes: next.style.attributes)
                measuredHeight = nil
            } else if changedSource, !dirty {
                document.updateCues(next.cues)
            }
            if filterChanged { refreshFilter(view) }
            if changedStyle {
                clearHighlight()
                view.textStorage.setAttributes(next.style.attributes, range: NSRange(location: 0, length: view.textStorage.length))
                measuredHeight = nil
            }
            if changedStyle || changedSource { view.typingAttributes = next.style.attributes }
            if changedStyle || changedLayout { highlightGeometry = nil }
            updateHighlight()
            if changedLayout { keepCaretVisible() }
            updateFollow()
        }
        func fittingSize(width: CGFloat, view: UITextView) -> CGSize {
            if measuredWidth != width || measuredHeight == nil {
                measuredWidth = width
                measuredHeight = ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
            }
            return CGSize(width: width, height: max(40, measuredHeight ?? 40))
        }
        private func clearHighlight() {
            if let view, let highlight, NSMaxRange(highlight) <= view.textStorage.length {
                view.textStorage.removeAttribute(.backgroundColor, range: highlight)
            }
            highlightGeometry = nil
            highlight = nil
        }
        private func updateHighlight() {
            let next = document.activeRange(at: source.position)
            guard next != highlight, let view else { return }
            let storage = view.textStorage
            changingPlaybackHighlight = true
            defer { changingPlaybackHighlight = false }
            storage.beginEditing()
            clearHighlight()
            if let next, NSMaxRange(next) <= storage.length {
                storage.addAttribute(.backgroundColor, value: UIColor(VoiceTheme.accent).withAlphaComponent(0.2), range: next)
                highlight = next
            }
            storage.endEditing()
            view.typingAttributes = source.style.attributes
        }

        private func scrollView(containing view: UITextView) -> UIScrollView? {
            var ancestor = view.superview
            while let current = ancestor {
                if let scroll = current as? UIScrollView, scroll.isScrollEnabled { return scroll }
                ancestor = current.superview
            }
            return nil
        }

        @objc private func pagePanned() { stopFollowing() }

        private func stopFollowing() {
            follow.reset()
            pauseGlide()
        }

        private func pauseGlide() {
            follow.hold()
            glide?.cancel()
            glide = nil
        }

        private func updateFollow() {
            guard let view, let scroll = scrollView(containing: view) else { return }
            if page !== scroll {
                page?.panGestureRecognizer.removeTarget(self, action: #selector(pagePanned))
                page = scroll
                scroll.panGestureRecognizer.addTarget(self, action: #selector(pagePanned))
                lastOffset = nil
                stopFollowing()
            }
            let offset = scroll.contentOffset.y
            if scroll.isTracking || scroll.isDragging || scroll.isDecelerating || view.isFirstResponder ||
                lastOffset.map({ abs(offset - $0) > 1 }) == true {
                lastOffset = offset
                stopFollowing()
                return
            }
            lastOffset = offset
            guard let highlight else { pauseGlide(); return }
            if highlightGeometry?.width != view.bounds.width {
                guard let start = view.position(from: view.beginningOfDocument, offset: highlight.location),
                      let end = view.position(from: start, offset: highlight.length),
                      let range = view.textRange(from: start, to: end) else { pauseGlide(); return }
                let rect = view.firstRect(for: range)
                if rect.width > 0, rect.height > 0, rect.minX.isFinite, rect.minY.isFinite {
                    highlightGeometry = (view.bounds.width, rect)
                }
            }
            guard let geometry = highlightGeometry else { pauseGlide(); return }
            let line = view.convert(geometry.rect, to: scroll)
            let inset = scroll.adjustedContentInset
            let visibleTop = offset + inset.top
            let visibleBottom = offset + scroll.bounds.height - inset.bottom
            let movement = follow.movement(lineTop: line.minY, lineBottom: line.maxY, top: visibleTop, bottom: visibleBottom,
                                           playing: source.playing && !UIAccessibility.isReduceMotionEnabled)
            guard let movement else {
                if !source.playing || line.maxY <= visibleTop { pauseGlide() }
                return
            }
            let limit = max(-inset.top, scroll.contentSize.height - scroll.bounds.height + inset.bottom)
            follow.destination = min(limit, max(-inset.top, offset + movement))
            guard glide == nil else { return }
            glide = Task { @MainActor [weak self, weak scroll] in
                while !Task.isCancelled, let self, let scroll {
                    guard !scroll.isTracking, !scroll.isDragging, !scroll.isDecelerating,
                          self.view?.isFirstResponder == false, self.source.playing else { self.stopFollowing(); return }
                    let offset = scroll.contentOffset.y
                    guard self.lastOffset.map({ abs(offset - $0) <= 1 }) == true else { self.stopFollowing(); return }
                    guard let step = self.follow.nextOffset(from: offset) else { self.glide = nil; return }
                    scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: step), animated: false)
                    self.lastOffset = scroll.contentOffset.y
                    try? await Task.sleep(nanoseconds: 16_666_667)
                }
            }
        }
        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            clearHighlight()
            document.replace(range, with: text)
            return true
        }
        func textViewDidChange(_ textView: UITextView) {
            document.reconcile(textView.text)
            editRevision &+= 1; dirty = true; updateHighlight()
            measuredHeight = nil
            textView.invalidateIntrinsicContentSize()
            source.layoutChanged()
            keepCaretVisible()
            pendingSave?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.flush(urgent: false) }
            pendingSave = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        }
        func textViewDidEndEditing(_ textView: UITextView) {
            flush()
            refreshFilter(textView)
        }
        private func refreshFilter(_ view: UITextView) {
            document.setFilter(source.filter)
            guard view.text != document.displayedText else { return }
            clearHighlight()
            view.attributedText = NSAttributedString(string: document.displayedText, attributes: source.style.attributes)
            measuredHeight = nil
            view.invalidateIntrinsicContentSize()
            updateHighlight()
        }
        func textViewDidChangeSelection(_ textView: UITextView) {
            if !changingPlaybackHighlight { keepCaretVisible() }
        }
        private func keepCaretVisible() {
            DispatchQueue.main.async { [weak self] in
                guard let view = self?.view, view.isFirstResponder, let selection = view.selectedTextRange, selection.isEmpty else { return }
                var ancestor = view.superview
                while let current = ancestor {
                    if let scroll = current as? UIScrollView, scroll.isScrollEnabled {
                        guard !scroll.isDragging, !scroll.isDecelerating else { return }
                        scroll.layoutIfNeeded()
                        let caret = view.caretRect(for: selection.end).insetBy(dx: 0, dy: -18)
                        scroll.scrollRectToVisible(view.convert(caret, to: scroll), animated: false)
                        return
                    }
                    ancestor = current.superview
                }
            }
        }
        func flush(urgent: Bool = true) {
            pendingSave?.cancel(); pendingSave = nil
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
            page?.panGestureRecognizer.removeTarget(self, action: #selector(pagePanned))
            if let lifecycle { NotificationCenter.default.removeObserver(lifecycle) }
            lifecycle = nil
        }
    }
}
