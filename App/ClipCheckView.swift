import AppKit
import StudioKit
import SwiftUI
import UniformTypeIdentifiers

struct ClipCheckSelection: Codable, Hashable {
    let folder: URL
}

/// Where a new editor window starts. The check sets it just before it opens the document.
@MainActor enum EditorStart {
    private static var positions = [UUID:Double]()
    static func set(_ position: Double, for project: Project) { positions[project.firstClipID] = position }
    static func take(_ project: Project) -> Double? { positions.removeValue(forKey:project.firstClipID) }
}

struct ClipCheckCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Check Clips…") {
            if let folder = Self.chooseFolder() { openWindow(value:ClipCheckSelection(folder:folder)) }
        }.keyboardShortcut("k",modifiers:[.shift,.command])
    }

    static func chooseFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.title = String(localized:"Choose a Folder of Clips")
        panel.prompt = String(localized:"Check")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// Reads the folder without a project. A finding opens its take in Clips at the frame.
struct ClipCheckView: View {
    let selection: ClipCheckSelection?
    @Environment(\.newDocument) private var makeDocument
    @Environment(\.openWindow) private var openWindow
    @State private var report: ClipCheck.Report?
    @State private var rows = [ClipCheck.Row]()
    @State private var limits = ClipCheck.Limits()
    @State private var limitsName: String?
    @State private var selected: ClipCheck.Row.ID?
    @State private var progress = 0.0
    @State private var failure: String?
    @State private var issue: String?
    @State private var opening = false
    @State private var pass = 0

    private struct Pass: Hashable { var selection: ClipCheckSelection?; var number: Int }

