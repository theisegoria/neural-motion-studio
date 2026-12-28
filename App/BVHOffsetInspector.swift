import SwiftUI
import StudioKit

/// Shown only when the readings of a BVH offset and position channel differ.
struct BVHOffsetInspector: View {
    let document: StudioDocument
    @Environment(\.undoManager) private var undo
    @State private var conflicts = (root: false, below: false)

    private struct Source: Equatable { let name: String?; let bytes: Data?; let clips: Int }

    private var source: Source {
        let p = document.project
        return Source(name:p.inputName,bytes:p.input,clips:p.additionalClips?.count ?? 0)
    }

    var body: some View {
        let reading = document.project.bvhOffsets ?? .add
        Group {
            if conflicts.root || (conflicts.below && reading == .add) {
                Picker("BVH root",selection:Binding(get:{ reading },set:{ choose($0) })) {
                    Text("Position channel").tag(BVHOffsets.replace)
                    Text("Offset plus channel").tag(BVHOffsets.addRoot)
                    if reading == .add { Text("Added at every joint").tag(BVHOffsets.add) }
                }
                Text(note(reading)).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true)
            }
        }
        .task(id:source) {
            let project = document.project.withoutHistory
            let worker = Task.detached { try project.bvhOffsetConflicts() }
            let found = await withTaskCancellationHandler { try? await worker.value } onCancel: { worker.cancel() }
            if !Task.isCancelled { conflicts = found ?? (false,false) }
        }
    }

    private func note(_ reading: BVHOffsets) -> LocalizedStringKey {
        switch reading {
        case .replace: "The root has an offset and a position channel. The channel is used alone."
        case .addRoot: "The root has an offset and a position channel. The two are added."
        case .add: "This project adds offsets to position channels, as it did when it was saved. If bones look too long, choose Position channel."
        }
    }

    private func choose(_ reading: BVHOffsets) {
        var project = document.project
        guard project.bvhOffsets ?? .add != reading else { return }
        project.bvhOffsets = reading == .add ? nil : reading
        // Saved runs were trained on the other poses, as after any change of the clips.
        project.trainingHistory = nil
        document.change(project,undo:undo,name:studioString("Change BVH Offsets"))
    }
}
