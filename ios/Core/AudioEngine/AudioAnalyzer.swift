import Accelerate
import AVFoundation
import Foundation

/// A span of detected speech, in milliseconds on the source media timeline.
public struct SpeechRange: Sendable, Hashable, Codable {
    public let startMs: Int
    public let endMs: Int

    public init(startMs: Int, endMs: Int) {
        self.startMs = startMs
        self.endMs = endMs
    }

    public var durationMs: Int { max(0, endMs - startMs) }
}

/// Energy-based voice activity detector that adapts its threshold to the
/// recording's own noise floor, so the same settings work in a silent bedroom
/// and next to traffic.
///
/// Pipeline:
/// 1. Decode to 16 kHz mono Float32 (`AVAssetReader`).
/// 2. 10 ms frame RMS → dBFS (`vDSP_rmsqv`, `vDSP_vdbcon`).
/// 3. Global noise floor / speech level from frame-level percentiles.
/// 4. Local noise floor from two one-sided sliding minima of smoothed energy
///    (the higher of "minimum over the last 1.5 s" and "minimum over the next
///    1.5 s"), so when the ambience changes — stepping out onto a busy street —
///    the threshold follows it immediately instead of 1.5 s late.
/// 5. Hysteresis gate (separate onset / release thresholds).
/// 6. Bridge gaps ≤ `minSilenceMs`, drop clicks, pad edges, clamp, merge.
public struct AudioAnalyzer: Sendable {
    public struct Tuning: Sendable {
        /// Analysis sample rate (Hz). Speech energy lives well below 8 kHz.
        public var analysisSampleRate: Double = 16_000
        /// Frame length for RMS (ms).
        public var frameMs: Int = 10
        /// Percentile of frame energies treated as the global noise floor.
        public var noiseFloorPercentile: Float = 0.10
        /// Percentile of frame energies treated as the typical speech level.
        public var speechLevelPercentile: Float = 0.95
        /// Below this dynamic range (speech − floor) the file is stationary noise or silence.
        public var minDynamicRangeDb: Float = 6
        /// Below this speech level (dBFS) the file is considered silent.
        public var absoluteSilenceDb: Float = -60
        /// Onset threshold = floor + max(minOnsetMarginDb, onsetRangeRatio × range).
        public var onsetRangeRatio: Float = 0.30
        public var minOnsetMarginDb: Float = 6
        /// Release threshold = floor + max(minReleaseMarginDb, releaseRangeRatio × range).
        public var releaseRangeRatio: Float = 0.18
        public var minReleaseMarginDb: Float = 3
        /// Length of each one-sided sliding-minimum window used for the local noise floor (ms).
        public var localFloorHalfWindowMs: Int = 1_500
        /// Margin above the local floor required to start speech (dB).
        public var localOnsetMarginDb: Float = 9
        /// Margin above the local floor required to stay in speech (dB).
        public var localReleaseMarginDb: Float = 4
        /// The local threshold never climbs closer than this to the speech level (dB).
        public var localCeilingBelowSpeechDb: Float = 10
        /// Speech runs shorter than this (after gap bridging) are treated as clicks.
        public var minSpeechMs: Int = 50

        public init() {}
    }

    public let tuning: Tuning

    public init(tuning: Tuning = Tuning()) {
        self.tuning = tuning
    }

    /// Detects speech in any AVFoundation-readable audio or video file.
    ///
    /// - Parameters:
    ///   - minSilenceMs: Silences longer than this are stripped; shorter pauses stay inside a range.
    ///   - preRollMs: Padding added before each range so plosives/onsets never clip.
    ///   - postRollMs: Padding added after each range so decays/fricatives never clip.
    public func detectSpeechRanges(
        url: URL,
        minSilenceMs: Int = 250,
        preRollMs: Int = 45,
        postRollMs: Int = 55
    ) async throws -> [SpeechRange] {
        let pcm = try await AudioPCMReader.readMono(url: url, sampleRate: tuning.analysisSampleRate)
        try Task.checkCancellation()
        return analyze(
            samples: pcm.samples,
            sampleRate: pcm.sampleRate,
            minSilenceMs: minSilenceMs,
            preRollMs: preRollMs,
            postRollMs: postRollMs
        ).ranges
    }

    // MARK: - Analysis core (pure, unit-testable)