    var body: some View {
        VStack(spacing:0) {
            if let folder = selection?.folder {
                header(folder)
                Divider()
                if report != nil {
                    table(folder)
                    Divider()
                    detail(folder)
                } else if let failure {
                    ContentUnavailableView("Couldn’t Check Folder",systemImage:"exclamationmark.triangle",
                                           description:Text(studioString(failure)))
                } else {
                    ProgressView(value:progress) { Text("Checking clips…") }
                        .frame(maxWidth:300).frame(maxWidth:.infinity,maxHeight:.infinity)
                }
            } else {
                Button("Choose Folder…") {
                    if let folder = ClipCheckCommand.chooseFolder() { openWindow(value:ClipCheckSelection(folder:folder)) }
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }
        .frame(minWidth:720,minHeight:440)
        .tint(Theme.accent)
        .task(id:Pass(selection:selection,number:pass)) { await check() }
        .alert("The clip could not be opened.",isPresented:Binding(get:{ issue != nil },set:{ if !$0 { issue = nil } })) {
            Button("OK") { issue = nil }
        } message: { Text(studioString(issue ?? "")) }
    }

    private func header(_ folder: URL) -> some View {
        HStack(spacing:10) {
            Label(folder.lastPathComponent,systemImage:"folder").font(.headline).lineLimit(1).truncationMode(.middle)
            if let report {
                Text("\(report.rows.count) takes · \(report.flagged) flagged · \(report.failed) unreadable")
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer()
            if let limitsName { Text(verbatim:limitsName).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            Button("Limits…",action:chooseLimits).help("Choose a JSON file with limits and the names of loops.")
            Button("Save Report…",action:save).disabled(report == nil)
            Button("Check Again",systemImage:"arrow.clockwise") { pass += 1 }
        }.padding(12)
    }

    private func table(_ folder: URL) -> some View {
        Table(rows,selection:$selected) {
            TableColumn("Clip") { row in
                Label {
                    Text(verbatim:row.title).lineLimit(1).truncationMode(.middle)
                } icon: {
                    Image(systemName:row.error != nil ? "xmark.octagon.fill" : row.findings.isEmpty ? "checkmark.circle" : "exclamationmark.triangle.fill")
                        .foregroundStyle(row.error != nil ? Color.red : row.findings.isEmpty ? .secondary : .orange)
                }
            }.width(min:130,ideal:230)
            TableColumn("Worst finding") { row in
                if row.error != nil { Text("Could not be read") }
                else if let worst = row.worst { Text(verbatim:Self.name(worst.check) + Self.value(worst)) }
                else { Text("None").foregroundStyle(.secondary) }
            }.width(min:140,ideal:200)
            TableColumn("Joint") { Text(verbatim:$0.worst?.joint ?? "").lineLimit(1) }.width(min:70,ideal:100)
            TableColumn("Frame") { Text(verbatim:$0.worst.map { String($0.frame) } ?? "").monospacedDigit() }.width(56)
            TableColumn("Planted, L / R") { row in
                Text(verbatim:row.feet.map { String(format:"%.0f%%",$0.plantedPercent) }.joined(separator:" / ")).monospacedDigit()
            }.width(min:90,ideal:100)
            TableColumn("Slide, cm/s") { row in
                Text(verbatim:row.feet.map { $0.slideCmPerSecond.map { String(format:"%.1f",$0) } ?? "–" }.joined(separator:" / ")).monospacedDigit()
            }.width(min:80,ideal:90)
        }
        .contextMenu(forSelectionType:ClipCheck.Row.ID.self) { ids in
            if let row = row(ids.first), row.error == nil { Button("Open in Clips") { open(row,row.worst,folder) } }
        } primaryAction: { ids in
            if let row = row(ids.first), row.error == nil { open(row,row.worst,folder) }
        }
    }

    @ViewBuilder private func detail(_ folder: URL) -> some View {
        ScrollView {
            VStack(alignment:.leading,spacing:8) {
                if let row = row(selected) {
                    HStack {
                        Text(verbatim:row.title).font(.headline).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Open in Clips") { open(row,row.worst,folder) }.disabled(opening || row.error != nil)
                    }
                    if let error = row.error { Text(studioString(error)) }
                    ForEach(Array(row.findings.enumerated()),id:\.offset) { _,finding in
                        Button { open(row,finding,folder) } label: {
                            HStack {
                                Image(systemName:"arrow.right.circle.fill").foregroundStyle(Theme.accent)
                                Text(verbatim:Self.name(finding.check) + Self.value(finding))
                                Text(verbatim:finding.joint).foregroundStyle(.secondary)
                                Spacer()
                                Text("Frame \(finding.frame)").monospacedDigit()
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(opening).help("Open this take in Clips at the frame.")
                    }
                    if row.error == nil {
                        if row.findings.isEmpty { Text("Nothing passed a limit.").foregroundStyle(.secondary) }
                        if let gap = row.loopGapCm, let bend = row.loopGapDegrees {
                            Text("Loop gap: \(gap.value,format:.number.precision(.fractionLength(1))) cm, \(bend.value,format:.number.precision(.fractionLength(1)))°")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Text("A foot that slides fast is not counted as planted. Read the slide beside the planted share.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else { Text("Select a clip to see its findings.").foregroundStyle(.secondary) }
                ForEach(Array((report?.notes ?? []).enumerated()),id:\.offset) { Text(verbatim:$0.element).font(.caption).foregroundStyle(.secondary) }
            }.padding(12).frame(maxWidth:.infinity,alignment:.leading)
        }.frame(height:170)
    }

    private func row(_ id: ClipCheck.Row.ID?) -> ClipCheck.Row? { id.flatMap { id in rows.first { $0.id == id } } }

    static func name(_ check: ClipCheck.Finding.Check) -> String {
        switch check {
        case .jointJump: String(localized:"Joint jump")
        case .footSlide: String(localized:"Foot slide")
        case .rootPop: String(localized:"Root pop")
        case .loopGap: String(localized:"Loop gap")
        case .loopAngle: String(localized:"Loop angle")
        case .frozenJoint: String(localized:"Frozen joint")
        }
    }

    static func value(_ finding: ClipCheck.Finding) -> String {
        guard let value = finding.value else { return "" }
        let unit = switch finding.check {
        case .jointJump, .loopAngle: "°"
        case .footSlide: " cm/s"
        default: " cm"
        }
        return " " + String(format:"%.1f",value) + unit
    }

    private func check() async {
        guard let folder = selection?.folder else { return }
        report = nil; rows = []; failure = nil; progress = 0
        let limits = limits
        let (steps,feed) = AsyncStream.makeStream(of:Double.self,bufferingPolicy:.bufferingNewest(1))
        let job = Task.detached(priority:.userInitiated) {
            defer { feed.finish() }
            return try ClipCheck.run(folder,limits:limits) { done,total in feed.yield(Double(done)/Double(total)) }
        }
        do {
            let result = try await withTaskCancellationHandler {
                for await step in steps { progress = step }
                return try await job.value
            } onCancel: { job.cancel() }
            guard !Task.isCancelled else { return }
            rows = result.rows.enumerated().sorted { ($1.element.severity,$0.offset) < ($0.element.severity,$1.offset) }.map(\.element)
            report = result
            if row(selected) == nil { selected = rows.first?.id }
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    private func open(_ row: ClipCheck.Row,_ finding: ClipCheck.Finding?,_ folder: URL) {
        guard !opening else { return }
        opening = true
        let limits = limits
        Task {
            defer { opening = false }
            do {
                let snapshot = try await Task.detached(priority:.userInitiated) {
                    let project = try ClipCheck.project(row,in:folder,limits:limits)
                    return StudioDocumentSnapshot(project:project,history:try HistoryTimeline(data:project.encoded(),tool:Studio.cli))
                }.value
                EditorStart.set((Double(finding?.frame ?? 0)+0.5)/Double(max(1,row.frames)),for:snapshot.project)
                makeDocument(StudioDocument(example:snapshot))
            } catch { issue = error.localizedDescription }
        }
    }

    private func chooseLimits() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            limits = try ClipCheck.Limits(data:Data(contentsOf:url))
            limitsName = url.lastPathComponent
            pass += 1
        } catch { issue = error.localizedDescription }
    }

    private func save() {
        guard let report else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "report.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try report.json().write(to:url,options:.atomic) } catch { issue = error.localizedDescription }
    }
}
