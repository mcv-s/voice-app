import Foundation

/// Granite Speech 5.0, 16 kHz mono. The model expects pairs of log-mel and delta frames.
enum GraniteFeatures {
    static let capacity = 1024
    static let width = 320
    private static let window = (0..<400).map { Float(0.5 - 0.5 * cos(Double($0) * .pi / 200)) }
    private static let cosine = (0..<256).map { Float(cos(Double($0) * .pi / 256)) }
    private static let sine = (0..<256).map { Float(-sin(Double($0) * .pi / 256)) }
    private static let reversed = (0..<512).map { index in
        (0..<9).reduce(0) { ($0 << 1) | ((index >> $1) & 1) }
    }
    private static let filters: [[(Int, Float)]] = {
        // Torchaudio HTK bins, no area normalization.
        let top = 2595 * log10(1.0 + 8000.0 / 700)
        let hz = (0...81).map { 700 * (pow(10.0, top * Double($0) / (81 * 2595)) - 1) }
        return (0..<80).map { m in
            let a = hz[m], b = hz[m + 1], c = hz[m + 2]
            var weights: [(Int, Float)] = []
            for k in 0...256 {
                let f = Double(k) * 31.25
                if f > a && f < c { weights.append((k, Float(min((f - a) / (b - a), (c - f) / (c - b))))) }
            }
            return weights
        }
    }()

    static func extract(_ samples: [Float]) throws -> [Float] {
        let pairs = (samples.count / 160 + 1) / 2
        guard pairs >= 4 else { return [] }
        guard pairs <= capacity else { throw CaptionError.message("Granite audio window is too long.") }
        let count = pairs * 2
        let length = max(samples.count, (count - 1) * 160 + 1)
        var values = [Float](repeating: 0, count: pairs * width)
        var real = [Float](repeating: 0, count: 512), imaginary = real
        var power = [Float](repeating: 0, count: 257)
        var peak: Float = -10
        for frame in 0..<count {
            if frame.isMultiple(of: 32) { try Task.checkCancellation() }
            // Centered, periodic Hann with reflection at the waveform boundaries.
            for i in 0..<512 {
                let j = reversed[i]
                imaginary[j] = 0
                guard (56..<456).contains(i) else { real[j] = 0; continue }
                let index = abs(frame * 160 + i - 256)
                let k = index < length ? index : 2 * length - 2 - index
                real[j] = k < samples.count ? samples[k] * window[i - 56] : 0
            }
            var half = 1
            while half < 512 {
                let step = 256 / half
                for start in stride(from: 0, to: 512, by: half * 2) {
                    for j in 0..<half {
                        let a = start + j, b = a + half
                        let c = cosine[j * step], s = sine[j * step]
                        let r = real[b] * c - imaginary[b] * s
                        let i = real[b] * s + imaginary[b] * c
                        real[b] = real[a] - r
                        imaginary[b] = imaginary[a] - i
                        real[a] += r
                        imaginary[a] += i
                    }
                }
                half *= 2
            }
            for k in power.indices { power[k] = real[k] * real[k] + imaginary[k] * imaginary[k] }
            for m in 0..<80 {
                var energy: Float = 0
                for (k, weight) in filters[m] { energy += weight * power[k] }
                let value = log10(max(energy, 1e-10))
                peak = max(peak, value)
                values[frame * 160 + m] = value
            }
        }
        for frame in 0..<count {
            for m in 0..<80 {
                let i = frame * 160 + m
                values[i] = max(peak - 8, values[i]) / 4 + 1
            }
        }
        for frame in 0..<count {
            let left = max(0, frame - 1) * 160, right = min(count - 1, frame + 1) * 160
            for m in 0..<80 {
                values[frame * 160 + 80 + m] = (values[right + m] - values[left + m]) * 0.5
            }
        }
        return values
    }
}
