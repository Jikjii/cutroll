import AVKit
import Photos
import SwiftUI
import UIKit

struct ReviewExportView: View {
    let draft: CutDraft
    let pipeline: any MediaPipelineBridge

    @State private var player = AVPlayer()
    @State private var renderedURL: URL?
    @State private var renderedRevision: Int?
    @State private var rendering = false
    @State private var saving = false
    @State private var message: String?
    @State private var retry = 0

    var body: some View {
        List {
            Section {
                ZStack {
                    VideoPlayer(player: player)
                    if rendering {
                        ProgressView("Rendering preview…").padding().background(.regularMaterial, in: Capsule())
                    }
                }
                .frame(height: 300)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.black)
            } footer: {
                if pipeline.isPreview {
                    Text("Source preview • Rendering and saving require the media pipeline.")
                } else if !rendering && renderedURL == nil && !draft.plan.keptClauses.isEmpty {
                    Button("Retry preview") { retry += 1 }
                }
            }
            Section("Tap a word to delete it") {
                ForEach(draft.clauses) { clause in
                    let words = draft.words(for: clause)
                    if !words.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            WordWrap {
                                ForEach(words) { word in
                                    Button(word.text) { draft.delete(word, in: clause) }
                                        .buttonStyle(.plain)
                                        .padding(.horizontal, 6).padding(.vertical, 5)
                                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                                        .accessibilityLabel("Delete \(word.text)")
                                }
                            }
                            if let slot = draft.matcher.slots[clause.id] {
                                HStack(spacing: 12) {
                                    ClipThumbnail(identifier: slot.assetLocalIdentifier)
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(slot.query).font(.caption).foregroundStyle(.secondary)
                                        Button("Swap B-Roll", systemImage: "arrow.triangle.2.circlepath") {
                                            draft.swap(clause)
                                        }
                                        .font(.subheadline.bold()).buttonStyle(.borderless)
                                        .disabled(!draft.matcher.canSwap(clauseId: clause.id))
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                if draft.keptWords.isEmpty { Text("No words left. Go back to generate a new cut.") }
            }
        }
        .disabled(saving)
        .navigationTitle("Review")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(saving)
        .safeAreaInset(edge: .bottom) {
            Button {
                saving = true
                Task { await save() }
            } label: {
                Label(saving ? "Saving…" : "Export & Save to Camera Roll", systemImage: "square.and.arrow.down")
                    .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent).controlSize(.large).foregroundStyle(.black)
            .disabled(renderedRevision != draft.revision || saving || rendering || draft.keptWords.isEmpty)
            .padding()
        }
        .task(id: [draft.revision, retry]) { await preview() }
        .onDisappear { clearPreview() }
        .cutAlert($message)
    }

    private func clearPreview() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let renderedURL { try? FileManager.default.removeItem(at: renderedURL) }
        renderedURL = nil
        renderedRevision = nil
    }

    private func preview() async {
        clearPreview()
        if pipeline.isPreview {
            player.replaceCurrentItem(with: AVPlayerItem(url: draft.source))
            return
        }
        let revision = draft.revision
        let plan = draft.plan
        guard !plan.keptClauses.isEmpty else { rendering = false; return }
        rendering = true
        defer { if draft.revision == revision { rendering = false } }
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        do {
            // Debounce successive deletions. Reuse this exact render when saving.
            try await Task.sleep(for: .milliseconds(300))
            let renderer = pipeline.withWords(draft.keptWords)
            let movie = try await renderer.export(plan: plan, outputURL: output, progress: nil)
            try Task.checkCancellation()
            renderedURL = movie
            renderedRevision = revision
            player.replaceCurrentItem(with: AVPlayerItem(url: movie))
        } catch {
            try? FileManager.default.removeItem(at: output)
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }

    private func save() async {
        defer { saving = false }
        guard let renderedURL, renderedRevision == draft.revision else { return }
        player.pause()
        let permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard permission == .authorized || permission == .limited else {
            message = "Allow CutRoll to add videos in Photos settings."
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: renderedURL, options: nil)
            }
            message = "Saved to Camera Roll."
        } catch {
            message = error.localizedDescription
        }
    }
}

private struct ClipThumbnail: View {
    let identifier: String
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "film").foregroundStyle(.secondary)
            }
        }
        .frame(width: 64, height: 64)
        .background(.quaternary)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: identifier) {
            image = nil
            let thumbnail = await Self.fetch(identifier)
            if !Task.isCancelled { image = thumbnail }
        }
    }

    private static func fetch(_ identifier: String) async -> UIImage? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
        else { return nil }
        return await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            PHImageManager.default().requestImage(
                for: asset, targetSize: CGSize(width: 192, height: 192),
                contentMode: .aspectFill, options: options
            ) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }
}

private struct WordWrap: Layout {
    private func rows(_ subviews: Subviews, width: CGFloat) -> (points: [CGPoint], height: CGFloat) {
        var points = [CGPoint]()
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                x = 0
                y += lineHeight + 5
                lineHeight = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + 4
            lineHeight = max(lineHeight, size.height)
        }
        return (points, y + lineHeight)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        return CGSize(width: width, height: rows(subviews, width: width).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, point) in zip(subviews, rows(subviews, width: bounds.width).points) {
            view.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }
}
