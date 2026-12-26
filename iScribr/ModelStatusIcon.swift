import Combine
import UniformTypeIdentifiers
import SwiftUI

/// The same download/use symbols on iPhone and Mac, in every model picker.
struct ModelStatusIcon: View {
    let model: CaptionModel
    let selected: Bool
    var installed: Bool? = nil
    private var downloaded: Bool { installed ?? ModelCatalog.installed(model) }
    private var inUse: Bool { selected && downloaded }
    var body: some View {
        Image(systemName: inUse ? "checkmark.circle.fill" : downloaded ? "arrow.down.circle.fill" : "arrow.down.circle")
            .overlay(alignment: .bottomTrailing) {
                if model.isLinked {
                    Image(systemName: "link")
                        .font(.system(size: 9, weight: .semibold))
                        .padding(2)
                        .background(.background, in: Circle())
                        .offset(x: 4, y: 3)
                        .accessibilityHidden(true)
                }
            }
            .foregroundColor(inUse ? VoiceTheme.accent : .secondary)
    }
}

struct PercentageBar: View {
    let value: Double
    var body: some View {
        let fraction = value.isFinite ? min(1, max(0, value)) : 0
        let percent = Int((fraction * 100).rounded(.down))
        HStack(spacing: 10) {
            Text("\(percent)%")
                .font(.caption.monospacedDigit())
                .frame(minWidth: 38, alignment: .leading)
                .accessibilityHidden(true)
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .tint(VoiceTheme.accent)
                .accessibilityLabel("Progress")
                .accessibilityValue("\(percent) percent")
        }
    }
}

struct GraniteAcceleration: View {
    @ObservedObject var library: ModelLibrary
    @ObservedObject private var calibration = InferenceCalibration.shared
    @State private var summary = ""

    var body: some View {
        if ModelCatalog.supportsGraniteEncoder && ModelCatalog.installed(.graniteTurbo) {
            VStack(alignment: .leading, spacing: 6) {
                if ModelCatalog.neuralEngineInstalled(.graniteTurbo) {
                    Label("Core ML installed", systemImage: "cpu")
                    Text(calibration.running ? "Comparing inference speeds…" : summary)
                        .font(.caption).foregroundStyle(.secondary)
                        .task(id: calibration.running) {
                            guard !calibration.running else { return }
                            let hardware = await HardwareMonitor.snapshot()
                            summary = await InferenceCoordinator.shared.graniteSummary(on: hardware)
                        }
                } else if let fraction = library.graniteProgress {
                    #if os(iOS)
                    HStack {
                        PercentageBar(value: fraction)
                        Button("Cancel") { BackgroundModelDownloads.shared.cancel(.graniteTurbo, neural: true) }
                    }
                    #else
                    ProgressView("Downloading Core ML…")
                    #endif
                } else {
                    Button("Download Core ML acceleration (692 MB)") { library.installGraniteEncoder() }
                    Text("Optional for file transcription. The CPU model stays available.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.buttonStyle(.borderless)
        }
    }
}

struct ModelDownloadState: View {
    @ObservedObject var library: ModelLibrary
    let model: CaptionModel
    var body: some View {
        if library.downloading == model {
            VStack(alignment: .leading, spacing: 6) {
                Text(library.message).font(.caption).foregroundStyle(.secondary)
                HStack {
                    PercentageBar(value: library.progress)
                    cancel
                }
            }
        } else if let index = library.queued.firstIndex(of: model) {
            HStack {
                Text("Queued · \(index + 1)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                cancel
            }
        }
    }
    private var cancel: some View {
        Button { library.cancelDownload(model) } label: {
            Image(systemName: "xmark.circle").frame(width: 34, height: 34).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(library.downloading == model ? "Cancel download" : "Remove queued download")
    }
}

struct VoxNexusImport: View {
    @ObservedObject var library: ModelLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var picking = false
    @State private var importing = false
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Import VoxNexus").font(.title2.bold())
            Text("Request access from the publisher. Save encoder.onnx, decoder.onnx, joiner.onnx and tokens.txt from the English int8 folder together in one folder.")
            if let spec = CaptionModel.voxNexus.spec, let revision = spec.files.first?.url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent {
                Link("Open model and license", destination: spec.source)
                Link("Open int8 files", destination: spec.source.appendingPathComponent("tree/\(revision)/int8"))
            }
            if let issue { Text(issue).foregroundStyle(.secondary) }
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                if importing { ProgressView() }
                Button("Choose folder") { picking = true }.buttonStyle(.borderedProminent)
            }.disabled(importing)
        }
        .padding(24)
        .frame(maxWidth: 440)
        .interactiveDismissDisabled(importing)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            Task { @MainActor in
                importing = true
                defer { importing = false }
                do {
                    try await library.importVoxNexus(from: result.get())
                    dismiss()
                } catch { issue = error.localizedDescription }
            }
        }
    }
}

struct ModelAction: View {
    @ObservedObject var library: ModelLibrary
    let model: CaptionModel
    let selected: Bool
    var available = true
    var installed: Bool? = nil
    var selectsMissingModel = false
    let action: () -> Void
    @State private var importing = false

