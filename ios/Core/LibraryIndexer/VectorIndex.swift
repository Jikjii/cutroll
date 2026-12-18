import Foundation
import Accelerate

public struct IndexedClipMeta: Codable, Sendable, Equatable {
    public let localIdentifier: String
    public let durationMs: Int
    public let createdAt: TimeInterval
    public let aspectRatio: Float
    /// Center keyframe. v1 caches embedded only this frame; it is kept so the
    /// v1 `BRollMatcher` slot math keeps working.
    public let keyframeTimeMs: Int
    /// The 20% / 50% / 80% keyframes averaged into the stored vector. `nil`
    /// marks a v1 entry (one center frame) that the next scan re-embeds.
    public let keyframeTimesMs: [Int]?
    /// Whether the asset carries a GPS location (a strong "really filmed" hint).
    public let hasLocation: Bool?

    public init(
        localIdentifier: String,
        durationMs: Int,
        createdAt: TimeInterval,
        aspectRatio: Float,
        keyframeTimesMs: [Int]? = nil,
        hasLocation: Bool? = nil,
        keyframeTimeMs: Int? = nil
    ) {
        self.localIdentifier = localIdentifier
        self.durationMs = durationMs
        self.createdAt = createdAt
        self.aspectRatio = aspectRatio
        self.keyframeTimesMs = keyframeTimesMs
        self.hasLocation = hasLocation
        let middle = keyframeTimesMs.flatMap { $0.isEmpty ? nil : $0[$0.count / 2] }
        self.keyframeTimeMs = keyframeTimeMs ?? middle ?? durationMs / 2
    }

    /// True when this entry was written by the v2 three-keyframe indexer.
    public var isCurrentSchema: Bool {
        keyframeTimesMs?.count == KeyframeSampling.fractions.count && hasLocation != nil
    }
}

public struct ClipSearchHit: Sendable {
    public let meta: IndexedClipMeta
    public let score: Float

    public init(meta: IndexedClipMeta, score: Float) {
        self.meta = meta
        self.score = score
    }
}

public actor VectorIndex {
    public let dimension: Int
    private let metaURL: URL
    private let vecURL: URL

    private var metadata: [IndexedClipMeta] = []
    private var vectors: [Float] = []
    private var positions: [String: Int] = [:]
    private var scanIds: Set<String>?
    private var pendingScanWrites = 0

    public init(directory: URL, dimension: Int = 512) {
        self.dimension = dimension
        self.metaURL = directory.appendingPathComponent("clip_meta.json")
        self.vecURL = directory.appendingPathComponent("clip_vectors.bin")
    }

    public var count: Int { metadata.count }

    /// Entries still holding a v1 single-frame embedding.
    public var legacyCount: Int { metadata.lazy.filter { !$0.isCurrentSchema }.count }

    public func contains(_ localIdentifier: String) -> Bool {
        positions[localIdentifier] != nil
    }

    public func meta(for localIdentifier: String) -> IndexedClipMeta? {
        positions[localIdentifier].map { metadata[$0] }
    }

    func beginScan() throws {
        pendingScanWrites = 0
        scanIds = []
        try load()
    }

    /// Search sees each append immediately. Bound the amount of work lost
    /// if iOS suspends the app before the whole scan can finish.
    func appendScanned(meta: IndexedClipMeta, embedding: [Float]) throws {
        guard embedding.count == dimension else { return }
        append(meta: meta, embedding: embedding)
        pendingScanWrites += 1
        if pendingScanWrites >= 15 { try flushScan() }
    }

    func flushScan() throws {
        guard pendingScanWrites > 0 else { return }
        try save()
        pendingScanWrites = 0
    }

    enum CacheStatus: Sendable, Equatable {
        /// Not indexed yet.
        case missing
        /// Indexed by v1 (one center frame); re-embed with three keyframes.
        case needsUpgrade
        /// Current entry; reuse it.
        case admitted
    }

    func checkCache(_ id: String) -> CacheStatus {
        guard let position = positions[id] else { return .missing }
        guard metadata[position].isCurrentSchema else { return .needsUpgrade }
        scanIds?.insert(id)
        return .admitted
    }

    /// Loads the cache from disk. A v1 cache loads as-is: its entries stay
    /// searchable and report `.needsUpgrade` so the scanner re-embeds them in
    /// place. Unreadable or mismatched files are discarded so a bad cache can
    /// never block indexing.
    public func load() throws {
        let files = FileManager.default
        guard files.fileExists(atPath: metaURL.path),
              files.fileExists(atPath: vecURL.path) else { return }

        let decodedMeta: [IndexedClipMeta]
        let rawVecs: Data
        do {
            decodedMeta = try JSONDecoder().decode([IndexedClipMeta].self, from: Data(contentsOf: metaURL))
            rawVecs = try Data(contentsOf: vecURL)
        } catch {
            print("[INDEX] Discarding unreadable clip cache: \(error)")
            reset()
            try? files.removeItem(at: metaURL)
            try? files.removeItem(at: vecURL)
            return
        }

        let floatCount = rawVecs.count / MemoryLayout<Float>.stride
        guard floatCount == decodedMeta.count * dimension else {
            reset()
            return
        }

        var loadedVecs = [Float](repeating: 0, count: floatCount)
        _ = loadedVecs.withUnsafeMutableBytes { rawVecs.copyBytes(to: $0) }

        // Drop duplicate identifiers a crashed v1 save could have left behind.
        var keptMeta = [IndexedClipMeta]()
        var keptVecs = [Float]()
        var keptPositions = [String: Int]()
        keptMeta.reserveCapacity(decodedMeta.count)
        keptVecs.reserveCapacity(floatCount)
        for (i, item) in decodedMeta.enumerated() where keptPositions[item.localIdentifier] == nil {
            keptPositions[item.localIdentifier] = keptMeta.count
            keptMeta.append(item)
            keptVecs.append(contentsOf: loadedVecs[(i * dimension)..<((i + 1) * dimension)])
        }
        metadata = keptMeta
        vectors = keptVecs
        positions = keptPositions
    }

    private func reset() {
        metadata = []
        vectors = []
        positions = [:]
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

    /// Inserts a clip, or replaces it in place when it is already indexed
    /// (used to upgrade v1 entries to the three-keyframe vector).
    public func append(meta: IndexedClipMeta, embedding: [Float]) {
        guard embedding.count == dimension else { return }
        let normalized = Self.l2Normalize(embedding)
        if let position = positions[meta.localIdentifier] {
            metadata[position] = meta
            vectors.replaceSubrange((position * dimension)..<((position + 1) * dimension), with: normalized)
        } else {
            positions[meta.localIdentifier] = metadata.count
            metadata.append(meta)
            vectors.append(contentsOf: normalized)
        }
        scanIds?.insert(meta.localIdentifier)
    }

    public func search(
        query: [Float],
        topK: Int = 5,
        minDurationMs: Int = 1200,
        excluding: Set<String> = []
    ) -> [ClipSearchHit] {
        let n = metadata.count
        guard n > 0, topK > 0, query.count == dimension else { return [] }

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

    static func l2Normalize(_ v: [Float]) -> [Float] {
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
