import RevenueCat
import SwiftUI

@main
struct CutRollApp: App {
    private let index: VectorIndex
    private let encoder: MobileCLIPEncoder
    @State private var library: CameraRollIndexer

    init() {
        let key = AppConfig.revenueCatAPIKey
        if !key.isEmpty, key != "REVENUECAT_PUBLIC_IOS_KEY_HERE", !Purchases.isConfigured {
            Purchases.configure(withAPIKey: key)
        }
        let directory = URL.applicationSupportDirectory
        let index = VectorIndex(directory: directory)
        let encoder = MobileCLIPEncoder(directory: directory)
        self.index = index
        self.encoder = encoder
        _library = State(initialValue: CameraRollIndexer(index: index, encoder: encoder))
    }

    var body: some Scene {
        WindowGroup {
            OneTapCaptureView(library: library, encoder: encoder, index: index, exportBridge: V2ExportPipeline())
                .tint(Color(red: 0.77, green: 0.96, blue: 0.35))
                .preferredColorScheme(.dark)
        }
    }
}
