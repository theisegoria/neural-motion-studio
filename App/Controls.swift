import SwiftUI
import Charts
import StudioKit
import GameController

struct Controls: View {
    let document: StudioDocument
    let page: Int
    let frame: StageFrame?
    @Binding var mode: Int
    @Binding var time: Double
    let run: TrainingRun
    @Binding var controller: Bool
    @Binding var connected: Bool
    let choice: String
    @Binding var recoveryChoice: Int
    let editClips: (ClipEdit) -> Void
    let reviewInClips: (Double) -> Void
    @AppStorage("clipFormat") private var clipFormat = "glb"
    @Environment(\.undoManager) private var undo
    @Environment(\.colorScheme) private var appearance
    @State private var showingStanceStudy = false
    @State private var confirmingReset = false

    func set(_ key:String,_ value:Double) {
        var next = document.project
        next[key] = value
        document.change(next,undo:undo,name:"Change " + key)
    }

    func index(_ key:String, initial:Int = 0) -> Binding<Int> {
        Binding(get:{ Int(document.project.values[key] ?? Double(initial)) },set:{ set(key,Double($0)) })
    }
    @ViewBuilder func rows(_ keys:[String]) -> some View {
        ForEach(Engine.controls.filter { keys.contains($0.key) }) { control in
            ParameterRow(control:control,document:document)
        }
    }

    var body: some View {
        VStack(spacing:0) {
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    if page >= 2 || (page == 1 && document.project.matchTag != nil) {
                        motionFilter
                    }
                    if page == Workspace.names.count-1 {
                        InspectorHeader("Output")
                        if let item = Workspace.exports.first(where:{$0.id == choice}) {
                            Text(LocalizedStringKey(item.title)).font(.headline)
                            Text(LocalizedStringKey(item.detail)).font(.callout).foregroundStyle(.secondary)
                        }
                        outputControls
                    } else {
                        settings
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
                    .padding(Theme.Spacing.inspector)
            }
            Divider()
            HStack {
                Button("Reset All Settings…") { confirmingReset = true }
                    .disabled(run.running)
                Spacer(minLength:0)
            }.controlSize(.small).padding(Theme.Spacing.inspector)
            .confirmationDialog("Reset the settings of every workspace?",isPresented:$confirmingReset) {
                Button("Reset All Settings",role:.destructive) {
                    var p = document.project
                    p.values = Project().values
                    p.matchTag = nil
                    document.change(p,undo:undo,name:"Reset Controls")
                }
                Button("Cancel",role:.cancel) {}
            } message: { Text("Import scale, contacts, matching, training and export settings return to their defaults. Clips and annotations stay. You can undo it.") }
        }.tint(appearance == .dark ? Theme.accentLight : Theme.accentDark)
    }

