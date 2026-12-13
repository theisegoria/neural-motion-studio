import SwiftUI
import Charts
import StudioKit

struct OutputItem: Identifiable, Hashable {
    let id: String
    let title: String
    let destination: String
    let icon: String
    let detail: String
    init(_ key:String,_ title:String,_ path:String,_ icon:String,_ detail:String) {
        self.id = key; self.title = title; destination = path; self.icon = icon; self.detail = detail
    }
}

struct Sidebar: View {
    @Binding var page: Int
    var body: some View {
        List(selection:$page) {
            Section("Workspaces") {
                ForEach(Workspace.names,id: \.self) { name in
                    let i = Workspace.names.firstIndex(of:name) ?? 0
                    Label(LocalizedStringKey(name),systemImage:Workspace.icons[i]).tag(i)
                        .help("⌘\(i+1)").symbolRenderingMode(.hierarchical)
                }
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min:138,ideal:Theme.Size.sidebar,max:230)
    }
}

struct InspectorHeader: View {
    let title: LocalizedStringKey
    init(_ title: LocalizedStringKey) { self.title = title }
    var body: some View {
        HStack {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            Rectangle().fill(Theme.separator).frame(height:1)
        }.padding(.top,3)
    }
}

struct ExportList: View {
    @Binding var selection: String
    var body: some View {
        List(selection:$selection) {
            Section("Choose an output") {
                ForEach(Workspace.exports) { item in
                    HStack(spacing:12) {
                        Image(systemName:item.icon).font(.title2).frame(width:24)
                        VStack(alignment:.leading,spacing:4) {
                            Text(LocalizedStringKey(item.title)).font(.headline)
                            Text(LocalizedStringKey(item.detail)).font(.callout).foregroundStyle(.secondary)
                            Text(item.destination).font(.caption.monospaced())
                        }
                        Spacer()
                        if selection == item.id { Image(systemName:"checkmark.circle.fill") }
                    }.padding(.vertical,7).tag(item.id)
                }
            }
        }.listStyle(.inset)
    }
}

@MainActor @Observable final class TrainingRun {
    var status = "Ready"
    var fraction = 0.0
    var samples = [StudioKit.Measurement]()
    var report = [String:Double]()
    var paused = false
    var running = false
    var error: String?
    var iteration = 0
    private var gate = TrainingGate()
    private var operation: Task<Void,Never>?

    func train(_ p: Project) {
        guard !running else { return }
        gate = TrainingGate()
        let handle = gate
        fraction = 0; samples = []; report = [:]; error = nil; paused = false
        iteration += 1; running = true; status = "Preparing run"
        let run = iteration
        let receive: @MainActor @Sendable (Double,String,StudioKit.Measurement?) -> Void = { [weak self] progress,title,sample in
            guard let self, self.iteration == run else { return }
            self.fraction = progress
            if self.running { self.status = title }
            if let sample { self.samples.append(sample) }
        }
        let worker = Task.detached(priority:.userInitiated) {
            try Engine.train(p) { fraction,title,sample in
                try handle.check()
                Task { @MainActor in receive(fraction,title,sample) }
            }
        }
        operation = Task {
            defer { running = false; paused = false }
            do {
                report = try await withTaskCancellationHandler { try await worker.value } onCancel: {
                    handle.cancel(); worker.cancel()
                }
                try Task.checkCancellation()
                status = "Evaluation complete"
                fraction = 1
            } catch is CancellationError { status = "Cancelled" }
            catch { status = "Run failed"; self.error = error.localizedDescription }
        }
    }

