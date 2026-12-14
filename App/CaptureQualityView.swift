import StudioKit
import SwiftUI

struct CaptureSelection: Codable, Hashable {
    let url: URL
}

/// The window reads a take without creating a project or appending to benchmark history.
struct CaptureQualityView: View {
    let selection: CaptureSelection?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openDocument) private var openDocument
    @State private var report: CaptureImport.Report?
    @State private var failure: String?
    @State private var importing = false

    var body: some View {
        Group {
            if let selection {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Label(selection.url.lastPathComponent, systemImage: "figure.walk.motion")
                            .font(.headline).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Import…") {
                            importing = true
                            Task {
                                defer { importing = false }
                                await CaptureImportCommand.importBundle(selection.url, open: openDocument)
                            }
                        }
                        .disabled(importing || report == nil)
                    }
                    if let report {
                        CaptureMetrics(report: report)
                    } else if let failure {
                        ContentUnavailableView("Couldn’t Read Take", systemImage: "exclamationmark.triangle",
                                               description: Text(failure))
                    } else {
                        ProgressView("Checking capture…").frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .padding(20)
                .task(id: selection) { await load(selection.url) }
            } else {
                Button("Choose Capture…") {
                    if let url = CaptureImportCommand.chooseBundle() { openWindow(value: CaptureSelection(url: url)) }
                }
            }
        }
        .frame(minWidth: 470, minHeight: 370)
    }

    private func load(_ url: URL) async {
        failure = nil
        report = nil
        let job = Task.detached(priority: .userInitiated) { try CaptureImport.report(url) }
        do {
            let result = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            if !Task.isCancelled { report = result }
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}

private struct CaptureMetrics: View {
    let report: CaptureImport.Report
    private struct Bone: Identifiable {
        let id: String
        let deviation: Double
    }

    private var bones: [Bone] {
        report.boneLengthVariance.map { Bone(id: $0.key, deviation: $0.value.squareRoot() * 1_000) }
            .sorted { $0.deviation == $1.deviation ? $0.id < $1.id : $0.deviation > $1.deviation }
    }

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
            GridRow {
                Text("Tracked frames")
                Text("\(report.trackedFrames) / \(report.rawFrames)")
                Text(report.trackedRatio, format: .percent.precision(.fractionLength(1)))
                    .foregroundStyle(.secondary)
            }
            GridRow {
                Text("Longest tracking gap")
                Text("\(report.longestGapFrames) frames")
                Text("\(report.longestGapSeconds, format: .number.precision(.fractionLength(3))) s")
                    .foregroundStyle(.secondary)
            }
            GridRow {
                Text("Foot contacts")
                Text("Left \(report.contacts[0])")
                Text("Right \(report.contacts[1])")
            }
        }
        .monospacedDigit()
        Divider()
        Text("Bone length variation").font(.headline)
        Table(bones) {
            TableColumn("Bone", value: \.id)
            TableColumn("Standard deviation (mm)") { bone in
                Text(bone.deviation, format: .number.precision(.fractionLength(3)))
                    .monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        Text("Measurements use the selected trim. Bones need at least two tracked samples.")
            .font(.caption).foregroundStyle(.secondary)
    }
}