    struct Analysis {
        var frameDb: [Float]
        var noiseFloorDb: Float
        var speechLevelDb: Float
        var onsetThresholdDb: Float
        var releaseThresholdDb: Float
        var durationMs: Int
        var ranges: [SpeechRange]
    }

    static let dbFloor: Float = -120

    func analyze(
        samples: [Float],
        sampleRate: Double,
        minSilenceMs: Int,
        preRollMs: Int,
        postRollMs: Int
    ) -> Analysis {
        let durationMs = sampleRate > 0 ? Int((Double(samples.count) / sampleRate * 1000).rounded()) : 0
        let frameMs = max(1, tuning.frameMs)
        let frameLength = max(1, Int(sampleRate * Double(frameMs) / 1000))
        let frameDb = Self.frameEnergiesDb(samples: samples, frameLength: frameLength)

        var result = Analysis(
            frameDb: frameDb,
            noiseFloorDb: Self.dbFloor,
            speechLevelDb: Self.dbFloor,
            onsetThresholdDb: 0,
            releaseThresholdDb: 0,
            durationMs: durationMs,
            ranges: []
        )
        guard !frameDb.isEmpty else { return result }

        let sorted = Self.sortedAscending(frameDb)
        let floorDb = Self.percentile(sorted, tuning.noiseFloorPercentile)
        let speechDb = Self.percentile(sorted, tuning.speechLevelPercentile)
        let range = speechDb - floorDb
        result.noiseFloorDb = floorDb
        result.speechLevelDb = speechDb

        let globalOn = floorDb + max(tuning.minOnsetMarginDb, tuning.onsetRangeRatio * range)
        let globalOff = floorDb + max(tuning.minReleaseMarginDb, tuning.releaseRangeRatio * range)
        let hysteresis = max(0, globalOn - globalOff)
        result.onsetThresholdDb = globalOn
        result.releaseThresholdDb = globalOff

        // Silence, or stationary noise with no speech-like modulation.
        guard speechDb >= tuning.absoluteSilenceDb, range >= tuning.minDynamicRangeDb else {
            return result
        }

        // Local noise floor: max of backward / forward sliding minima of smoothed energy.
        let smoothed = Self.movingAverage(frameDb, width: 3)
        let halfWindow = max(1, tuning.localFloorHalfWindowMs / frameMs)
        let backwardMin = Self.slidingMinimum(smoothed, before: halfWindow, after: 0)
        let forwardMin = Self.slidingMinimum(smoothed, before: 0, after: halfWindow)
        let localCeiling = speechDb - tuning.localCeilingBelowSpeechDb

        let n = frameDb.count
        var onset = [Float](repeating: globalOn, count: n)
        var release = [Float](repeating: globalOff, count: n)
        for i in 0..<n {
            let localFloor = max(backwardMin[i], forwardMin[i])
            let on = max(globalOn, min(localFloor + tuning.localOnsetMarginDb, localCeiling))
            onset[i] = on
            release[i] = max(on - hysteresis, min(localFloor + tuning.localReleaseMarginDb, on - 1))
        }

        // Hysteresis gate → runs of speech frames [start, end).
        var runs: [(start: Int, end: Int)] = []
        var inSpeech = false
        var runStart = 0
        for i in 0..<n {
            if inSpeech {
                if frameDb[i] < release[i] {
                    runs.append((runStart, i))
                    inSpeech = false
                }
            } else if frameDb[i] >= onset[i] {
                // Walk back over the rising edge that sits above the release threshold.
                var s = i
                let lowerBound = runs.last?.end ?? 0
                while s > lowerBound, frameDb[s - 1] >= release[s - 1] { s -= 1 }
                runStart = s
                inSpeech = true
            }
        }
        if inSpeech { runs.append((runStart, n)) }

        // Convert to ms, bridge short pauses, drop clicks, pad, clamp, merge.
        let raw = runs.map { SpeechRange(startMs: $0.start * frameMs, endMs: min($0.end * frameMs, durationMs)) }
        result.ranges = Self.postProcess(
            raw,
            durationMs: durationMs,
            minSilenceMs: max(0, minSilenceMs),
            minSpeechMs: tuning.minSpeechMs,
            preRollMs: max(0, preRollMs),
            postRollMs: max(0, postRollMs)
        )
        return result
    }

