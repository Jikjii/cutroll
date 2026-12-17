import Foundation
import Accelerate

public struct IndexedClipMeta: Codable, Sendable {
    public let localIdentifier: String
    public let durationMs: Int
    public let createdAt: TimeInterval
    public let aspectRatio: Float
    public let keyframeTimeMs: Int
    // Older entries and album-only imports have not passed the camera filter.
    var cameraVerified: Bool?
}

public struct ClipSearchHit: Sendable {
    public let meta: IndexedClipMeta
    public let score: Float
}

public actor VectorIndex {
    public let dimension: Int
    private let metaURL: URL
    private let vecURL: URL

    private var metadata: [IndexedClipMeta] = []
    private var vectors: [Float] = []
    private var positions: [String: Int] = [:]
    private var scanIds: Set<String>?

    public init(directory: URL, dimension: Int = 512) {
        self.dimension = dimension
        self.metaURL = directory.appendingPathComponent("clip_meta.json")
        self.vecURL = directory.appendingPathComponent("clip_vectors.bin")
    }

    public var count: Int { metadata.count }

    public func contains(_ localIdentifier: String) -> Bool {
        positions[localIdentifier] != nil
    }

    func beginScan() throws {
        scanIds = []
        try load()
    }

    enum CacheStatus: Sendable {
        case missing, needsCameraCheck, admitted
    }

    func checkCache(_ id: String, requireCameraMetadata: Bool) -> CacheStatus {
        guard let position = positions[id] else { return .missing }
        if requireCameraMetadata && metadata[position].cameraVerified != true { return .needsCameraCheck }
        scanIds?.insert(id)
        return .admitted
    }

    func admitVerifiedClip(_ id: String) {
        guard let position = positions[id] else { return }
        metadata[position].cameraVerified = true
        scanIds?.insert(id)
    }

    public func load() throws {
        guard FileManager.default.fileExists(atPath: metaURL.path),
              FileManager.default.fileExists(atPath: vecURL.path) else { return }

        let metaData = try Data(contentsOf: metaURL)
        let decodedMeta = try JSONDecoder().decode([IndexedClipMeta].self, from: metaData)

        let rawVecs = try Data(contentsOf: vecURL)
        let floatCount = rawVecs.count / MemoryLayout<Float>.stride
        guard floatCount == decodedMeta.count * dimension else {
            metadata = []
            vectors = []
            positions = [:]
            return
        }

        var loadedVecs = [Float](repeating: 0, count: floatCount)
        _ = loadedVecs.withUnsafeMutableBytes { rawVecs.copyBytes(to: $0) }

        self.metadata = decodedMeta
        self.vectors = loadedVecs
        positions = [:]
        for (i, item) in decodedMeta.enumerated() { positions[item.localIdentifier] = i }
    }

    public func save() throws {
            try FileManager.default.createDirectory(
                at: metaURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            let metaData = try JSONEncoder().encode(metadata)
            try metaData.write(to: metaURL, options: .atomic)

            let rawVecs = vectors.withUnsafeBufferPointer { Data(buffer: $0) }
            try rawVecs.write(to: vecURL, options: .atomic)
        }

    public func append(meta: IndexedClipMeta, embedding: [Float]) {
        guard embedding.count == dimension, positions[meta.localIdentifier] == nil else { return }
        let normalized = Self.l2Normalize(embedding)
        positions[meta.localIdentifier] = metadata.count
        metadata.append(meta)
        vectors.append(contentsOf: normalized)
        scanIds?.insert(meta.localIdentifier)
    }

    public func search(
        query: [Float],
        topK: Int = 5,
        minDurationMs: Int = 1200,
        excluding: Set<String> = []
    ) -> [ClipSearchHit] {
        let n = metadata.count
        guard n > 0, query.count == dimension else { return [] }

        let normQuery = Self.l2Normalize(query)
        var scores = [Float](repeating: 0, count: n)

        vDSP_mmul(
            vectors, 1,
            normQuery, 1,
            &scores, 1,
            vDSP_Length(n),
            1,
            vDSP_Length(dimension)
        )

        var hits: [ClipSearchHit] = []
        hits.reserveCapacity(n)
        for i in 0..<n {
            let item = metadata[i]
            if scanIds?.contains(item.localIdentifier) == false { continue }
            if item.durationMs < minDurationMs || excluding.contains(item.localIdentifier) {
                continue
            }
            hits.append(ClipSearchHit(meta: item, score: scores[i]))
        }

        hits.sort { $0.score > $1.score }
        return Array(hits.prefix(topK))
    }

    private static func l2Normalize(_ v: [Float]) -> [Float] {
        var sumSq: Float = 0
        vDSP_svesq(v, 1, &sumSq, vDSP_Length(v.count))
        let norm = sqrt(sumSq)
        guard norm > 1e-6 else { return v }
        var out = [Float](repeating: 0, count: v.count)
        var divisor = norm
        vDSP_vsdiv(v, 1, &divisor, &out, 1, vDSP_Length(v.count))
        return out
    }
}
