import AVKit
import Observation
import Photos
import SwiftUI
import UIKit

/// Owns one temporary export. A save in progress keeps the file alive even
/// if the user leaves the preview before Photos has finished copying it.
final class PreviewMovie {
    let url: URL
    let revision: Int

    init(url: URL, revision: Int) {
        self.url = url
        self.revision = revision
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

@MainActor @Observable
final class PreviewRender {
    private(set) var movie: PreviewMovie?
    private(set) var progress = 0.0
    private(set) var errorMessage: String?
    private var generation = 0

    func cached(for take: DirectedTake) -> PreviewMovie? {
        guard movie?.revision == take.revision else { return nil }
        return movie
    }

    func render(_ take: DirectedTake, using bridge: any V2ExportBridge, dna: CreatorDNA?) async {
        guard take.plan.outputFormat == .video, cached(for: take) == nil else { return }
        let revision = take.revision
        generation += 1
        let request = generation
        movie = nil
        errorMessage = nil
        progress = 0
        do {
            let url = try await bridge.exportVideo(
                plan: take.plan, voiceoverURL: take.voiceoverURL, talkingHeadURL: take.talkingHeadURL,
                pinnedURLs: take.pinned?.urls ?? [], words: take.words, creatorDNA: dna
            ) { [weak self] value in
                Task { @MainActor in
                    guard let self, self.generation == request else { return }
                    self.progress = max(self.progress, min(1, value))
                }
            }
            let result = PreviewMovie(url: url, revision: revision)
            guard !Task.isCancelled, revision == take.revision, generation == request else { return }
            movie = result
            progress = 1
        } catch {
            guard !Task.isCancelled, revision == take.revision, generation == request else { return }
            errorMessage = error.localizedDescription
        }
    }
}

/// Preview & Export: the directed beats (or carousel slides) with 1-tap fixes.
/// Every fix silently teaches the creator's DNA.
struct V2PreviewView: View {
    let take: DirectedTake
    let director: OneTapDirector
    let exportBridge: any V2ExportBridge

    @State private var exporting = false
    @State private var progress: Double = 0
    @State private var message: String?
    @State private var render = PreviewRender()
    @State private var retry = 0
    @State private var player = AVQueuePlayer()
    @State private var looper: AVPlayerLooper?

    private var plan: DirectResponse { take.plan }

    var body: some View {
        List {
            if plan.outputFormat == .video { previewSection }
            if let report = plan.retentionReport {
                RetentionScoreCard(report: report)
            }
            summarySection
            if plan.outputFormat == .carousel {
                carouselSection
            } else {
                beatsSection
            }
        }
        .navigationTitle("Preview & Export")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(exporting)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            exportButton.background(.regularMaterial)
        }
        .task(id: [take.revision, retry]) {
            guard plan.outputFormat == .video else { return }
            stopPlayback()
            await render.render(take, using: exportBridge, dna: director.store.activeDNA)
            guard !Task.isCancelled, let movie = render.cached(for: take) else { return }
            let audio = AVAudioSession.sharedInstance()
            do {
                try audio.setCategory(.playback, mode: .moviePlayback)
                try audio.setActive(true)
            } catch {
                message = error.localizedDescription
            }
            looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: movie.url))
            player.play()
        }
        .onDisappear {
            stopPlayback()
            if plan.outputFormat == .video {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
        .cutAlert($message)
    }

    // MARK: - Sections

    private func stopPlayback() {
        player.pause()
        looper?.disableLooping()
        looper = nil
        player.removeAllItems()
    }

    private var previewSection: some View {
        Section {
            Color.black
                .aspectRatio(9.0 / 16, contentMode: .fit)
                .overlay {
                    if render.cached(for: take) != nil {
                        VideoPlayer(player: player)
                    } else if let error = render.errorMessage {
                        VStack(spacing: 18) {
                            Text(error).multilineTextAlignment(.center)
                            Button("Retry preview") { retry += 1 }.buttonStyle(.bordered)
                        }
                        .foregroundStyle(.white).padding()
                    } else {
                        VStack(spacing: 12) {
                            ProgressView(value: render.progress).tint(.white)
                            Text("Rendering preview \(Int(render.progress * 100))%")
                                .font(.subheadline.monospacedDigit()).foregroundStyle(.white)
                        }
                        .padding(28)
                    }
                }
                .frame(maxWidth: 300)
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .frame(maxWidth: .infinity)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
        }
    }

    private var summarySection: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    let summary = plan.fulfillmentSummary
                    SummaryChip(source: .cameraRoll, count: summary.cameraRollCount)
                    SummaryChip(source: .aiVideo, count: summary.aiVideoCount)
                    SummaryChip(source: .stockVideo, count: summary.stockCount)
                    SummaryChip(source: .memeClip, count: summary.memeCount)
                    SummaryChip(source: .talkingHead, count: plan.beats.filter { $0.source == .talkingHead }.count)
                    if summary.cardCount > 0 { SummaryChip(source: .textCard, count: summary.cardCount) }
                }
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        } footer: {
            if let dna = director.store.activeDNA {
                Text("Directed in your “\(CreatorDNASheet.title(for: dna))” style. Fixes below teach CutRoll your taste.")
            }
        }
    }

    private var beatsSection: some View {
        Section("Beats") {
            ForEach(plan.beats) { beat in
                BeatRow(
                    beat: beat,
                    transcript: take.transcript(for: beat),
                    canSwap: take.canSwap(beat),
                    hasMeme: take.hasMeme(beat),
                    swap: { swapBeat(beat) },
                    removeOverlay: { removeOverlay(beat) },
                    rejectMeme: { rejectMeme(beat) }
                )
            }
            if plan.beats.isEmpty {
                Text("The director returned no beats. Go back and record again.").foregroundStyle(.secondary)
            }
        }
    }

    private var carouselSection: some View {
        Section("Slides") {
            TabView {
                ForEach(plan.carouselSlides.sorted { $0.index < $1.index }) { slide in
                    SlideCard(slide: slide).padding(.horizontal, 24).padding(.bottom, 36)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            .frame(height: 520)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
    }

    private var exportButton: some View {
        Button {
            exporting = true
            Task { await export() }
        } label: {
            HStack {
                if exporting && plan.outputFormat == .video {
                    ProgressView().tint(.black)
                    Text("Saving…")
                } else if exporting {
                    ProgressView(value: progress).progressViewStyle(.circular).tint(.black)
                    Text("Exporting… \(Int(progress * 100))%")
                } else {
                    Label(plan.outputFormat == .carousel ? "Export Slides" : "Export & Save",
                          systemImage: "square.and.arrow.down")
                }
            }
            .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 8)
        }
        .buttonStyle(.borderedProminent).controlSize(.large).foregroundStyle(.black)
        .disabled(exporting || (plan.outputFormat == .video && render.cached(for: take) == nil))
        .padding()
    }

    // MARK: - Actions

    private func swapBeat(_ beat: EDLBeat) {
        guard let original = take.swap(beatId: beat.id) else { return }
        director.sendFeedback(.swappedBeat, beat: original)
    }

    private func removeOverlay(_ beat: EDLBeat) {
        guard let original = take.removeOverlay(beatId: beat.id) else { return }
        director.sendFeedback(.deletedOverlay, beat: original, overlayType: original.overlay?.type)
    }

    private func rejectMeme(_ beat: EDLBeat) {
        guard let original = take.rejectMeme(beatId: beat.id) else { return }
        director.sendFeedback(
            .rejectedMeme, beat: original,
            overlayType: original.overlay?.type,
            memeId: original.overlay?.memeId,
            notes: original.source == .memeClip ? original.remoteAssetURL : nil
        )
    }

    private func export() async {
        defer { exporting = false; progress = 0 }
        let plan = take.plan
        let dna = director.store.activeDNA
        let report: @Sendable (Double) -> Void = { value in
            Task { @MainActor in progress = value }
        }
        do {
            let files: [URL]
            let isVideo = plan.outputFormat == .video
            let movie = render.cached(for: take)
            if isVideo {
                guard let movie else { return }
                files = [movie.url]
            } else {
                let aspect = plan.templateId
                    .flatMap { id in director.store.templates.first { $0.templateId == id }?.targetAspect } ?? .feed
                files = try await exportBridge.exportCarousel(
                    plan: plan, creatorDNA: dna, targetAspect: aspect, progress: report
                )
            }
            defer { withExtendedLifetime(movie) {} }
            try await saveToPhotos(files, isVideo: isVideo)
            // Confirms the creator kept this mix; the dominant source moves up.
            let sources = isVideo ? plan.beats.map(\.source) : plan.carouselSlides.map(\.source)
            let dominant = Dictionary(grouping: sources, by: { $0 }).max { $0.value.count < $1.value.count }?.key
            director.sendFeedback(.exported, source: dominant, templateId: plan.templateId)
            message = isVideo ? "Saved to Camera Roll." : "Saved \(files.count) slides to Camera Roll."
        } catch {
            message = error.localizedDescription
        }
    }

    private func saveToPhotos(_ files: [URL], isVideo: Bool) async throws {
        let permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard permission == .authorized || permission == .limited else {
            throw CutError.message("Allow CutRoll to add to Photos in Settings.")
        }
        try await PHPhotoLibrary.shared().performChanges {
            for file in files {
                PHAssetCreationRequest.forAsset().addResource(with: isVideo ? .video : .photo, fileURL: file, options: nil)
            }
        }
    }
}

// MARK: - Rows

private struct BeatRow: View {
    let beat: EDLBeat
    let transcript: String
    let canSwap: Bool
    let hasMeme: Bool
    let swap: () -> Void
    let removeOverlay: () -> Void
    let rejectMeme: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            BeatThumbnail(beat: beat)
            VStack(alignment: .leading, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        badges
                        Spacer(minLength: 0)
                        timestamp
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        badges
                        timestamp
                    }
                }
                Text(transcript).font(.subheadline)
                    .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                if let text = beat.overlay?.text, !text.isEmpty {
                    Text("“\(text)”").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                HStack(spacing: 14) {
                    Button("Swap", systemImage: "arrow.triangle.2.circlepath", action: swap)
                        .disabled(!canSwap)
                    if beat.overlay != nil && beat.overlay?.type != .memePopup {
                        Button("Remove overlay", systemImage: "rectangle.slash", action: removeOverlay)
                    }
                    if hasMeme {
                        Button("No meme", systemImage: "hand.thumbsdown", action: rejectMeme)
                    }
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderless)
                .labelStyle(.titleAndIcon)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var badges: some View {
        SourceBadge(source: beat.source)
        if let overlay = beat.overlay, overlay.type != .none {
            OverlayBadge(type: overlay.type)
        }
    }

    private var timestamp: some View {
        Text(Self.timecode(beat.startMs)).font(.caption.monospacedDigit())
            .foregroundStyle(.secondary).fixedSize()
    }

    static func timecode(_ ms: Int) -> String {
        let seconds = Double(ms) / 1000
        return String(format: "%d:%04.1f", Int(seconds) / 60, seconds.truncatingRemainder(dividingBy: 60))
    }
}

private struct SlideCard: View {
    let slide: CarouselSlide

    var body: some View {
        let accent = UIColor(hex: slide.accentColorHex).map(Color.init(uiColor:)) ?? Color.accentColor
        ZStack(alignment: .bottomLeading) {
            if let id = slide.assetLocalIdentifier {
                AssetImage(identifier: id, size: CGSize(width: 600, height: 750))
            } else {
                LinearGradient(colors: [accent.opacity(0.55), .black], startPoint: .topLeading, endPoint: .bottomTrailing)
            }
            LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 8) {
                SourceBadge(source: slide.source)
                Rectangle().fill(accent).frame(width: 44, height: 4)
                Text(slide.headline).font(.title2.bold()).foregroundStyle(.white)
                Text(slide.body).font(.subheadline).foregroundStyle(.white.opacity(0.85)).lineLimit(5)
            }
            .padding(20)
        }
        .aspectRatio(0.8, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .overlay(alignment: .topTrailing) {
            Text("\(slide.index + 1)").font(.caption.bold()).padding(8)
                .background(.ultraThinMaterial, in: Circle()).padding(12)
        }
    }
}

private struct SummaryChip: View {
    let source: BeatSource
    let count: Int

    var body: some View {
        if count > 0 {
            HStack(spacing: 4) {
                Image(systemName: source.badgeIcon)
                Text("\(count) \(source.badgeTitle)")
            }
            .font(.caption.weight(.semibold))
            .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            .padding(.vertical, 5).padding(.horizontal, 9)
            .background(source.badgeColor.opacity(0.18), in: Capsule())
            .foregroundStyle(source.badgeColor)
        }
    }
}

struct SourceBadge: View {
    let source: BeatSource

    var body: some View {
        Label(source.badgeTitle, systemImage: source.badgeIcon)
            .font(.caption2.weight(.bold))
            .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            .padding(.vertical, 3).padding(.horizontal, 7)
            .background(source.badgeColor.opacity(0.2), in: Capsule())
            .foregroundStyle(source.badgeColor)
    }
}

private struct OverlayBadge: View {
    let type: OverlayType

    var body: some View {
        Label(type.badgeTitle, systemImage: "square.on.square")
            .font(.caption2.weight(.bold))
            .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            .padding(.vertical, 3).padding(.horizontal, 7)
            .background(Color.secondary.opacity(0.18), in: Capsule())
    }
}

/// Camera-roll thumbnail, or a symbol for generated/remote footage.
private struct BeatThumbnail: View {
    let beat: EDLBeat

    var body: some View {
        ZStack {
            if beat.source == .cameraRoll, let id = beat.assetLocalIdentifier {
                AssetImage(identifier: id, size: CGSize(width: 192, height: 192))
            } else {
                beat.source.badgeColor.opacity(0.18)
                Image(systemName: beat.source.badgeIcon).font(.title3).foregroundStyle(beat.source.badgeColor)
            }
        }
        .frame(width: 64, height: 86)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

private struct AssetImage: View {
    let identifier: String
    let size: CGSize
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color.secondary.opacity(0.15)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "film").foregroundStyle(.secondary)
            }
        }
        .task(id: identifier) {
            image = nil
            let loaded = await Self.fetch(identifier, size: size)
            if !Task.isCancelled { image = loaded }
        }
    }

    private static func fetch(_ identifier: String, size: CGSize) async -> UIImage? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
        else { return nil }
        return await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            PHImageManager.default().requestImage(
                for: asset, targetSize: size, contentMode: .aspectFill, options: options
            ) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }
}

