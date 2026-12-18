import AVFoundation
import Vision

enum RetentionSignalExtractor {
    static func extract(from url: URL) async -> RetentionSignals {
        async let energy = energyWindows(url)
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        generator.requestedTimeToleranceBefore = CMTime(value: 50, timescale: 1000)
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        let seconds = (try? await asset.load(.duration))?.seconds ?? 0
        let duration = seconds.isFinite ? Int(seconds * 1000) : 0
        var previous: [UInt8]?
        var anchors: [EyeAnchor] = []
        var deltas: [Double?] = []
        for ms in stride(from: 0, to: duration, by: 500) {
            if Task.isCancelled { break }
            let time = CMTime(value: Int64(ms), timescale: 1000)
            guard let frame = try? await generator.image(at: time).image else {
                previous = nil
                if ms > 0 { deltas.append(nil) }
                continue
            }
            if ms % 2000 == 0, let anchor = eyes(frame) { anchors.append(anchor) }
            let current = luminance(frame)
            if ms > 0 {
                if let previous, let current {
                    let change = zip(previous, current).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
                    deltas.append(Double(change) / Double(current.count * 255))
                } else {
                    deltas.append(nil)
                }
            }
            previous = current
        }
        let middle = anchors.count / 2
        let anchor = anchors.isEmpty ? nil : EyeAnchor(
            x: anchors.map(\.x).sorted()[middle], y: anchors.map(\.y).sorted()[middle]
        )
        return await RetentionSignals(eyeAnchor: anchor, energyWindows: energy,
                                      visualDeadZones: staticIntervals(deltas))
    }

    static func staticIntervals(_ deltas: [Double?]) -> [VisualDeadZone] {
        var result: [VisualDeadZone] = []
        var start = 0
        // Missing samples break the run. Never infer stillness from failed decodes.
        for (index, delta) in (deltas + [nil]).enumerated() {
            if let delta, delta < 0.018 { continue }
            if index - start > 4 {
                result.append(VisualDeadZone(startMs: start * 500, endMs: index * 500))
            }
            start = index + 1
        }
        return result
    }

    private static func energyWindows(_ url: URL) async -> [Double] {
        guard let pcm = try? await AudioPCMReader.readMono(url: url, sampleRate: 16000) else { return [] }
        return rms(pcm.samples)
    }

    static func rms(_ samples: [Float]) -> [Double] {
        stride(from: 0, to: samples.count, by: 4000).map { start in
            let window = samples[start..<min(start + 4000, samples.count)]
            let power = window.reduce(0.0) { $0 + Double($1) * Double($1) }
            return min(1, (sqrt(power / Double(window.count)) * 10000).rounded() / 10000)
        }
    }

    private static func luminance(_ frame: CGImage) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: 32 * 32)
        return pixels.withUnsafeMutableBytes { bytes -> [UInt8]? in
            guard let context = CGContext(data: bytes.baseAddress, width: 32, height: 32,
                bitsPerComponent: 8, bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
            context.interpolationQuality = .medium
            context.draw(frame, in: CGRect(x: 0, y: 0, width: 32, height: 32))
            return Array(bytes)
        }
    }

    private static func eyes(_ image: CGImage) -> EyeAnchor? {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil,
              let face = request.results?.max(by: { $0.boundingBox.width < $1.boundingBox.width }),
              let left = face.landmarks?.leftEye, let right = face.landmarks?.rightEye else { return nil }
        let points = left.normalizedPoints + right.normalizedPoints
        guard !points.isEmpty else { return nil }
        let box = face.boundingBox
        let x = box.minX + box.width * points.reduce(CGFloat.zero) { $0 + $1.x } / CGFloat(points.count)
        let y = box.minY + box.height * points.reduce(CGFloat.zero) { $0 + $1.y } / CGFloat(points.count)
        return EyeAnchor(x: Double(min(1, max(0, x))), y: Double(min(1, max(0, 1 - y))))
    }
}
