import SwiftUI

struct RetentionScoreCard: View {
    let report: RetentionReport
    @State private var expanded = false

    var scoreText: String { "\(report.predictedHoldScore)/100" }
    var hasWarnings: Bool { !report.warnings.isEmpty }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            LabeledContent("Time to first word", value: "\(report.hookLatencyMs) ms")
            LabeledContent("Dead zones fixed", value: "\(report.deadZonesFixed)")
            LabeledContent("Average cut", value: String(format: "%.2f s", report.avgCutCadenceSec))
            LabeledContent("Loop tail", value: "\(report.loopTightnessMs) ms")
            ForEach(report.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
        } label: {
            HStack {
                Text("Predicted hold").font(.subheadline.bold())
                if hasWarnings { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                Spacer()
                Text(scoreText).bold().monospacedDigit()
            }
        }
        .font(.subheadline)
    }
}