// MARK: - Badge vocabulary

extension BeatSource {
    var badgeTitle: String {
        switch self {
        case .cameraRoll: "Camera Roll"
        case .aiVideo: "AI B-Roll"
        case .stockVideo: "Stock"
        case .memeClip: "Meme"
        case .backdrop: "Backdrop"
        case .textCard: "Card"
        case .talkingHead: "You"
        }
    }

    var badgeIcon: String {
        switch self {
        case .cameraRoll: "photo.on.rectangle"
        case .aiVideo: "sparkles"
        case .stockVideo: "film.stack"
        case .memeClip: "face.smiling"
        case .backdrop: "rectangle.fill"
        case .textCard: "textformat"
        case .talkingHead: "person.crop.rectangle"
        }
    }

    var badgeColor: Color {
        switch self {
        case .cameraRoll: .green
        case .aiVideo: .purple
        case .stockVideo: .blue
        case .memeClip: .orange
        case .backdrop: .gray
        case .textCard: .teal
        case .talkingHead: .pink
        }
    }
}

extension OverlayType {
    var badgeTitle: String {
        switch self {
        case .none: "None"
        case .memePopup: "Meme pop-up"
        case .calloutCard: "Callout"
        case .headlineCard: "Headline"
        case .statBadge: "Stat"
        case .sticker: "Sticker"
        }
    }
}