    @ViewBuilder private var motionFilter: some View {
        let tags = document.project.motionTags
        let selected = document.project.matchTag
        if !tags.isEmpty || selected != nil {
            InspectorHeader("Motion range")
            Picker("Search tag",selection:Binding(
                get: { document.project.matchTag ?? "" },
                set: { value in
                    var next = document.project
                    next.matchTag = value.isEmpty ? nil : value
                    document.change(next,undo:undo,name:studioString("Change motion filter"))
                }
            )) {
                Text("All motion").tag("")
                if let selected, !tags.contains(selected) {
                    Text("Missing tag: \(selected)").tag(selected)
                }
                ForEach(tags,id:\.self) { tag in Text(verbatim: tag).tag(tag) }
            }
            .pickerStyle(.menu)
            .disabled(run.running)
            if let selected, !tags.contains(selected) {
                Label("Restore the tag or choose All motion.",systemImage:"exclamationmark.triangle")
                    .font(.caption)
            } else {
                if page == 2, recoveryChoice == 0, let frame, selected != nil {
                    Text("\(frame.count) frames · \(frame.cuts.count) intervals")
                        .font(.caption.monospacedDigit())
                }
                Text("Applies to matching, training and export. Clips keeps the full timeline.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else if page == 2 {
            Text("Tag ranges in Clips to limit matching, training and export.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var contactDetection: some View {
        VStack(alignment:.leading,spacing:5) {
            Toggle("Prefer steady feet",isOn:Binding(
                get: { document.project.steadyFeet },
                set: { enabled in
                    var next = document.project
                    next.steadyFeet = enabled
                    document.change(next,undo:undo,name:studioString("Detect Foot Contacts"))
                }
            )).toggleStyle(.switch).controlSize(.small)
            Group {
                if document.project.steadyFeet {
                    Text("Use local height and motion for each foot. Check short steps and runs. Manual edits still apply.")
                } else {
                    Text("Use the lowest point across all clips as the floor.")
                }
            }.font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }

    @ViewBuilder private var cleanup: some View {
        InspectorHeader("Footskate")
        Toggle("Clean planted feet",isOn:Binding(
            get:{ document.project.cleanFeet },
            set:{ enabled in
                var next = document.project
                next.cleanFeet = enabled
                document.change(next,undo:undo,name:studioString("Clean planted feet"))
            }
        )).toggleStyle(.switch).controlSize(.small)
        if document.project.cleanFeet, let result = frame?.cleanup {
            VStack(alignment:.leading,spacing:5) {
                if let before = result.beforeMetersPerSecond, let after = result.afterMetersPerSecond {
                    LabeledContent("Before · cm/s",value:(before*100).formatted(.number.precision(.fractionLength(3))))
                    LabeledContent("After · cm/s",value:(after*100).formatted(.number.precision(.fractionLength(3))))
                } else {
                    Text("Mark at least two consecutive frames as planted to measure drift.")
                }
                LabeledContent("Root drop · cm",value:(result.maximumRootDropMeters*100).formatted(.number.precision(.fractionLength(2))))
                LabeledContent("Support rise · cm",value:(result.maximumSupportAdjustmentMeters*100).formatted(.number.precision(.fractionLength(2))))
                    .help("Maximum ankle target rise above the lowest sample in a plant.")
                if let speed = result.afterSpatialMetersPerSecond {
                    LabeledContent("3D drift · cm/s",value:(speed*100).formatted(.number.precision(.fractionLength(4))))
                }
                DerivedStoreRow(use:frame?.derived)
                if !result.unreachableFrames.isEmpty, let frame {
                    let misses = result.unreachableFrames
                    LabeledContent("Unreachable frames",value:String(misses.count))
                    Button("Next unreachable frame") {
                        let here = ClipTimeline.frame(at: time, count: frame.count)
                        if let index = misses.first(where:{ $0 > here }) ?? misses.first {
                            time = ClipTimeline.time(for: index, count: frame.count)
                        }
                    }.buttonStyle(.link)
                }
            }.font(.caption.monospacedDigit())
        } else {
            Text("Correct drift during contacts. The original clips stay embedded.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder var outputControls: some View {
        if choice == "Model" { rows(["learned"]) }
        if choice == "Networks" || (choice == "Model" && document.project["learned"] > 0.5) {
            LabeledContent("Training method",value:studioString(document.project.conditionedFit ? "Conditioned fit":"Original fit"))
        }
        if choice == "Model" || choice == "Database" { recoverySettings }
        InspectorHeader("Interchange")
        if choice == "Biped" {
            BipedPreview(project:document.project.withoutHistory,review:reviewInClips)
            Divider()
            contactDetection.disabled(run.running)
        } else if choice == "Clips" {
            Picker("Format",selection:$clipFormat) {
                Text(verbatim:"GLB").tag("glb")
                Text(verbatim:"BVH").tag("bvh")
            }.pickerStyle(.segmented)
            Text("Export creates a new folder and never replaces an existing one. Choose a name that is not in use.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Each file has an origin file beside it with its sources and any joint names that changed for BVH. A selected match tag limits the export to its intervals.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Facial weights are not written.").font(.caption).foregroundStyle(.secondary)
        } else if choice == "FootClock" {
            Text("Use the same motion selection for the controller, guide and clock. Tagged clips retain the original step timing at each cut.")
                .font(.caption).foregroundStyle(.secondary)
        } else if choice == "StanceGuide" {
            Text("Export the guide and the controller from the same motion selection. The host supplies step timing.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text("Use the same joint order in the destination rig. Export includes the parent hierarchy.").font(.caption).foregroundStyle(.secondary)
        }
    }
    @ViewBuilder private var recoverySettings: some View {
        InspectorHeader("Recovery")
        if document.project.input == nil {
            Toggle("Include four get-ups",isOn:Binding(get:{ document.project.demoGetups },set:{ use in
                var p = document.project
                p.demoGetups = use
                document.change(p,undo:undo,name:studioString("Include four get-ups"))
            })).toggleStyle(.switch).controlSize(.small)
        }
        let tags = document.project.getupTags
        if document.project.demoGetups || !tags.isEmpty {
            if page == 2 {
                Picker("Preview pose",selection:$recoveryChoice) {
                    Text("Normal control").tag(0)
                    if document.project.demoGetups {
                        Text("Prone").tag(1)
                        Text("Supine").tag(2)
                        Text("Left side").tag(3)
                        Text("Right side").tag(4)
                    }
                    ForEach(tags.indices,id:\.self) { i in
                        Text(verbatim:"getup · \(tags[i].first)–\(tags[i].last)").tag(i+5)
                    }
                }
            }
            Text("Both exports include a recovery set. The host supplies the returned pose and velocity.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text("In Clips, tag each get-up range as getup. Keep at least two frames of ordinary motion.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
    @ViewBuilder var settings: some View {
        switch page {
        case 0:
            InspectorHeader("Skeleton")
            rows(["scale"])
            BVHOffsetInspector(document:document)
            Picker("Up axis",selection:index("up")) { Text("Y").tag(0); Text("Z").tag(1) }.pickerStyle(.segmented)
            RetargetInspector(document:document,report:frame?.retarget,derived:frame?.derived)
            InspectorHeader("Mirror map")
            MirrorInspector(document:document,names:frame?.retarget?.sourceNames ?? frame?.joints ?? [])
            if let frame, frame.feet.count == 2 {
                let sourceFeet = frame.retarget?.sourceFeet ?? frame.feet
                let sourceNames = frame.retarget?.sourceNames ?? frame.joints
                InspectorHeader("Foot joints")
                ForEach(0..<2,id:\.self) { i in
                    Picker(LocalizedStringKey(i == 0 ? "Left foot":"Right foot"),selection:index(i == 0 ? "leftFoot":"rightFoot",initial:sourceFeet[i])) {
                        ForEach(Array(sourceNames.enumerated()),id:\.offset) { j,name in Text(name).tag(j) }
                    }
                }
                InspectorHeader("Validation")
                Label("\(frame.joints.count) joints",systemImage:"checkmark.circle")
                Label("\(frame.count) frames",systemImage:"checkmark.circle")
            }
        case 1:
            cleanup
            InspectorHeader("Clip")
            if let frame {
                ClipInspector(spans:frame.clips,frames:frame.count,
                              origins:Dictionary(uniqueKeysWithValues:frame.clips.compactMap { span in
                                  document.project.origin(of:span.id)?.motion.map { (span.id,$0) }
                              }),time:$time,edit:editClips)
                Text("\(frame.count) frames · 60 Hz").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                InspectorHeader("Contacts")
                contactDetection
                rows(["contact"])
                ContactEditor(document:document,time:$time,frames:frame.count).id(frame.clips)
            }
        case 2:
            InspectorHeader("Controller")
            Picker("Controller",selection:Binding(get:{ min(mode,1) },set:{mode = $0})) {
                Text("Classical").tag(0); Text("Learned").tag(1)
            }.pickerStyle(.segmented).labelsHidden()
            Toggle("Side by side",isOn:Binding(get:{mode == 2},set:{mode = $0 ? 2:0})).toggleStyle(.switch)
            recoverySettings
            Button("Foot Timing Study…",systemImage:"chart.bar.xaxis") { showingStanceStudy = true }
                .disabled(run.running)
                .sheet(isPresented:$showingStanceStudy) { StanceStudySheet(document:document) }
            Toggle("Guide by stance",isOn:Binding(
                get:{ document.project.guideStance },
                set:{ enabled in
                    var next = document.project
                    next.guideStance = enabled
                    document.change(next,undo:undo,name:studioString("Guide by stance"))
                }
            )).toggleStyle(.switch).disabled(run.running || recoveryChoice != 0)
            if document.project.guideStance && recoveryChoice == 0 {
                if let spans = frame?.metrics.first(where:{ $0.0 == "Stance intervals" })?.1 {
                    LabeledContent("Stance intervals",value:spans).font(.callout.monospacedDigit())
                    if spans == "0" {
                        Text("No usable contacts. The search uses the original body features.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                Text("Use the contact timing from Clips to guide the search. Incorrect timing can make the pose worse.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Lock controller feet",isOn:Binding(
                get:{ document.project.lockControllerFeet },
                set:{ enabled in
                    var next = document.project
                    next.lockControllerFeet = enabled
                    document.change(next,undo:undo,name:studioString("Lock controller feet"))
                }
            )).toggleStyle(.switch)
            if document.project.lockControllerFeet {
                Text("Times each step from Clips. Both feet share a hip correction. Train to compare drift and pose changes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            InspectorHeader("Feature weights")
            ForEach(Engine.weighting) { control in ParameterRow(control:control,document:document) }
            InspectorHeader("Search")
            rows(["interval"])
            LabeledContent("Accelerated",value:studioString("AABB tree")).font(.callout)
            Picker("Input",selection:$controller) {
                Text("Keyboard").tag(false)
                Text("Controller").tag(true).disabled(!connected)
            }.task {
                while !Task.isCancelled {
                    connected = GCController.controllers().contains { $0.extendedGamepad != nil }
                    if !connected { controller = false }
                    do { try await Task.sleep(for:.seconds(1)) } catch { return }
                }
            }
            Text(LocalizedStringKey(connected ? "Use the left stick during playback.":"No controller connected. Use WASD in the viewport.")).font(.caption).foregroundStyle(.secondary)
            InspectorHeader("Steering")
            rows(["speed","turn","blend"])
        default:
            InspectorHeader("Training")
            Toggle("Conditioned fit",isOn:Binding(
                get:{ document.project.conditionedFit },
                set:{ enabled in
                    var next = document.project
                    next.conditionedFit = enabled
                    document.change(next,undo:undo,name:studioString("Change training method"))
                }
            )).toggleStyle(.switch).disabled(run.running)
            Text("Scale features from your clips and fit centered outputs. Applies to learned preview and export.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Three fitting stages").font(.headline)
            LabeledContent("Hidden units",value:"96")
            LabeledContent("Latent size",value:"32")
            LabeledContent("Training cap",value:studioString("2,048 poses"))
            LabeledContent("Seeds",value:"441–443")
            Text("Each curve shows the squared prediction error per diagnostic sample.").font(.caption).foregroundStyle(.secondary)
            if !run.report.isEmpty && (run.report["conditionedFit"] == 1) == document.project.conditionedFit {
                Label("Model ready",systemImage:"checkmark.circle")
            }
        }
    }
}

/// The Export page has no stage refresh. Only changes to the selected motion
/// should prepare a new preview, and stale results must never label another take.
private struct BipedPreview: View {
    let project: Project
    let review: (Double) -> Void
    @State private var checked: Project?
    @State private var preview: (report: BipedReadiness, time: Double)?
    @State private var issue: String?

    var body: some View {
        VStack(alignment:.leading,spacing:7) {
            if checked == project, let preview {
                let report = preview.report
                if report.status == .ready {
                    Label("Stride available",systemImage:"figure.walk.motion")
                        .font(.headline)
                } else {
                    Label("Replay only",systemImage:"play.rectangle").font(.headline)
                }
                Text(verbatim:studioString(report.detail))
                    .font(.callout).fixedSize(horizontal:false,vertical:true)
                Group {
                    LabeledContent("Frames",value:report.frames.formatted())
                    LabeledContent("Left contact frames",value:report.leftContactFrames.formatted())
                    LabeledContent("Right contact frames",value:report.rightContactFrames.formatted())
                    if let cycle = report.cycle {
                        LabeledContent("Clip",value:cycle.clip.formatted())
                        LabeledContent("Left landings",value:"\(cycle.first) → \(cycle.next)")
                        if let first = cycle.sourceFirst, let next = cycle.sourceNext {
                            LabeledContent("Source frames",value:"\(first) → \(next)")
                        }
                    }
                }.monospacedDigit().font(.callout)
                if let guidance = report.guidance {
                    Text(verbatim:studioString(guidance))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }
                Button("Review in Clips",systemImage:"timeline.selection") {
                    review(preview.time)
                }
            } else if checked == project, let issue {
                Label("Reference unavailable",systemImage:"exclamationmark.triangle").font(.headline)
                Text(verbatim:studioString(issue)).font(.callout).fixedSize(horizontal:false,vertical:true)
            } else {
                ProgressView("Checking stride…").controlSize(.small)
            }
        }.task(id:project) {
            do {
                try await Task.sleep(for:.milliseconds(120))
                let result = try await Self.check(project)
                try Task.checkCancellation()
                preview = result
                issue = nil
            } catch {
                guard !Task.isCancelled else { return }
                preview = nil
                issue = error.localizedDescription
            }
            checked = project
        }
    }

    @concurrent private static func check(_ project: Project) async throws -> (report: BipedReadiness, time: Double) {
        try Task.checkCancellation()
        return try Engine.bipedPreview(project)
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
    private var frame: Int { ClipTimeline.frame(at: time, count: frames) }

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
                Button("\(mark.first)–\(mark.last)  \(mark.tag.isEmpty ? studioString("Contact") : mark.tag)") {
                    time = ClipTimeline.time(for: mark.first, count: frames)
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
        Picker(LocalizedStringKey(title),selection:selection) {
            Text("Auto").tag(0)
            Text("Plant").tag(1)
            Text("Lift").tag(2)
        }.pickerStyle(.segmented)
    }
}

struct ContactTimeline: View {
    let document: StudioDocument
    let frame: StageFrame
    @Binding var time: Double
    let editable: Bool
    @Environment(\.undoManager) private var undo
    @Environment(\.colorScheme) private var scheme
    @State private var drag: CGPoint?
    private var cursor: Int { editable ? ClipTimeline.frame(at: time, count: frame.count) : frame.current }
    private var rowHeight: CGFloat { editable ? 27:20 }
    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            HStack {
                Text(frame.clip).font(.callout.weight(.semibold)).lineLimit(1)
                if !editable, let source = frame.sourceFrame, document.project.matchTag != nil {
                    Text("Source frame \(source)").foregroundStyle(.secondary).monospacedDigit()
                } else {
                    Text("clip timeline").foregroundStyle(.secondary)
                }
                Spacer()
                Text("Frame \(cursor)").monospacedDigit()
            }
            HStack(spacing:9) {
                VStack(alignment:.leading,spacing:0) {
                    Text("L contact").frame(height:rowHeight)
                    Text("R contact").frame(height:rowHeight)
                    Text("Tags").frame(height:rowHeight)
                }
                GeometryReader { geo in
                    let width = geo.size.width
                    let unit = width/CGFloat(max(frame.count,1))
                    ZStack(alignment:.topLeading) {
                        Canvas { context,size in
                            for side in 0..<min(2,frame.curves.count) {
                                let y = CGFloat(side)*rowHeight + 4
                                let height = rowHeight - 8
                                let values = frame.curves[side]
                                let back = CGRect(x:0,y:y,width:size.width,height:height)
                                context.fill(Path(roundedRect:back,cornerRadius:4),with:.color(.secondary.opacity(0.11)))
                                var start: Int?
                                for i in 0...values.count {
                                    if i < values.count && values[i] > 0.5 {
                                        if start == nil { start = i }
                                    } else if let a = start {
                                        let rect = CGRect(x:CGFloat(a)*unit,y:y,width:max(1,CGFloat(i-a)*unit),height:height)
                                        context.fill(Path(roundedRect:rect,cornerRadius:3),with:.color(Theme.accent))
                                        start = nil
                                    }
                                }
                            }
                            for cut in frame.cuts.dropLast() {
                                context.fill(Path(CGRect(x:CGFloat(cut)*unit,y:0,width:1,height:size.height)),with:.color(.secondary))
                            }
                        }
                        ForEach(frame.timelineTags) { item in
                            Text(item.tag).lineLimit(1).font(.caption2)
                                .foregroundStyle(Theme.accentDark)
                                .frame(width:max(20,CGFloat(item.last-item.first+1)*unit),height:rowHeight-4)
                                .background(Theme.accentTint,in:Capsule())
                                .offset(x:CGFloat(item.first)*unit,y:rowHeight*2+2)
                        }
                        Rectangle().fill(scheme == .dark ? Theme.accentLight : Theme.accentDark)
                            .frame(width:1.5).offset(x:CGFloat(cursor)*unit)
                    }.clipped().contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance:0).onChanged { value in
                        time = min(1,max(0,value.location.x/max(1,width)))
                    }.onEnded { value in
                        // A plain click only seeks. Option-click edits the contact under the pointer.
                        guard editable, NSEvent.modifierFlags.contains(.option), abs(value.translation.width) < 2, abs(value.translation.height) < 2,
                              value.location.y >= 0, (0...width).contains(value.location.x) else { return }
                        let row = Int(value.location.y/rowHeight)
                        toggle(row,ClipTimeline.frame(at: Double(value.location.x / max(1,width)), count: frame.count))
                    })
                    .help(editable ? LocalizedStringKey("Click or drag to move the playhead. Option-click a contact lane to change that foot at that frame.")
                                   : LocalizedStringKey("Click or drag to move the playhead."))
                }.frame(height:rowHeight*3)
            }
        }.font(.caption).focusable()
            .onKeyPress(.leftArrow) { time = ClipTimeline.step(from: time, by: -1, count: frame.count); return .handled }
            .onKeyPress(.rightArrow) { time = ClipTimeline.step(from: time, by: 1, count: frame.count); return .handled }
            .accessibilityLabel("Clip timeline at frame \(cursor)")
            .accessibilityActions {
                if editable {
                    Button("Change left contact at playhead") { toggle(0,cursor) }
                    Button("Change right contact at playhead") { toggle(1,cursor) }
                }
            }
    }

    private func toggle(_ side: Int,_ f: Int) {
        guard editable, frame.curves.indices.contains(side), side < 2, frame.curves[side].indices.contains(f),
              document.project.marks.count < 2000 else { return }
        time = ClipTimeline.time(for: f, count: frame.count)
        let plant = frame.curves[side][f] < 0.5
        var p = document.project
        p.marks.append(Annotation(first:f,last:f,tag:"",left:side == 0 ? plant:nil,right:side == 1 ? plant:nil))
        document.change(p,undo:undo,name:"Toggle Foot Contact")
    }
}

private struct MirrorInspector: View {
    let document: StudioDocument
    let names: [String]
    @Environment(\.undoManager) private var undo
    @State private var left = -1
    @State private var right = -1
    private var pairs: [MirrorPair] { document.project.mirrorPairs ?? MirrorPair.discover(names) }
    private var available: [Int] {
        let used = Set(pairs.flatMap { [$0.left,$0.right] })
        return names.indices.filter { $0 != 0 && !used.contains($0) }
    }
    private func apply(_ edits: [MirrorPair]?) {
        var p = document.project
        p.mirrorPairs = edits
        p["mirror"] = 0
        document.change(p,undo:undo,name:studioString("Edit mirror map"))
    }
    private func jointName(_ i: Int) -> String { names.indices.contains(i) ? names[i]:"—" }
    private func picker(_ title: LocalizedStringKey, selection: Binding<Int>) -> some View {
        Picker(title,selection:selection) {
            Text("Select a joint").tag(-1)
            ForEach(available,id:\.self) { i in Text(names[i]).tag(i) }
        }.controlSize(.small)
    }
    var body: some View {
        InspectorToggle(document:document,key:"mirror",label:"Mirror motion")
        if !names.isEmpty {
            ForEach(pairs) { pair in
                HStack(spacing:5) {
                    Text(jointName(pair.left)).lineLimit(1)
                    Image(systemName:"arrow.left.arrow.right").foregroundStyle(.secondary)
                    Text(jointName(pair.right)).lineLimit(1)
                    Spacer(minLength:2)
                    Button("Remove pair",systemImage:"minus.circle") { apply(pairs.filter { $0 != pair }) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }.font(.caption)
            }
            if available.count >= 2 {
                picker("Left",selection:$left)
                picker("Right",selection:$right)
                Button("Add pair") {
                    apply(pairs+[MirrorPair(left,right)])
                    left = -1; right = -1
                }.disabled(left == right || !available.contains(left) || !available.contains(right))
            }
        }
        Button("Auto-pair joints") { apply(nil); left = -1; right = -1 }.controlSize(.small)
    }
}

/// Says whether cleaned and retargeted poses came from the store beside the saved project.
struct DerivedStoreRow: View {
    let use: DerivedUse?
    var body: some View {
        if let use {
            LabeledContent("Prepared motion",value:studioString(Self.label(use)))
                .font(.caption.monospacedDigit())
                .help("Cleaned and retargeted poses are kept in a .derived folder beside the saved project and reused while the settings match.")
        }
    }

    static func label(_ use: DerivedUse) -> String {
        switch use {
        case .restored: "Restored from store"
        case .written: "Computed and stored"
        case .unavailable: "Computed, not stored"
        }
    }
}