    static func postProcess(
        _ raw: [SpeechRange],
        durationMs: Int,
        minSilenceMs: Int,
        minSpeechMs: Int,
        preRollMs: Int,
        postRollMs: Int
    ) -> [SpeechRange] {
        // 1. Bridge pauses that are not long enough to strip.
        var bridged: [SpeechRange] = []
        for r in raw.sorted(by: { $0.startMs < $1.startMs }) {
            if let last = bridged.last, r.startMs - last.endMs <= minSilenceMs {
                bridged[bridged.count - 1] = SpeechRange(startMs: last.startMs, endMs: max(last.endMs, r.endMs))
            } else {
                bridged.append(r)
            }
        }
        // 2. Drop isolated clicks / pops.
        let voiced = bridged.filter { $0.durationMs >= minSpeechMs }
        // 3. Pad + clamp to the media bounds.
        let padded = voiced.map {
            SpeechRange(
                startMs: max(0, $0.startMs - preRollMs),
                endMs: min(durationMs, $0.endMs + postRollMs)
            )
        }
        // 4. Merge any ranges the padding made overlap or touch.
        var merged: [SpeechRange] = []
        for r in padded {
            if let last = merged.last, r.startMs <= last.endMs {
                merged[merged.count - 1] = SpeechRange(startMs: last.startMs, endMs: max(last.endMs, r.endMs))
            } else {
                merged.append(r)
            }
        }
        return merged.filter { $0.endMs > $0.startMs }
    }

    // MARK: - DSP helpers (Accelerate)

    /// Per-frame RMS in dBFS (full scale = 1.0), floored at `dbFloor`.
    static func frameEnergiesDb(samples: [Float], frameLength: Int) -> [Float] {
        guard frameLength > 0, !samples.isEmpty else { return [] }
        let frameCount = (samples.count + frameLength - 1) / frameLength
        var rms = [Float](repeating: 0, count: frameCount)
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for f in 0..<frameCount {
                let start = f * frameLength
                let length = min(frameLength, samples.count - start)
                var value: Float = 0
                vDSP_rmsqv(base.advanced(by: start), 1, &value, vDSP_Length(length))
                rms[f] = value
            }
        }
        // Avoid log(0): add a tiny epsilon (≈ −140 dBFS) before converting.
        let safeRms = vDSP.add(Float(1e-7), rms)
        let db = vDSP.amplitudeToDecibels(safeRms, zeroReference: 1) // 20·log10(x / 1)
        return vDSP.clip(db, to: dbFloor...0)
    }

    static func sortedAscending(_ values: [Float]) -> [Float] {
        var copy = values
        vDSP.sort(&copy, sortOrder: .ascending)
        return copy
    }

    static func percentile(_ sorted: [Float], _ p: Float) -> Float {
        guard !sorted.isEmpty else { return dbFloor }
        let clamped = min(max(p, 0), 1)
        let index = Int((Float(sorted.count - 1) * clamped).rounded())
        return sorted[index]
    }

    static func movingAverage(_ values: [Float], width: Int) -> [Float] {
        guard width > 1, values.count >= width else { return values }
        let half = width / 2
        var out = values
        for i in 0..<values.count {
            let lo = max(0, i - half)
            let hi = min(values.count - 1, i + half)
            out[i] = vDSP.mean(values[lo...hi])
        }
        return out
    }

    /// O(n) sliding-window minimum over [i − before, i + after] (monotonic deque).
    static func slidingMinimum(_ values: [Float], before: Int, after: Int) -> [Float] {
        let n = values.count
        guard n > 0 else { return [] }
        var out = [Float](repeating: 0, count: n)
        var deque: [Int] = []
        deque.reserveCapacity(before + after + 1)
        var head = 0
        var nextToAdd = 0
        for i in 0..<n {
            let hi = min(n - 1, i + max(0, after))
            while nextToAdd <= hi {
                while deque.count > head, values[deque[deque.count - 1]] >= values[nextToAdd] {
                    deque.removeLast()
                }
                deque.append(nextToAdd)
                nextToAdd += 1
            }
            let lo = i - max(0, before)
            while head < deque.count, deque[head] < lo { head += 1 }
            out[i] = values[deque[head]]
            // Compact occasionally so the array does not grow unbounded.
            if head > 4_096 {
                deque.removeFirst(head)
                head = 0
            }
        }
        return out
    }
}