    var body: some View {
        VStack(spacing: 2) {
            Button {
                if model == .voxNexus && !selectsMissingModel && !ModelCatalog.installed(model) { importing = true }
                else { action() }
            } label: {
                Group {
                    if library.downloading == model { ProgressView().controlSize(.small) }
                    else { ModelStatusIcon(model: model, selected: selected, installed: installed).font(.title2) }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .sheet(isPresented: $importing) { VoxNexusImport(library: library) }
            .disabled(!available || !model.isSupported || library.isPending(model))
            .accessibilityLabel(selected ? "Selected model" : (installed ?? ModelCatalog.installed(model)) || selectsMissingModel ? "Use model" : model == .voxNexus ? "Import model" : "Download model")
            Text(model.sizeLabel).font(.caption2).foregroundStyle(.secondary)
        }.frame(width: 56)
    }
}

struct ModelSortMenu: View {
    @Binding var sort: ModelLibrarySort

    var body: some View {
        Menu {
            Picker("Sort by", selection: $sort) {
                ForEach(ModelLibrarySort.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
        }
        .accessibilityLabel("Sort models")
        .accessibilityValue(sort.title)
    }
}

struct ModelRatingsBanner: View {
    var body: some View {
        Label("Speed and accuracy figures come from published tests on other devices. Results can vary with your device and audio.", systemImage: "info.circle")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }
}

struct ModelLibraryRows<Row: View>: View {
    let models: [CaptionModel]
    let sort: ModelLibrarySort?
    let selection: CaptionModel?
    @ViewBuilder let row: (CaptionModel) -> Row

    var body: some View {
        let groups = ModelGroups(models, sort: sort, selection: selection)
        if !groups.using.isEmpty { Section("Using") { ForEach(groups.using, content: row) } }
        if !groups.downloaded.isEmpty { Section("Downloaded") { ForEach(groups.downloaded, content: row) } }
        if !groups.available.isEmpty { Section("Not downloaded") { ForEach(groups.available, content: row) } }
    }
}

struct ModelRatingOptions: View {
    @AppStorage("simpleModelRatings") private var simple = true

    var body: some View {
        Menu {
            Toggle("Simple ratings", isOn: $simple)
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("Rating options")
    }
}

struct ModelRatings: View {
    let model: CaptionModel
    @AppStorage("simpleModelRatings") private var simple = true

    var body: some View {
        let quality = simple ? model.accuracy : model.wordErrorRate
        let speed = simple ? model.speedRank : model.firstTokenLatency
        HStack(spacing: 12) {
            if let quality {
                let scope = model.benchmarkScope.map { " · " + $0 } ?? ""
                Text(quality + (simple ? " accuracy" : " WER") + scope)
            }
            if let speed { Text(simple ? speed + " fastest" : "First token " + speed) }
            if quality == nil && speed == nil { Text("Benchmarks unavailable") }
        }.font(.caption).foregroundStyle(.secondary)
    }
}

@MainActor
private final class ModelRatingSync: ObservableObject {
    static let shared = ModelRatingSync()

    private static let ratingPrefix = "personalModelRating-"
    private static let importedPrefix = "imported-"
    private static let migrationKey = "didImportPersonalModelRatingsIntoICloud"
    private let cloud = NSUbiquitousKeyValueStore.default
    private var observer: AnyCancellable?
    @Published private var values: [String: Int] = [:]

    let hasLocalCloudStore: Bool

    private init() {
        hasLocalCloudStore = cloud.synchronize()
        observer = NotificationCenter.default.publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: cloud)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reload() }
        if hasLocalCloudStore { importLocalRatings() }
        reload()
    }

    func rating(for key: String) -> Int? {
        values[key] ?? values[Self.importedPrefix + key]
    }

    func setRating(_ rating: Int, for key: String) {
        // Store zero as an explicit clear so an imported rating cannot reappear.
        cloud.set(Int64(rating), forKey: key)
        values[key] = rating
    }

    private func reload() {
        values = cloud.dictionaryRepresentation.compactMapValues { raw in
            guard let rating = raw as? Int, (0...5).contains(rating) else { return nil }
            return rating
        }
    }

    private func importLocalRatings() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.migrationKey) else { return }
        for (key, raw) in defaults.dictionaryRepresentation() where key.hasPrefix(Self.ratingPrefix) {
            guard let rating = raw as? Int, (1...5).contains(rating) else { continue }
            let importedKey = Self.importedPrefix + key
            // An initial iCloud download may still be in progress. Imported values use
            // a fallback key so existing cloud ratings and explicit clears take precedence.
            if cloud.object(forKey: key) == nil, cloud.object(forKey: importedKey) == nil {
                cloud.set(Int64(rating), forKey: importedKey)
            }
        }
        defaults.set(true, forKey: Self.migrationKey)
    }
}

struct PersonalModelRating: View {
    @ObservedObject private var sync = ModelRatingSync.shared
    @AppStorage private var localRating: Int
    private let key: String
    private let editable: Bool
    private var rating: Int { sync.rating(for: key) ?? localRating }

