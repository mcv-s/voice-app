import SwiftUI

struct ProfanityFilterSetting: View {
    @AppStorage(ProfanityFilter.key) private var enabled = ProfanityFilter.defaultEnabled

    var body: some View {
        Toggle("Filter curse words", isOn: $enabled)
        Text(verbatim: "Replace common English swear words with **** in captions, transcripts, copies and text exports. Audio and original transcripts in your library and iCloud stay unchanged.")
            .font(.footnote).foregroundStyle(.secondary)
    }
}

struct FilteredText: View {
    private let text: String
    @AppStorage(ProfanityFilter.key) private var enabled = ProfanityFilter.defaultEnabled

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(verbatim: ProfanityFilter.apply(text, enabled: enabled))
    }
}

/// One preview per serial queue. Updates never enter the persisted job or iCloud.
@MainActor
final class TranscriptionPreview: ObservableObject {
    private(set) var id: UUID?
    private(set) var document = PreviewDocument()
    @Published private(set) var revision: UInt64 = 0
    private var lastListUpdate = -Double.infinity

    func reset() {
        id = nil
        document = PreviewDocument()
        lastListUpdate = -Double.infinity
        revision &+= 1
    }

    func receive(_ delta: PreviewDelta, for id: UUID, fraction: Double) -> Bool {
        if self.id != id { reset(); self.id = id }
        let old = document.revision
        document.apply(delta)
        if document.revision != old { revision &+= 1 }
        let now = ProcessInfo.processInfo.systemUptime
        guard fraction >= 0.98 || now - lastListUpdate >= 0.25 else { return false }
        lastListUpdate = now
        return true
    }
}

struct TranscriptionProgressView: View {
    @ObservedObject var preview: TranscriptionPreview
    let job: UploadJob
    let paused: Bool
    let backgroundStatus: String
    @State private var following = true
    @State private var dragging = false
    @State private var position = CaptionScrollTracker()
    private let bottomID = "transcription-bottom"

    var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Color.clear.frame(height: 0)
                            .background(GeometryReader { marker in
                                Color.clear.preference(key: TranscriptionScrollPosition.self, value: TranscriptionScrollMetrics(top: marker.frame(in: .named("transcription-page")).minY))
                            })
                        HStack {
                            Text(job.status == .paused ? "Transcription paused" : job.status == .queued ? (paused ? "Queue paused" : "Waiting in queue") : "Transcribing…").font(.title2.bold())
                            Spacer(); if job.status != .paused { ProgressView() }
                        }
                        PercentageBar(value: job.progress)
                        Text(job.model.title).font(.caption).foregroundColor(.secondary)
                        if !backgroundStatus.isEmpty { Text(backgroundStatus).font(.caption).foregroundColor(.secondary) }
                        Text(job.status == .paused ? "Resume from the last saved section." : AppLayout.isDesktop ? "You can leave this page. Transcription continues in the queue." : "Transcription continues in the background on supported iOS versions. Completed sections are saved, so an interrupted job resumes near where it stopped.")
                            .font(.callout).foregroundColor(.secondary)
                        if preview.id == job.id && (!preview.document.pages.isEmpty || !preview.document.draft.isEmpty) {
                            let document = preview.document
                            LazyVStack(alignment: .leading, spacing: 8) {
                                ForEach(document.pages.indices, id: \.self) { index in
                                    FilteredText(document.pages[index]).frame(maxWidth: .infinity, alignment: .leading)
                                }
                                if !document.draft.isEmpty { FilteredText(document.draft) }
                            }.font(.title2).lineSpacing(8).textSelection(.enabled)
                        } else if let text = job.message, !text.isEmpty {
                            FilteredText(text).font(.title2).lineSpacing(8).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else if job.status == .transcribing {
                            Text("Preparing audio…").foregroundColor(.secondary)
                        }
                        if job.status == .transcribing { GenerationContinuation() }
                        Color.clear.frame(height: 1).id(bottomID)
                            .background(GeometryReader { marker in
                                Color.clear.preference(key: TranscriptionScrollPosition.self, value: TranscriptionScrollMetrics(bottom: marker.frame(in: .named("transcription-page")).maxY))
                            })
                    }.padding(AppLayout.isDesktop ? 28 : 22).desktopReadingWidth(1180)
                }
                .coordinateSpace(name: "transcription-page")
                .simultaneousGesture(DragGesture().onChanged { _ in dragging = true }.onEnded { _ in dragging = false })
                .onPreferenceChange(TranscriptionScrollPosition.self) { metrics in
                    guard let top = metrics.top, let bottom = metrics.bottom else { return }
                    if let next = position.following(top: top, bottom: bottom, height: geometry.size.height,
                                                     dragging: dragging, current: following) {
                        following = next
                    }
                }
                .onChange(of: preview.revision) { _ in
                    guard preview.id == job.id, following, !dragging else { return }
                    DispatchQueue.main.async {
                        if following && !dragging { proxy.scrollTo(bottomID, anchor: .bottom) }
                    }
                }
            }
        }
    }
}

/// Store raw offsets outside observable state. Only crossing the follow
/// threshold should invalidate the list, not every pixel of a drag.
final class CaptionScrollTracker {
    private var previous: CGFloat?
    func following(top: CGFloat, bottom: CGFloat, height: CGFloat, dragging: Bool, current: Bool) -> Bool? {
        defer { previous = top }
        let scrolled = previous.map { abs(top - $0) > 1 } ?? false
        guard dragging || scrolled || !current else { return nil }
        let next = bottom <= height + 60
        return next == current ? nil : next
    }
}

struct TranscriptionScrollMetrics: Equatable {
    var top: CGFloat?
    var bottom: CGFloat?
}
struct TranscriptionScrollPosition: PreferenceKey {
    static var defaultValue = TranscriptionScrollMetrics()
    static func reduce(value: inout TranscriptionScrollMetrics, nextValue: () -> TranscriptionScrollMetrics) {
        let next = nextValue()
        if let top = next.top { value.top = top }
        if let bottom = next.bottom { value.bottom = bottom }
    }
}

/// An animated continuation below real output, without inventing placeholder words.
private struct GenerationContinuation: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var moving = false
    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                VoiceTheme.accent.opacity(0.14)
                LinearGradient(colors: [.clear, VoiceTheme.accent.opacity(0.45), .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: max(80, width * 0.4))
                    .offset(x: moving && !reduceMotion ? width : -width * 0.4)
                    .animation(reduceMotion ? nil : .linear(duration: 1.8).repeatForever(autoreverses: false), value: moving)
            }
            .mask(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach([0.94, 0.78, 0.46], id: \.self) { fraction in
                        RoundedRectangle(cornerRadius: 5).frame(width: width * fraction, height: 11)
                    }
                }.blur(radius: 1.5)
            }
        }.frame(height: 62).padding(.top, 8)
            .onAppear { moving = true }
            .accessibilityElement(children: .ignore).accessibilityLabel("Generating transcript")
    }
}
