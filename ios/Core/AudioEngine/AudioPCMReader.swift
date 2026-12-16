import AVFoundation
import Foundation

/// Errors raised by the on-device audio pipeline (analysis + transcription).
public enum AudioEngineError: Error, LocalizedError, Sendable, Equatable {
    case fileNotFound(URL)
    case noAudioTrack
    case readerFailed(String)
    case speechNotAuthorized
    case recognizerUnavailable
    case onDeviceRecognitionUnsupported
    case transcriptionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let url):
            return "Audio file not found at \(url.path)."
        case .noAudioTrack:
            return "The media has no audio track."
        case .readerFailed(let reason):
            return "Could not decode audio: \(reason)"
        case .speechNotAuthorized:
            return "Speech recognition permission was not granted."
        case .recognizerUnavailable:
            return "Speech recognition is unavailable for this language on this device."
        case .onDeviceRecognitionUnsupported:
            return "On-device speech recognition is not supported for this language on this device."
        case .transcriptionFailed(let reason):
            return "Transcription failed: \(reason)"
        }
    }
}

/// Decodes any AVFoundation-readable media (wav, m4a, caf, mov, mp4, ...) into
/// mono Float32 PCM at a fixed sample rate, mixing down every audio track.
enum AudioPCMReader {
    struct Output {
        let samples: [Float]
        let sampleRate: Double

        var durationMs: Int {
            guard sampleRate > 0 else { return 0 }
            return Int((Double(samples.count) / sampleRate * 1000).rounded())
        }
    }

    static func readMono(url: URL, sampleRate: Double) async throws -> Output {
        if url.isFileURL, !FileManager.default.fileExists(atPath: url.path) {
            throw AudioEngineError.fileNotFound(url)
        }

        let asset = AVURLAsset(url: url)
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            throw AudioEngineError.readerFailed(error.localizedDescription)
        }
        guard !tracks.isEmpty else { throw AudioEngineError.noAudioTrack }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw AudioEngineError.readerFailed(error.localizedDescription)
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
        ]
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw AudioEngineError.readerFailed("reader rejected PCM output settings")
        }
        reader.add(output)

        guard reader.startReading() else {
            throw AudioEngineError.readerFailed(reader.error?.localizedDescription ?? "startReading failed")
        }

        var samples: [Float] = []
        let floatSize = MemoryLayout<Float>.size
        while let sampleBuffer = output.copyNextSampleBuffer() {
            if Task.isCancelled {
                reader.cancelReading()
                throw CancellationError()
            }
            guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let byteCount = CMBlockBufferGetDataLength(block)
            let count = byteCount / floatSize
            guard count > 0 else { continue }

            let offset = samples.count
            samples.append(contentsOf: repeatElement(0, count: count))
            let status = samples.withUnsafeMutableBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(
                    block,
                    atOffset: 0,
                    dataLength: count * floatSize,
                    destination: base.advanced(by: offset * floatSize)
                )
            }
            guard status == kCMBlockBufferNoErr else {
                reader.cancelReading()
                throw AudioEngineError.readerFailed("CMBlockBufferCopyDataBytes status \(status)")
            }
        }

        if reader.status == .failed {
            throw AudioEngineError.readerFailed(reader.error?.localizedDescription ?? "reader failed")
        }
        return Output(samples: samples, sampleRate: sampleRate)
    }

    /// Writes mono Float32 samples to a 16-bit PCM WAV file (used to hand video
    /// containers to speech APIs that only accept plain audio files).
    static func writeWAV(samples: [Float], sampleRate: Double, to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        try? FileManager.default.removeItem(at: url)
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw AudioEngineError.readerFailed("could not build PCM format")
        }

        let chunk = 65_536
        var index = 0
        while index < samples.count {
            let n = min(chunk, samples.count - index)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)),
                  let channel = buffer.floatChannelData?[0] else {
                throw AudioEngineError.readerFailed("could not allocate PCM buffer")
            }
            samples.withUnsafeBufferPointer { src in
                channel.update(from: src.baseAddress!.advanced(by: index), count: n)
            }
            buffer.frameLength = AVAudioFrameCount(n)
            try file.write(from: buffer)
            index += n
        }
    }
}