    init(model: CaptionModel, editable: Bool = false) {
        let key = model.personalRatingKey
        self.key = key
        _localRating = AppStorage(wrappedValue: 0, key)
        self.editable = editable
    }

    var body: some View {
        if editable {
            HStack(spacing: 0) {
                ForEach(1...5, id: \.self) { value in
                    Button {
                        let updatedRating = value == rating ? 0 : value
                        if !sync.hasLocalCloudStore { localRating = updatedRating }
                        sync.setRating(updatedRating, for: key)
                    } label: {
                        Image(systemName: value <= rating ? "star.fill" : "star")
                            .font(.title2)
                            .foregroundColor(value <= rating ? VoiceTheme.accent : .secondary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(value == 1 ? "1 star" : "\(value) stars")
                    .accessibilityHint(rating == value ? "Activate again to clear the rating." : "")
                    .accessibilityAddTraits(rating == value ? .isSelected : [])
                }
            }
            .frame(maxWidth: 240)
            .buttonStyle(.borderless)
        } else if rating > 0 {
            HStack(spacing: 3) {
                ForEach(1...5, id: \.self) { value in
                    Image(systemName: value <= rating ? "star.fill" : "star")
                }
            }
            .font(.caption)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Rating")
            .accessibilityValue("\(rating) out of 5")
        }
    }
}

struct ModelScoreDetail: View {
    let model: CaptionModel
    @AppStorage("simpleModelRatings") private var simple = true

    var body: some View {
        let quality = simple ? model.accuracy : model.wordErrorRate
        let qualityLabel = simple ? "Accuracy" : "Word error rate"
        let speed = simple ? model.speedRank : model.firstTokenLatency
        let speedLabel = simple ? "Speed" : "First token"
        if let quality, let source = model.benchmarkSource {
            Link(destination: source) { LabeledContent(model.benchmarkScope.map { qualityLabel + " · " + $0 } ?? qualityLabel, value: quality) }
        } else {
            LabeledContent(qualityLabel, value: "Unavailable")
        }
        if let speed {
            Link(destination: CaptionModel.firstTokenBenchmark) { LabeledContent(speedLabel, value: simple ? speed + " fastest in iScribr" : speed) }
        } else {
            LabeledContent(speedLabel, value: "Unavailable")
        }
    }
}

struct ModelBenchmarkInfo: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Form {
            Section("Simple ratings") {
                Text("Simple ratings show English accuracy and speed rank. Speed ranks the iScribr models with comparable published first-token measurements, quickest first. Models with the same result share a rank. Turn off Simple ratings in the Models menu to see word error rate and first-token time.")
            }
            Section("Accuracy") {
                Text("Accuracy is 100% minus published English word error rate (WER). WER counts words that were added, missed, or substituted. A lower WER gives a higher accuracy score.")
            }
            Section("First token") {
                Text("Time to produce the first piece of text after receiving one second of audio. Lower is quicker. These reference measurements come from a MacBook Pro with M3 and describe how soon text starts appearing.")
                Link("First-token latency benchmark", destination: CaptionModel.firstTokenBenchmark)
            }
            Section {
                Text("Scores describe the tested reference models. When a score comes from a narrower test, its dataset is shown beside it. Models without comparable first-token results have no speed rank.")
                Link("Open ASR Leaderboard", destination: CaptionModel.benchmarkOverview)
            }
        }.navigationTitle("Model ratings")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
}
