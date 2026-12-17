import CoreGraphics
import CoreML
import Foundation

actor MobileCLIPEncoder {
    enum Readiness: Sendable {
        case idle, preparing, ready, failed(String)
    }

    enum ModelError: LocalizedError {
        case incompatible, download(String)

        var errorDescription: String? {
            switch self {
            case .incompatible: "MobileCLIP returned an unsupported model or embedding."
            case .download(let name): "Couldn’t download \(name). Check your connection and try again."
            }
        }
    }

    private struct Resources: Sendable {
        let image: URL
        let text: URL
        let tokenizer: CLIPTokenizer
    }

    private struct Model {
        let instance: MLModel
        let input: MLFeatureDescription
        let outputName: String

        init(url: URL, type: MLFeatureType) throws {
            let config = MLModelConfiguration()
            config.computeUnits = .all
            let model = try MLModel(contentsOf: url, configuration: config)
            let description = model.modelDescription
            guard let input = description.inputDescriptionsByName.values.first(where: {
                $0.type == type && (type == .image || $0.multiArrayConstraint?.shape.elements == 77)
            }), let output = description.outputDescriptionsByName.values.first(where: {
                $0.multiArrayConstraint?.shape.elements == 512
            }) else { throw ModelError.incompatible }
            instance = model
            self.input = input
            outputName = output.name
        }

        func embedding(_ value: MLFeatureValue) throws -> [Float] {
            let features = try MLDictionaryFeatureProvider(dictionary: [input.name: value])
            let result = try instance.prediction(from: features)
            guard let vector = result.featureValue(for: outputName)?.multiArrayValue,
                  vector.count == 512 else { throw ModelError.incompatible }
            let floats = (0..<vector.count).map { vector[$0].floatValue }
            guard floats.allSatisfy(\.isFinite) else { throw ModelError.incompatible }
            return floats
        }
    }

    private(set) var readiness: Readiness = .idle
    private let directory: URL
    private var preparation: Task<Resources, Error>?
    private var resources: Resources?
    // The long camera-roll pass only needs the image model in memory.
    private var current: Model?

    init(directory: URL = .applicationSupportDirectory) {
        self.directory = directory
    }

    func prepare() async throws {
        if resources != nil { return }
        if let preparation {
            resources = try await preparation.value
            return
        }
        readiness = .preparing
        let task = Task { [directory] in
            let image = try await Self.resolve("mobileclip_s0_image", in: directory)
            let text = try await Self.resolve("mobileclip_s0_text", in: directory)
            let tokenizer = try await CLIPTokenizer.load(directory: directory)
            return Resources(image: image, text: text, tokenizer: tokenizer)
        }
        preparation = task
        defer { preparation = nil }
        do {
            resources = try await task.value
            readiness = .ready
        } catch {
            readiness = .failed(error.localizedDescription)
            throw error
        }
    }

    private func model(url: URL, type: MLFeatureType) throws -> Model {
        if let current, current.input.type == type { return current }
        current = nil
        do {
            let model = try Model(url: url, type: type)
            current = model
            return model
        } catch {
            readiness = .failed(error.localizedDescription)
            resources = nil
            throw error
        }
    }

    func encode(image: CGImage) async throws -> [Float] {
        try await prepare()
        guard let resources else { throw ModelError.incompatible }
        return try autoreleasepool {
            let encoder = try model(url: resources.image, type: .image)
            guard let constraint = encoder.input.imageConstraint else { throw ModelError.incompatible }
            let value = try MLFeatureValue(cgImage: image, constraint: constraint, options: nil)
            return try encoder.embedding(value)
        }
    }

    func encode(text: String) async throws -> [Float] {
        try await prepare()
        guard let resources else { throw ModelError.incompatible }
        return try autoreleasepool {
            let encoder = try model(url: resources.text, type: .multiArray)
            guard let constraint = encoder.input.multiArrayConstraint else { throw ModelError.incompatible }
            let input = try MLMultiArray(shape: constraint.shape, dataType: constraint.dataType)
            let tokens = resources.tokenizer.encode(text)
            let nonZero = tokens.filter { $0 != 0 }
            print("[CLIP-TEXT] query=\(text.debugDescription) tokens(\(nonZero.count))=\(nonZero.prefix(12))")
            for (index, token) in tokens.enumerated() {
                input[index] = NSNumber(value: token)
            }
            return try encoder.embedding(MLFeatureValue(multiArray: input))
        }
    }

    /// Resolution order on device:
    /// 1. `<name>.mlmodelc` in the app bundle: compiled at build time from
    ///    `../models/<name>.mlpackage` by project.yml's optional build script
    ///    (local builds; CI checkouts have no /models and skip it).
    /// 2. A copy compiled earlier into `directory` (Application Support).
    /// 3. `<name>.mlpackage` in `directory` or the bundle, compiled on device.
    /// 4. Download the pinned package from Hugging Face, then compile it.
    private static func resolve(_ name: String, in directory: URL) async throws -> URL {
        if let bundled = Bundle.main.url(forResource: name, withExtension: "mlmodelc") { return bundled }
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let compiled = directory.appendingPathComponent(name + ".mlmodelc")
        if files.fileExists(atPath: compiled.path) { return compiled }

        let local = directory.appendingPathComponent(name + ".mlpackage")
        let staging = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: staging) }
        let package: URL
        if files.fileExists(atPath: local.path) {
            package = local
        } else if let bundled = Bundle.main.url(forResource: name, withExtension: "mlpackage") {
            package = bundled
        } else {
            package = staging.appendingPathComponent(name + ".mlpackage")
            try await downloadPackage(name, to: package)
        }
        let result = try await MLModel.compileModel(at: package)
        // A concurrent prepare() may have finished first; keep the newest copy.
        if files.fileExists(atPath: compiled.path) { try? files.removeItem(at: compiled) }
        try files.moveItem(at: result, to: compiled)
        return compiled
    }

    private static func downloadPackage(_ name: String, to package: URL) async throws {
        let revision = "3e0a7bfb9fe83da8a3efaa3fd8f7df24214bb947"
        let root = "https://huggingface.co/apple/coreml-mobileclip/resolve/\(revision)/\(name).mlpackage/"
        for path in ["Manifest.json", "Data/com.apple.CoreML/model.mlmodel",
                     "Data/com.apple.CoreML/weights/weight.bin"] {
            try Task.checkCancellation()
            guard let url = URL(string: root + path) else { throw URLError(.badURL) }
            let (temp, response) = try await URLSession.shared.download(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw ModelError.download(name)
            }
            let destination = package.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try FileManager.default.moveItem(at: temp, to: destination)
        }
    }
}

private extension Array where Element == NSNumber {
    var elements: Int { reduce(1) { $0 * $1.intValue } }
}
