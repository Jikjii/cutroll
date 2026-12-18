import Foundation

actor V2SfxEngine {
    static let shared = V2SfxEngine()
    static let mixGain: Float = 0.251189  // -12 dB relative to unity voice
    private static let rate = 44_100
    private let directory: URL

    init(directory: URL = URL.cachesDirectory.appending(path: "CutRollV2SFX")) {
        self.directory = directory
    }

    func url(for cue: SfxCue) -> URL? {
        let ms: Int
        switch cue {
        case .none: return nil
        case .whoosh: ms = 220
        case .pop: ms = 90
        case .riser: ms = 450
        case .vineBoom: ms = 550
        case .cameraShutter: ms = 140
        case .chime: ms = 380
        }
        let file = directory.appending(path: cue.rawValue + ".wav")
        let count = Self.rate * ms / 1000
        if (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) == 44 + 2 * count {
            return file
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Self.wav(cue, count: count).write(to: file, options: .atomic)
            return file
        } catch { return nil }
    }

    private static func wav(_ cue: SfxCue, count: Int) -> Data {
        let tau = 2 * Double.pi
        var seed: UInt32 = 0xC017
        var low = 0.0, high = 0.0, phase = 0.0
        var samples: [Double] = []
        samples.reserveCapacity(count)
        for i in 0..<count {
            let t = Double(i) / Double(rate)
            let u = Double(i) / Double(count - 1)
            seed = 1664525 &* seed &+ 1013904223
            let noise = Double(seed) / Double(UInt32.max) * 2 - 1
            let sample: Double
            switch cue {
            case .whoosh, .riser:
                // Subtract two one-pole low passes to sweep a band of noise.
                let hz = cue == .whoosh ? 3600 - 3200 * u : 220 * pow(16, u)
                low += (1 - exp(-tau * hz * 0.55 / Double(rate))) * (noise - low)
                high += (1 - exp(-tau * hz * 1.6 / Double(rate))) * (noise - high)
                phase += tau * hz / Double(rate)
                sample = cue == .whoosh
                    ? (high - low) * pow(sin(.pi * u), 2)
                    : (high - low + 0.13 * sin(phase)) * u * u
            case .pop:
                phase += tau * (240 + 990 * exp(-55 * t)) / Double(rate)
                sample = sin(phase) * exp(-38 * t)
            case .vineBoom:
                phase += tau * (55 + 125 * exp(-75 * t)) / Double(rate)
                sample = (sin(phase) + 0.18 * sin(phase * 2)) * exp(-8 * t)
            case .cameraShutter:
                let elapsed = t < 0.064 ? t : t - 0.064
                let click = noise + 0.65 * sin(tau * (t < 0.064 ? 1950 : 1240) * elapsed)
                sample = click * exp(-92 * elapsed)
            case .chime:
                let chord = sin(tau * 660 * t) + 0.63 * sin(tau * 825 * t) + 0.42 * sin(tau * 990 * t)
                sample = chord * exp(-9 * t) + 0.2 * sin(tau * 1980 * t) * exp(-21 * t)
            case .none: sample = 0
            }
            let edge = min(1, t / 0.0015, Double(count - 1 - i) / (0.012 * Double(rate)))
            samples.append(sample * edge)
        }

        var data = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        append(UInt32(36 + count * 2))
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1)) // linear PCM
        append(UInt16(1))
        append(UInt32(rate))
        append(UInt32(rate * 2))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(UInt32(count * 2))
        let peak = samples.reduce(0.001) { max($0, abs($1)) }
        for sample in samples { append(Int16((sample / peak * 31_000).rounded())) }
        return data
    }
}
