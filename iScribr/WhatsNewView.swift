import SwiftUI

struct WhatsNewView: View {
    static let releaseBuild = 25
    @AppStorage("whatsNewPageBuild\(WhatsNewView.releaseBuild)") private var savedPage = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var featureFocused: Bool
    let finish: () -> Void

    private struct Feature {
        let title: String
        let detail: String
        let symbol: String
        let badge: String
        let color: Color
        let angle: Double
    }

    private let features = [
        Feature(title: "Downloads resume automatically", detail: "If your connection drops, completed model files are kept and downloads continue when it returns. If a server cannot resume a partial file, iScribr retries that file.", symbol: "arrow.down.circle", badge: "arrow.clockwise", color: .blue, angle: -6),
        Feature(title: "Background downloads", detail: "Model downloads can continue while you use another app or lock your iPhone. If you force quit iScribr, reopen it to resume unfinished downloads.", symbol: "display", badge: "arrow.down", color: .green, angle: 5),
        Feature(title: "Standard iPhone audio", detail: "New recordings and live transcription use standard iPhone microphone processing, and playback uses standard media mode. Older recordings keep their original audio levels.", symbol: "waveform", badge: "speaker.wave.2.fill", color: .orange, angle: 0)
    ]

    var body: some View {
        let index = min(max(savedPage, 0), features.count - 1)
        let feature = features[index]
        GeometryReader { geometry in
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("What’s New").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                        illustration(feature)
                            .frame(height: min(285, max(145, geometry.size.height * 0.34)))
                            .padding(.vertical, 8)
                        Text(feature.title).font(.title.bold())
                            .accessibilityAddTraits(.isHeader).accessibilityFocused($featureFocused)
                        Text(feature.detail).font(.body).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: 480, alignment: .leading)
                    .padding(.horizontal, 28).padding(.top, 28)
                    .frame(maxWidth: .infinity)
                }
                .id(index)
                VStack(spacing: 16) {
                    HStack(spacing: 6) {
                        ForEach(features.indices, id: \.self) { page in
                            Capsule().fill(page == index ? Color.primary : Color.secondary.opacity(0.3))
                                .frame(width: page == index ? 18 : 6, height: 6)
                        }
                    }.accessibilityElement(children: .ignore)
                        .accessibilityLabel("Page \(index + 1) of \(features.count)")
                    Button {
                        if index == features.count - 1 { finish() }
                        else {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { savedPage = index + 1 }
                        }
                    } label: {
                        Text(index == features.count - 1 ? "Done" : "Continue")
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 42)
                    }
                    .buttonStyle(.borderedProminent).buttonBorderShape(.roundedRectangle(radius: 16))
                    .tint(VoiceTheme.button)
                }.frame(maxWidth: 480).padding(.horizontal, 28).padding(.vertical, 16)
            }
        }
        .background(Color(uiColor: .systemBackground))
        .onChange(of: savedPage) { _ in featureFocused = true }
    }

    private func illustration(_ feature: Feature) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(LinearGradient(colors: [feature.color.opacity(0.08), feature.color.opacity(0.23)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            ForEach([125, 185, 245], id: \.self) { size in
                Circle().strokeBorder(feature.color.opacity(0.13)).frame(width: CGFloat(size), height: CGFloat(size))
            }
            Image(systemName: feature.symbol)
                .font(.system(size: 72, weight: .medium)).foregroundStyle(feature.color.gradient)
                .frame(width: 126, height: 120)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                .shadow(color: feature.color.opacity(0.17), radius: 14, y: 7)
                .rotationEffect(.degrees(feature.angle))
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: feature.badge).font(.headline.bold()).foregroundStyle(.white)
                        .frame(width: 42, height: 42).background(feature.color.gradient, in: Circle())
                        .offset(x: 10, y: 8)
                }
        }.clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous)).accessibilityHidden(true)
    }
}
