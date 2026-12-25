import CompanionFormat
import MotionCaptureCore
import SwiftUI

struct PerformerWarning: View {
    let label: String

    var body: some View {
        if !CaptureFormat.acceptsPerformer(label) {
            Text("Shorten this label. It uses \(label.utf8.count) UTF-8 bytes. The limit is \(CaptureFormat.maximumPerformerBytes).")
                .font(.footnote).foregroundStyle(.red)
                .accessibilityIdentifier("performer-warning")
        }
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var pendingDeletion: [TakeStore.Entry]?

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                Section {
                    Picker("Frame rate", selection: $model.settings.frameRate) {
                        Text("30 Hz").tag(30.0)
                        Text("60 Hz").tag(60.0)
                    }
                    .accessibilityIdentifier("frame-rate")
                    Toggle("Reference video", isOn: $model.settings.referenceVideo).accessibilityIdentifier("reference-video-setting")
                    Toggle("Use camera pose (Vision) always", isOn: $model.settings.forceVision).accessibilityIdentifier("force-vision")
                    Toggle("Leave out joints that were never tracked", isOn: $model.settings.dropUntracked)
                    TextField("Default label, such as walk 1", text: $model.settings.performer).accessibilityIdentifier("default-performer")
                    PerformerWarning(label: model.settings.performer)
                } header: {
                    Text("Capture")
                } footer: {
                    Text("The reference video is an HEVC movie of the camera, stored inside the take. It is off unless you turn it on.")
                }
                Section {
                    Toggle("Smooth new takes", isOn: $model.settings.filterEnabled).accessibilityIdentifier("filter-default")
                    LabeledContent("Minimum cutoff") {
                        Slider(value: $model.settings.filterMinCutoff, in: 0.5...10)
                        Text(String(format: "%.1f Hz", model.settings.filterMinCutoff)).monospacedDigit()
                    }
                    LabeledContent("Speed response") {
                        Slider(value: $model.settings.filterBeta, in: 0...2)
                        Text(String(format: "%.2f", model.settings.filterBeta)).monospacedDigit()
                    }
                } header: {
                    Text("One Euro filter")
                } footer: {
                    Text("A lower cutoff smooths more when the body is still. A higher speed response follows fast moves more closely.")
                }
                Section("Storage") {
                    LabeledContent("Takes", value: "\(model.entries.count)").accessibilityIdentifier("take-count")
                    LabeledContent("Used", value: AppModel.size(model.storageBytes)).accessibilityIdentifier("storage-used")
                    Button("Delete all takes", role: .destructive) { pendingDeletion = model.entries }
                        .disabled(model.entries.isEmpty || !model.canDelete)
                        .accessibilityIdentifier("delete-all")
                }
                Section {
                    Button("Show the first-run notes") { model.firstRunDone = false }
                }
            }
            .navigationTitle("Settings")
            .onAppear { model.refresh() }
            .confirmationDialog("Delete the listed takes? Unsaved motion in Capture stays available. This cannot be undone.",
                                isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
                                titleVisibility: .visible, presenting: pendingDeletion) { confirmed in
                Button("Delete all takes", role: .destructive) { Task { await model.delete(confirmed) } }
                    .accessibilityIdentifier("delete-all-confirm")
            } message: { confirmed in
                Text("Takes selected: \(confirmed.count)")
            }
        }
    }
}
