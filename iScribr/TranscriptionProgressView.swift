import SwiftUI

struct TranscriptionProgressView: View {
    let job: UploadJob
    let paused: Bool
    let backgroundStatus: String
    @State private var following = true
    @State private var dragging = false
    @State private var previousTop: CGFloat?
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
                        if let text = job.message, !text.isEmpty {
                            Text(text).font(.title2).lineSpacing(8).textSelection(.enabled)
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
                    let scrolled = previousTop.map { abs(top - $0) > 1 } ?? false
                    if dragging || scrolled || !following { following = bottom <= geometry.size.height + 60 }
                    previousTop = top
                }
                .onChange(of: job.message) { _ in
                    guard following, !dragging else { return }
                    DispatchQueue.main.async { proxy.scrollTo(bottomID, anchor: .bottom) }
                }
            }
        }
    }
}

private struct TranscriptionScrollMetrics: Equatable {
    var top: CGFloat?
    var bottom: CGFloat?
}
private struct TranscriptionScrollPosition: PreferenceKey {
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
