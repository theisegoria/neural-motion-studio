import Foundation
import SwiftUI
import StudioKit
import UniformTypeIdentifiers

struct RetargetInspector: View {
    let document: StudioDocument
    let report: RetargetReport?
    var derived: DerivedUse?
    @Environment(\.undoManager) private var undo
    @State private var importing = false
    @State private var editing = false
    @State private var draft = ""
    @State private var error: String?
    @State private var working = false

    var body: some View {
        InspectorHeader("Retarget")
        HStack {
            Button("Load Rig…") { importing = true }
            Button("Edit Rig…") { edit() }
            if working { ProgressView().controlSize(.mini) }
        }
        .disabled(working)
        .help("Choose rig JSON, or a .glb or .gltf skeleton. Rest rotations are read from glTF joints.")
        .fileImporter(isPresented:$importing,allowedContentTypes:[.json]+["glb","gltf"].compactMap { UTType(filenameExtension:$0) }) { result in
            switch result {
            case .success(let url): apply(url:url)
            case .failure(let issue): error = issue.localizedDescription
            }
        }
        .sheet(isPresented:$editing) {
            VStack(alignment:.leading,spacing:12) {
                Text("Target rig and chains").font(.headline)
                Text("Edit local offsets in metres, chain names and reference rotations in JSON. The original clips stay embedded.")
                    .foregroundStyle(.secondary)
                TextEditor(text:$draft).font(.body.monospaced()).disabled(working)
                if let error { Text(studioString(error)).foregroundStyle(.red).lineLimit(3) }
                HStack {
                    Spacer()
                    Button("Cancel") { editing = false; error = nil }.keyboardShortcut(.cancelAction)
                    Button("Apply Rig") { apply(url:nil) }.keyboardShortcut(.defaultAction)
                }.disabled(working)
            }.padding().frame(minWidth:570,minHeight:460)
        }
        if let error, !editing { Text(studioString(error)).font(.caption).foregroundStyle(.red) }
        if let file = document.project.targetName {
            Text(file).font(.caption.weight(.semibold)).lineLimit(1).truncationMode(.middle)
            Toggle("Preserve plants",isOn:Binding(get:{document.project.preservePlants},set:{ value in
                var next = document.project
                next.preservePlants = value
                document.change(next,undo:undo,name:studioString("Preserve plants"))
            })).toggleStyle(.switch).controlSize(.small)
            InspectorToggle(document:document,key:"retargetHands",label:"Pin tagged hands")
            Text("Use hand.left and hand.right tags in Clips to preserve root-relative wrist positions.")
                .font(.caption).foregroundStyle(.secondary)
            if let report { summary(report) }
            DerivedStoreRow(use:derived)
            Button("Remove target") {
                var next = document.project
                next.removeTarget()
                document.change(next,undo:undo,name:studioString("Remove target"))
                error = nil
            }.disabled(working)
        }
    }

    private func summary(_ stats: RetargetReport) -> some View {
        VStack(alignment:.leading,spacing:5) {
            LabeledContent("Leg scale",value:stats.legScale.formatted(.number.precision(.fractionLength(3))))
            LabeledContent("Mapped chains",value:String(stats.mappedChains.count))
            if let plants = stats.plants {
                if let speed = plants.afterMetersPerSecond {
                    LabeledContent("Target drift · cm/s",value:(speed*100).formatted(.number.precision(.fractionLength(3))))
                }
                LabeledContent("Unreachable frames",value:String(plants.unreachableFrames.count))
            }
            if let p95 = stats.handP95Meters {
                LabeledContent("Wrist p95 · cm",value:(p95*100).formatted(.number.precision(.fractionLength(2))))
                LabeledContent("Unreachable wrists",value:String(stats.unreachableHands))
            }
            if !stats.dropped.isEmpty { LabeledContent("Dropped",value:stats.dropped.joined(separator:", ")) }
            if !stats.atRest.isEmpty { LabeledContent("At rest",value:stats.atRest.joined(separator:", ")) }
        }.font(.caption.monospacedDigit())
    }

    private func edit() {
        let p = document.project
        working = true; error = nil
        Task {
            defer { working = false }
            do {
                let data = try await Task.detached { try p.rigTemplate() }.value
                guard p == document.project else { throw StudioError("Project changed during import. Please retry.") }
                draft = String(decoding:data,as:UTF8.self)
                editing = true
            } catch { self.error = error.localizedDescription }
        }
    }

    private func apply(url: URL?) {
        let input = document.project
        let json = draft
        working = true; error = nil
        Task {
            defer { working = false }
            do {
                let next = try await Task.detached {
                    var next = input
                    if let url {
                        let scope = url.startAccessingSecurityScopedResource()
                        defer { if scope { url.stopAccessingSecurityScopedResource() } }
                        try next.setTarget(Data(contentsOf:url),filename:url.lastPathComponent)
                    } else {
                        try next.setTarget(Data(json.utf8),filename:input.targetName ?? "retarget.json")
                    }
                    // Validate privately. The document might change before this rig is accepted.
                    _ = try Engine.stage(next.withoutHistory,page:0,mode:0,time:0,session:MotionCache())
                    return next
                }.value
                guard input == document.project else { throw StudioError("Project changed during import. Please retry.") }
                document.change(next,undo:undo,name:studioString("Apply Rig"))
                editing = false
            } catch { self.error = error.localizedDescription }
        }
    }
}