    func toggle() { paused.toggle(); gate.pause(paused) }
    func cancel() { gate.cancel(); operation?.cancel() }
}

struct TrainingBoard: View {
    let run: TrainingRun
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:14) {
                HStack {
                    Label("Run \(max(1,run.iteration))",systemImage:"chart.line.uptrend.xyaxis").font(.headline)
                    Spacer()
                    Text(LocalizedStringKey(run.paused ? "Paused":run.status)).foregroundStyle(.secondary)
                }
                ProgressView(value:run.fraction).accessibilityLabel("Training progress")
                if let error = run.error { Label(error,systemImage:"exclamationmark.triangle").foregroundStyle(.secondary) }
                ForEach(Workspace.series,id:\.self) { key in
                    let series = run.samples.filter { $0.name == key }
                    VStack(alignment:.leading,spacing:4) {
                        HStack {
                            Text(LocalizedStringKey(key)).font(.subheadline.weight(.semibold))
                            Spacer()
                            if let last = series.last { Text(String(format:"%.6g",last.value)).font(.caption.monospacedDigit()) }
                        }
                        if series.isEmpty {
                            Text("Start a run to collect measurements.").font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth:.infinity,minHeight:46,alignment:.leading)
                        } else {
                            Chart(series) { point in
                                LineMark(x:.value("Sample",point.step),y:.value("Value",point.value))
                                    .foregroundStyle(Theme.accent)
                            }.frame(height:76).accessibilityLabel(Text(LocalizedStringKey(key)))
                        }
                    }
                }
                Divider()
                Text("Evaluation").font(.headline)
                if run.report.isEmpty { Text("—").foregroundStyle(.secondary) }
                else {
                    Grid(alignment:.leading,horizontalSpacing:20,verticalSpacing:7) {
                        ForEach(run.report.keys.sorted(),id:\.self) { key in
                            GridRow {
                                Text(LocalizedStringKey("metric."+key))
                                    .foregroundStyle(.secondary)
                                Text(String(format:"%.6g",run.report[key] ?? 0)).monospacedDigit().textSelection(.enabled)
                            }
                        }
                    }.font(.callout)
                }
            }.padding(18)
        }
    }
}

struct InspectorToggle: View {
    let document: StudioDocument
    let key: String
    let label: String
    var initial: Double = 0
    @Environment(\.undoManager) private var undo
    var body: some View {
        Toggle(LocalizedStringKey(label),isOn:Binding(get:{(document.project.values[key] ?? initial) > 0.5},set:{ enabled in
            var next = document.project
            next[key] = enabled ? 1:0
            document.change(next,undo:undo,name:label)
        })).toggleStyle(.switch).controlSize(.small)
    }
}

struct ParameterRow: View {
    let control: Control
    let document: StudioDocument
    @Environment(\.undoManager) private var undo
    @State private var draft: Double?
    private var value: Double { draft ?? document.project.values[control.key] ?? control.initial }
    private func update(_ newValue: Double) {
        var next = document.project
        next[control.key] = max(control.range.lowerBound,min(control.range.upperBound,newValue))
        document.change(next, undo: undo, name: studioString(control.title))
    }
    var body: some View {
        if control.step == 1 && control.range == 0...1 {
            InspectorToggle(document:document,key:control.key,label:control.title,initial:control.initial)
        } else {
            VStack(spacing:4) {
                HStack {
                    Text(LocalizedStringKey(control.title)).font(.callout)
                    Spacer(minLength:4)
                    TextField(LocalizedStringKey(control.title),value:Binding(get:{value},set:update),format:.number.precision(.fractionLength(0...3)))
                        .multilineTextAlignment(.trailing).font(.caption.monospacedDigit())
                        .frame(width:58).controlSize(.small)
                }
                Slider(value:Binding(get:{value},set:{ newValue in
                    if draft == nil { update(newValue) } else { draft = newValue }
                }),in:control.range,step:control.step) {
                    Text(LocalizedStringKey(control.title))
                } onEditingChanged: { editing in
                    if editing { draft = value }
                    else if let current = draft { draft = nil; update(current) }
                }.labelsHidden().controlSize(.small)
            }
        }
    }
}

enum Workspace {
    static let names = ["Import","Clips","Match","Train","Export"]
    static let icons = ["square.and.arrow.down","film","scope","chart.line.uptrend.xyaxis","square.and.arrow.up"]
    static let series = ["Decompressor","Stepper","Projector"]
    static let exports = [
        OutputItem("Model","Motion controller",".nmotion","figure.walk","Database or learned weights for runtime evaluation."),
        OutputItem("Database","Feature database",".nmotiondb","square.stack.3d.up","All 27 features, contact labels and pose records."),
        OutputItem("Networks","Core ML and ONNX","Networks","cpu","Three trained networks in both formats and numerical test vectors."),
        OutputItem("Cloth","Cloth pose arrays","Pose arrays","tshirt","Joint-local rotations, translations, root motion and skeleton manifest."),
        OutputItem("Runtime","C99 and Swift runtime","Runtime","chevron.left.forwardslash.chevron.right","Portable readers, controller state, Swift wrapper and examples.")
    ]
}

/// Keep interface translations separate from persistent project and file keys.
func studioString(_ key: String) -> String {
    Bundle.main.localizedString(forKey:key,value:key,table:nil)
}
