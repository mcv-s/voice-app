import Foundation

enum ListeningProfile: String, CaseIterable, Identifiable, Sendable {
    case automatic, conversation, meeting, lecture, speakerphone, original
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var icon: String {
        switch self {
        case .automatic: return "waveform"
        case .conversation: return "person.2"
        case .meeting: return "person.3"
        case .lecture: return "person.wave.2"
        case .speakerphone: return "speaker.wave.2"
        case .original: return "mic"
        }
    }
    var detail: String {
        switch self {
        case .automatic: return "Uses the system microphone and adjusts caption levels to the room."
        case .conversation: return "Gentle level control for nearby voices."
        case .meeting: return "Listens in all directions where supported. Place the phone near the center of the table."
        case .lecture: return "Point the rear camera toward the presenter for directional pickup where supported."
        case .speakerphone: return "Uses Apple voice processing where available. It may suppress other speakers."
        case .original: return "Requests minimal system processing and leaves caption levels unchanged."
        }
    }

    static func saved(_ preferences: UserDefaults = .standard) -> Self {
        if let value = preferences.string(forKey: "listeningProfile"), let mode = Self(rawValue: value) { return mode }
        if let ambient = preferences.object(forKey: "ambientListening") as? Bool { return ambient ? .meeting : .conversation }
        return .automatic
    }
}

/// Consumer-side processing only. Keep the archival mono PCM independent.
/// Estimate the noise floor slowly during speech and follow quieter periods quickly.
struct SpeechLeveler {
    private var floor: Float = 0.0002
    private var gain: Float = 1
    private var lastX: Float = 0
    private var lastY: Float = 0
    private var release = 0

    mutating func process(_ input: [Float], mode: ListeningProfile) -> [Float] {
        guard mode != .original, mode != .speakerphone, !input.isEmpty else { return input }
        var samples = input
        for start in stride(from: 0, to: samples.count, by: 320) {
            let end = min(start + 320, samples.count)
            var energy: Float = 0
            for i in start..<end {
                let x = samples[i]
                let filtered = x - lastX + 0.975 * lastY
                lastX = x
                lastY = filtered
                samples[i] = filtered
                energy += filtered * filtered
            }
            let rms = sqrt(energy / Float(end - start))
            floor += (rms < floor ? 0.12 : 0.001) * (rms - floor)
            floor = min(0.012, max(0.00008, floor))
            if rms > floor * 2.2 { release = 12 }
            else if release > 0 { release -= 1 }
            let ceiling: Float
            switch mode {
            case .conversation: ceiling = 2
            case .meeting: ceiling = 6
            case .lecture: ceiling = 8
            default: ceiling = floor > 0.002 ? 2.5 : 5
            }
            let target = release > 0 ? min(ceiling, max(0.45, 0.065 / max(0.0001, rms))) : 0.8
            let next = gain + (target - gain) * (target < gain ? 0.7 : 0.16)
            let step = (next - gain) / Float(end - start)
            for i in start..<end {
                gain += step
                let value = samples[i] * gain
                let magnitude = abs(value)
                if magnitude > 0.8 {
                    let over = magnitude - 0.8
                    samples[i] = (value < 0 ? -1 : 1) * (0.8 + over / (1 + 5 * over))
                } else { samples[i] = value }
            }
            gain = next
        }
        return samples
    }
}
