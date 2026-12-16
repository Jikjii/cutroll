import Foundation

/// Deterministic synthetic "speech" + noise generator that writes 16-bit PCM WAV
/// fixtures at test time (no binary fixtures checked into the repo).
enum SyntheticAudioFixture {
    /// A voiced burst: 180 Hz fundamental + 2 harmonics, 5 ms linear edge ramps.
    struct Burst {
        let startMs: Int
        let endMs: Int
        let amplitude: Float
    }

    /// White (uniform) noise with amplitude `amplitude` over [startMs, endMs).
    struct NoiseBed {
        let startMs: Int
        let endMs: Int
        let amplitude: Float
    }

    static func render(
        durationMs: Int,
        sampleRate: Int = 16_000,
        bursts: [Burst],
        noise: [NoiseBed],
        seed: UInt64 = 42
    ) -> [Float] {
        let count = sampleRate * durationMs / 1000
        var samples = [Float](repeating: 0, count: count)
        let sr = Double(sampleRate)

        for burst in bursts {
            let a = max(0, sampleRate * burst.startMs / 1000)
            let b = min(count, sampleRate * burst.endMs / 1000)
            guard b > a else { continue }
            let ramp = max(1, sampleRate * 5 / 1000)
            for i in a..<b {
                let t = Double(i) / sr
                var v = 0.5 * sin(2 * .pi * 180 * t)
                v += 0.25 * sin(2 * .pi * 360 * t)
                v += 0.12 * sin(2 * .pi * 540 * t)
                var envelope = 1.0
                if i - a < ramp { envelope = Double(i - a) / Double(ramp) }
                if b - 1 - i < ramp { envelope = min(envelope, Double(b - 1 - i) / Double(ramp)) }
                samples[i] += Float(v * envelope) * burst.amplitude
            }
        }

        var rng = SplitMix64(seed: seed)
        for bed in noise {
            let a = max(0, sampleRate * bed.startMs / 1000)
            let b = min(count, sampleRate * bed.endMs / 1000)
            guard b > a else { continue }
            for i in a..<b {
                samples[i] += rng.nextUniform() * bed.amplitude
            }
        }

        // Clip + quantize exactly like the WAV writer will.
        return samples.map { (max(-1, min(1, $0)) * 32767).rounded() / 32767 }
    }

    static func writeWAV(_ samples: [Float], sampleRate: Int = 16_000, to url: URL) throws {
        var data = Data()
        let byteRate = UInt32(sampleRate * 2)
        let dataSize = UInt32(samples.count * 2)

        data.append(contentsOf: Array("RIFF".utf8))
        data.appendLE(UInt32(36) + dataSize)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        data.appendLE(UInt32(16))          // PCM fmt chunk size
        data.appendLE(UInt16(1))           // PCM
        data.appendLE(UInt16(1))           // mono
        data.appendLE(UInt32(sampleRate))
        data.appendLE(byteRate)
        data.appendLE(UInt16(2))           // block align
        data.appendLE(UInt16(16))          // bits per sample
        data.append(contentsOf: Array("data".utf8))
        data.appendLE(dataSize)
        data.reserveCapacity(data.count + samples.count * 2)
        for sample in samples {
            let value = Int16(max(-32767, min(32767, (sample * 32767).rounded())))
            data.appendLE(UInt16(bitPattern: value))
        }
        try data.write(to: url, options: .atomic)
    }

    static func temporaryURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("cutroll-tests-\(name)-\(UUID().uuidString).wav")
    }
}

struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in [-1, 1).
    mutating func nextUniform() -> Float {
        Float(Double(next() >> 11) / Double(1 << 53) * 2 - 1)
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
