import CryptoKit
import Foundation

actor V2MediaCache {
    static let shared = V2MediaCache()

    private let directory: URL
    private let session: URLSession
    private var pending: [String: Task<URL?, Never>] = [:]

    init(directory: URL = URL.cachesDirectory.appending(path: "CutRollV2Media"),
         session: URLSession = .shared) {
        self.directory = directory
        self.session = session
    }

    nonisolated static func filename(for url: URL) -> String {
        let hash = SHA256.hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let ext = url.pathExtension
        guard (1...10).contains(ext.count), ext.allSatisfy({ $0.isLetter || $0.isNumber }) else {
            return hash
        }
        return hash + "." + ext
    }

    func prefetch(plan: DirectResponse) async -> [String: URL] {
        let urls = plan.beats.compactMap(\.remoteAssetURL)
            + plan.beats.compactMap { $0.overlay?.assetURL }
            + plan.carouselSlides.compactMap(\.remoteAssetURL)
        return await withTaskGroup(of: (String, URL?).self) { group in
            for key in Set(urls) {
                group.addTask { (key, await self.file(for: key)) }
            }
            var files: [String: URL] = [:]
            for await (key, file) in group { files[key] = file }
            return files
        }
    }

    private func file(for key: String) async -> URL? {
        guard !Task.isCancelled, let url = URL(string: key),
              let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              url.host != nil else { return nil }
        if let task = pending[key] { return await task.value }
        let destination = directory.appending(path: Self.filename(for: url))
        if Self.usable(destination) { return destination }

        let task = Task<URL?, Never> { [directory, session] in
            let manager = FileManager.default
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            do {
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
            } catch { return nil }

            for _ in 0..<2 {
                do {
                    let (download, response) = try await session.download(for: request)
                    defer { try? manager.removeItem(at: download) }
                    guard let http = response as? HTTPURLResponse,
                          (200..<300).contains(http.statusCode), Self.usable(download) else { continue }
                    try manager.moveItem(at: download, to: destination)
                    return destination
                } catch {
                    if Self.usable(destination) { return destination }
                }
            }
            return nil
        }
        pending[key] = task
        defer { pending[key] = nil }
        return await task.value
    }

    private nonisolated static func usable(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
        return values.isRegularFile == true && (values.fileSize ?? 0) > 0
    }
}
