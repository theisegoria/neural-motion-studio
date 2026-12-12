import SwiftUI
import StudioKit

struct Controls: View {
    let document: StudioDocument
    @Binding var time: Double
    let frames: Int
    @State private var tab = "Match"
    @Environment(\.undoManager) private var undo
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Picker("Workspace",selection:$tab) {
                        ForEach(["Clips","Match","Train"],id: \.self) { Text($0) }
                    }.pickerStyle(.segmented).labelsHidden()
                    switch tab {
                    case "Clips":
                        ContactEditor(document:document,time:$time,frames:frames)
                        ForEach(Engine.controls.filter { ["contact","scale"].contains($0.key) }) { control in
                            ParameterRow(control:control,document:document)
                        }
                    case "Train":
                        Text("Learned matching").font(.headline)
                        Text("Choose Learned or Both in the viewer to fit the three networks locally. The first preview trains on this clip.").font(.callout).foregroundStyle(.secondary)
                        ForEach(Engine.controls.filter { $0.key == "learned" }) { control in
                            ParameterRow(control:control,document:document)
                        }
                        Text("Export").font(.headline)
                        Text(document.project["learned"] > 0.5 ? "Save the projector, stepper and decompressor without the source frames." : Workspace.details).font(.callout).foregroundStyle(.secondary)
                        Label(".nmotion",systemImage:"doc").font(.system(.caption, design:.monospaced))
                    default:
                        Text(Workspace.section).font(.headline)
                        ForEach(Engine.controls.prefix(5)) { control in
                            ParameterRow(control:control,document:document)
                        }
                        Divider()
                        Label("Orange shows the database pose. Blue shows the learned pose.",systemImage:"person.2")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }.padding(18)
            }
            Divider()
            HStack {
                Button("Reset Controls") {
                    var updated = document.project
                    updated.values = Project().values
                    document.change(updated, undo: undo, name: "Reset Controls")
                }
                Spacer()
                if document.project.input != nil {
                    Button("Use Sample") { document.change(Project(), undo: undo, name: "Use Sample") }
                }
            }.controlSize(.small).padding(14)
        }
    }
}

private struct ParameterRow: View {
    let control: Control
    let document: StudioDocument
    @Environment(\.undoManager) private var undo
    @State private var draft: Double?
    private var value: Double { draft ?? document.project[control.key] }
    private func update(_ newValue: Double) {
        var next = document.project
        next[control.key] = newValue
        document.change(next, undo: undo, name: control.title)
    }
    var body: some View {
        if control.step == 1 && control.range == 0...1 {
            Toggle(control.title, isOn: Binding(get: { value > 0.5 }, set: { update($0 ? 1 : 0) }))
        } else {
            VStack(spacing: 5) {
                HStack {
                    Text(control.title).font(.callout)
                    Spacer()
                    Text(value, format: .number.precision(.fractionLength(0...3))).monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(value: Binding(get: { value }, set: { newValue in
                    if draft == nil { update(newValue) } else { draft = newValue }
                }), in: control.range, step: control.step) {
                    Text(control.title)
                } onEditingChanged: { editing in
                    if editing { draft = value }
                    else if let current = draft { draft = nil; update(current) }
                }.labelsHidden().controlSize(.small)
            }
        }
    }
}

struct Signals: View {
    let data: [[Float]]
    let labels: [String]
    @Binding var time: Double
    private let colors: [Color] = [.studio, .teal, .indigo, .orange, .pink, .green]
    var body: some View {
        let series = Array(data.enumerated())
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 16) {
                ForEach(labels, id: \.self) { name in
                    let i = labels.firstIndex(of: name) ?? 0
                    Label { Text(name).lineLimit(1) } icon: {
                        Circle().fill(colors[i % colors.count]).frame(width: 7, height: 7)
                    }
                }
            }.font(.caption)
            GeometryReader { geometry in
                Canvas { context, size in
                    for i in 0...8 {
                        let x = CGFloat(i) * size.width / 8
                        context.fill(Path(CGRect(x: x, y: 0, width: 1, height: size.height)), with: .color(.secondary.opacity(0.16)))
                    }
                    for (index, values) in series where values.count > 1 {
                        let minY = min(0, values.min() ?? 0), maxY = max(0.001, values.max() ?? 1)
                        var line = Path()
                        for (i,v) in values.enumerated() {
                            let p = CGPoint(x: Double(i) * size.width / Double(values.count-1),
                                y: 2 + Double((maxY - v)/(maxY - minY)) * (size.height - 4))
                            if i == 0 { line.move(to: p) } else { line.addLine(to: p) }
                        }
                        context.stroke(line, with: .color(colors[index % colors.count]), lineWidth: 1.5)
                    }
                    context.fill(Path(CGRect(x: time * size.width, y: 0, width: 1.5, height: size.height)), with: .color(.primary))
                }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onChanged { event in
                    time = min(1, max(0, event.location.x / max(1, geometry.size.width)))
                })
            }
        }.accessibilityElement(children: .combine)
    }
}

private struct ContactEditor: View {
    let document: StudioDocument
    @Binding var time: Double
    let frames: Int
    @Environment(\.undoManager) private var undo
    @State private var start: Int?
    @State private var tag = ""
    @State private var left = 0
    @State private var right = 0
    private var frame: Int { min(max(0,frames-1),Int(time * Double(frames))) }

    private func contact(_ value: Int) -> Bool? { value == 0 ? nil : value == 1 }

    var body: some View {
        Text("Contact ranges").font(.headline)
        HStack {
            Button("Set start") { start = frame }
            Spacer()
            Text("\(start ?? frame) – \(frame)").monospacedDigit()
        }
        TextField("Tag this range",text:$tag)
        foot("Left", $left)
        foot("Right", $right)
        Button("Add range") {
            var next = document.project
            next.marks.append(Annotation(first:min(start ?? frame,frame),last:max(start ?? frame,frame),
                                         tag:tag,left:contact(left),right:contact(right)))
            document.change(next,undo:undo,name:"Add Contact Range")
            start = nil; tag = ""; left = 0; right = 0
        }.disabled(frames < 1 || (tag.isEmpty && left == 0 && right == 0) || tag.utf8.count >= 1024 || document.project.marks.count >= 2000)
        ForEach(document.project.marks) { mark in
            HStack {
                Button("\(mark.first)–\(mark.last)  \(mark.tag.isEmpty ? "Contact" : mark.tag)") {
                    time = Double(mark.first)/Double(max(1,frames))
                }.buttonStyle(.link).lineLimit(1)
                Spacer()
                Button("Delete",systemImage:"trash") {
                    var next = document.project
                    next.marks.removeAll { $0.id == mark.id }
                    document.change(next,undo:undo,name:"Delete Contact Range")
                }.labelStyle(.iconOnly).buttonStyle(.borderless)
            }
        }
        Divider()
    }

    private func foot(_ title: String,_ selection: Binding<Int>) -> some View {
        Picker(title,selection:selection) {
            Text("Auto").tag(0)
            Text("Plant").tag(1)
            Text("Lift").tag(2)
        }.pickerStyle(.segmented)
    }
}
