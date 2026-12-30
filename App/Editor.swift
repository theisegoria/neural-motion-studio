import SwiftUI
import StudioKit
import UniformTypeIdentifiers
import Charts
import GameController

// Keep the shared document implementation identical across the studio apps.
@MainActor extension StudioDocument {
    var motionCache: MotionCache { MotionCache.forDocument(self) }
}

private struct ExportFailure: Equatable {
    var message: String
    var movie = false
}

/// Keeps the save panel open when a folder export names something that exists. AppKit asks here
/// before it offers to replace.
private final class NewFolderPanel: NSObject, NSOpenSavePanelDelegate {
    func panel(_ sender: Any, userEnteredFilename filename: String, confirmed okFlag: Bool) -> String? {
        guard okFlag, let panel = sender as? NSSavePanel, let folder = panel.directoryURL,
              (try? FileManager.default.attributesOfItem(atPath:folder.appendingPathComponent(filename).path)) != nil else { return filename }
        panel.message = studioString("A file or folder with this name already exists. Choose a new name. Nothing was replaced.")
        NSSound.beep()
        return nil
    }
}

private struct Request: Equatable, Sendable {
    var project: Project
    var page,mode,revision: Int
    var time: Double
    /// The saved project file. Its derived store is read and refreshed by the kit.
    var source: URL?
}

struct Editor: View {
    let document: StudioDocument
    @Environment(\.undoManager) private var undo
    @Environment(\.appearsActive) private var active
    @Environment(\.scenePhase) private var scenePhase
    @SceneStorage("workspace") private var page = 2
    @SceneStorage("inspector") private var inspector = true
    @State private var frame: StageFrame?
    @State private var mode = 0
    @State private var recoveryChoice = 0
    @State private var refreshID = 0
    @State private var revision = 0
    @State private var time = 0.25
    @State private var playing = false
    @State private var camera = Camera()
    @State private var dragStart: Camera?
    @State private var showMannequin = true
    @State private var showMatchedPose = false
    @State private var importing = false
    @State private var replacing = false
    @State private var clipJob: Task<Void, Never>?
    @State private var clipIssue: String?
    @State private var importNotes: String?
    @State private var failure: String?
    @State private var exportFailure: ExportFailure?
    @State private var confirmingSample = false
    @State private var previewCancelled = false
    @State private var rendererFailure: String?
    @State private var output: URL?
    @SceneStorage("exportChoice") private var exportChoice = "Model"
    @State private var exporting = false
    @State private var movieProgress: Double?
    @State private var busy = false
    @State private var run = TrainingRun()
    @State private var status: String?
    @State private var controller = false
    @State private var connected = false
    @State private var stick: CGPoint?
    @State private var exportJob: Task<Void,Never>?
    @State private var previews = StagePreviewQueue()
    @AppStorage("clipFormat") private var clipFormat = "glb"
    @AppStorage("metrics") private var showMetrics = true
    @AppStorage("hints") private var hints = true
    @AppStorage("savePreparedMotion") private var savePreparedMotion = false
    private var preparedSource: URL? { savePreparedMotion ? document.configuration?.fileURL : nil }
    private var exportingPage: Bool { page == Workspace.names.count-1 }
    private var request: Request {
        var p = document.project.withoutHistory
        p.values["recoveryPreview"] = page == 2 && recoveryChoice != 0 ? Double(recoveryChoice):nil
        if let stick, isMotion, page == 2 {
            p["turn"] = min(100,max(-100,stick.x*100))
            p["speed"] = min(3,max(0,stick.y*3))
        }
        return Request(project:p,page:page,mode:mode,revision:refreshID,time:time,source:preparedSource)
    }

    private var split: some View {
        NavigationSplitView {
            Sidebar(page:$page)
        } detail: {
            content
                .navigationTitle(Studio.name)
                .navigationSubtitle(document.project.name + "." + Studio.projectExtension)
                .inspector(isPresented:$inspector) {
                    Controls(document:document,page:page,frame:frame,mode:$mode,time:$time,run:run,
                             controller:$controller,connected:$connected,choice:exportChoice,recoveryChoice:$recoveryChoice,
                             editClips:editClips,reviewInClips:{ position in
                                 frame = nil
                                 time = position
                                 page = 1
                             })
                        .disabled(clipJob != nil)
                        .inspectorColumnWidth(min:250,ideal:250,max:350)
                }
                .toolbar {
                    ToolbarItemGroup(placement:.primaryAction) {
                        modePicker
                        if page == 3 && run.running {
                            Button(run.paused ? "Resume":"Pause",systemImage:run.paused ? "play.fill":"pause.fill") { run.toggle() }
                        }
                        Button(LocalizedStringKey(primaryTitle),systemImage:primarySymbol,action:performPrimary)
                            .labelStyle(.titleAndIcon)
                            .primaryStudioAction().keyboardShortcut(.return,modifiers:.command)
                            .disabled(exporting || clipJob != nil || (page == 3 && run.running))
                        StudioHistoryButton(document:document)
                        GameLinkButton(document:document)
                        Menu("More",systemImage:"ellipsis.circle") { moreItems }
                            .disabled(!((page == 0 && document.project.input != nil) || page == 1 || page == 2))
                        Button("Inspector",systemImage:"sidebar.right") { inspector.toggle() }
                            .keyboardShortcut("i",modifiers:[.command,.option])
                    }
                }
        }
    }

    var body: some View {
        split
        .onReceive(NotificationCenter.default.publisher(for:.studioWorkspace)) { event in
            if active, let i = event.object as? Int, Workspace.names.indices.contains(i) { page = i }
        }
        .onChange(of:page) { _,_ in
            playing = false; mode = 0; status = nil; failure = nil; exportFailure = nil; output = nil; stick = nil
            // This also covers Review in Clips from Export. Keep the viewing
            // angle, but never carry a narrow comparison pane's zoom into Clips.
            fitZoom()
        }
        .onChange(of:mode == 2) { fitZoom() }
        .onChange(of:document.project.inputName) { _,_ in
            run.inputChanged(in:document); frame = nil; recoveryChoice = 0; fitZoom()
        }
        .onChange(of:document.project.demoGetups) { _,enabled in recoveryChoice = enabled ? 1:0; time = 0 }
        .onChange(of:document.project.annotations) { _,_ in recoveryChoice = 0 }
        .onChange(of:document.project.matchTag) { _,_ in
            playing = false; recoveryChoice = 0
            if page == 2 { time = 0; frame = nil }
        }
        .onChange(of:recoveryChoice) { _,_ in time = 0; fitZoom() }
        .onDisappear { run.cancel(); exportJob?.cancel(); previews.cancel(); clipJob?.cancel() }
        .onAppear {
            if let start = EditorStart.take(document.project) { page = 1; time = start }
        }
        .onChange(of:request,initial:true) { _,input in refresh(input) }
        .task(id:playing && scenePhase != .background) { await playback() }
        .fileImporter(isPresented:$importing,allowedContentTypes:Engine.inputExtensions.map { UTType(filenameExtension:$0) ?? .data },allowsMultipleSelection:isMotion) { result in
            switch result {
            case .success(let urls): load(urls, replace:replacing)
            case .failure(let error): failure = error.localizedDescription
            }
        }
        .confirmationDialog("Replace your clips with the sample?",isPresented:$confirmingSample) {
            Button("Use Sample",role:.destructive) {
                Task {
                    guard await TrainingGuard.shared.allowsNewInput(in:document) else { return }
                    document.change(Project(),undo:undo,name:"Use Sample"); failure = nil; refreshID += 1
                }
            }
            Button("Cancel",role:.cancel) {}
        } message: { Text("This removes the clips, annotations and settings from the project. You can undo it. The original files stay on disk.") }
        .alert("The clip edit could not be applied.", isPresented:Binding(
            get:{ clipIssue != nil }, set:{ if !$0 { clipIssue = nil } }
        )) {
            Button("OK") { clipIssue = nil }
        } message: {
            Text(studioString(clipIssue ?? ""))
        }
        .alert("Some animations were left out.", isPresented:Binding(
            get:{ importNotes != nil }, set:{ if !$0 { importNotes = nil } }
        )) {
            Button("OK") { importNotes = nil }
        } message: {
            Text(verbatim:importNotes ?? "")
        }
        .background {
            Button("Export…") { page = Workspace.names.count-1; save() }
                .disabled(exporting || clipJob != nil || run.running)
                .keyboardShortcut("e",modifiers:.command).hidden()
        }
        .tint(Theme.accent)
    }

    private var content: some View {
        VStack(spacing:0) {
            if let exportFailure {
                HStack {
                    Image(systemName:"exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                    VStack(alignment:.leading,spacing:2) {
                        Text(studioString(exportFailure.message)).lineLimit(3).font(.callout)
                        Text("The project is unchanged.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Try Again…") { exportFailure.movie ? saveComparison() : save() }
                        .disabled(exporting || clipJob != nil)
                    Button("Dismiss",systemImage:"xmark") { self.exportFailure = nil }.labelStyle(.iconOnly).buttonStyle(.borderless)
                }.padding(10)
            }
            if let issue = failure ?? rendererFailure {
                HStack {
                    Image(systemName:"exclamationmark.triangle.fill").foregroundStyle(.orange)
                    VStack(alignment:.leading,spacing:2) {
                        Text(studioString(issue)).lineLimit(2).font(.callout)
                        Text("Check the source and settings.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if document.project.input != nil { Button("Use Sample…") { confirmingSample = true } }
                }.padding(10)
            }
            if page == 3 {
                TrainingBoard(run:run,document:document,preparedSource:preparedSource)
            } else if exportingPage {
                ExportList(selection:$exportChoice)
            } else {
                scene
                    .padding(Theme.Spacing.content)
                    .dropDestination(for:URL.self, isEnabled:clipJob == nil) { urls,_ in
                        load(urls, replace:document.project.input == nil)
                    }
                footer
            }
            Divider()
            statusBar
        }
    }

    private func viewport(_ frame: StageFrame, index: Int) -> some View {
        ZStack {
            Theme.viewportBackground
            Viewport(mesh:frame.panes[index],revision:revision,camera:camera,
                     showMannequin:showMannequin,showMatchedPose:showMatchedPose) { rendererFailure = $0 }
                .accessibilityLabel(Text(LocalizedStringKey(paneTitle(frame,index))))
                .accessibilityValue(accessibleDescription(frame,index))
                .gesture(DragGesture().onChanged { value in
                    let start = dragStart ?? camera
                    dragStart = start
                    camera.yaw = start.yaw + value.translation.width*0.008
                    camera.pitch = max(-1.55,min(1.55,start.pitch+value.translation.height*0.008))
                }.onEnded { _ in dragStart = nil })
                .onTapGesture(count:2) { resetCamera() }
                .focusable()
                .onKeyPress(.space) { guard canPlay else { return .ignored }; playing.toggle(); return .handled }
                .onKeyPress(characters:.init(charactersIn:"wasd")) { press in
                    guard isMotion && page == 2 else { return .ignored }
                    var s = stick ?? CGPoint(x:document.project["turn"]/100,y:document.project["speed"]/3)
                    if press.characters == "w" { s.y = min(1,s.y+0.09) }
                    if press.characters == "s" { s.y = max(0,s.y-0.09) }
                    if press.characters == "a" { s.x = max(-1,s.x-0.12) }
                    if press.characters == "d" { s.x = min(1,s.x+0.12) }
                    stick = s
                    return .handled
                }
            panelOverlay(frame,index)
        }
        .clipShape(RoundedRectangle(cornerRadius:Theme.Radius.viewportPanel))
    }

    @ViewBuilder private var scene: some View {
        if let frame, !frame.panes.isEmpty {
            HStack(spacing:Theme.Spacing.content) {
                ForEach(frame.titles,id:\.self) { title in
                    let i = frame.titles.firstIndex(of:title) ?? 0
                    viewport(frame,index:i)
                }
            }
        } else if failure != nil {
            ContentUnavailableView("Preview unavailable",systemImage:Workspace.icons[page])
        } else if previewCancelled {
            ContentUnavailableView {
                Label("Preview cancelled",systemImage:Workspace.icons[page])
            } actions: { Button("Try Again") { refreshID += 1 } }
        } else { ProgressView("Preparing preview…").frame(maxWidth:.infinity,maxHeight:.infinity) }
    }

    private var statusBar: some View {
        HStack(spacing:10) {
            if canPlay,let frame {
                Button(playing ? "Pause":"Play",systemImage:playing ? "pause.fill":"play.fill") { playing.toggle() }
                    .labelStyle(.iconOnly).keyboardShortcut(.space,modifiers:[])
                playbackSlider
                Text(String(format:"%.2f / %.2f s",time*frame.duration,frame.duration)).monospacedDigit().fixedSize()
            }
            if clipJob != nil || run.running || exporting || (busy && !playing) {
                ProgressView().controlSize(.small)
                // Cancel stops only the job named here. The order matches cancel().
                if let movieProgress { Text(movieProgress, format: .percent).monospacedDigit() }
                else if exporting { Text("Saving…") }
                else if clipJob != nil { Text("Checking clips…") }
                else if run.running { Text(LocalizedStringKey(run.paused ? "Paused" : run.status)).lineLimit(1) }
                Button(exporting ? "Cancel Export" : clipJob == nil && run.running ? "Cancel Training" : "Cancel") { cancel() }
                    .keyboardShortcut(".",modifiers:.command)
            } else if let output {
                Label("Exported \(output.lastPathComponent)",systemImage:"checkmark.circle").lineLimit(1).truncationMode(.middle)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([output]) }.fixedSize()
                Button("Dismiss",systemImage:"xmark") { self.output = nil }.labelStyle(.iconOnly).buttonStyle(.borderless)
            } else if let status {
                Text(LocalizedStringKey(status)).font(.caption).lineLimit(1)
            } else if hints && !canPlay && page != 3 && !exportingPage {
                Text("Drag to orbit · Double-click to reset").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength:2)
            if page != 3 && !exportingPage {
                if page == 2, recoveryChoice == 0, showMannequin,
                   frame?.panes.contains(where: { $0.mannequin != nil }) == true {
                    Toggle("Matched database frame",systemImage:"person.2",isOn:$showMatchedPose)
                        .toggleStyle(.button).labelStyle(.iconOnly)
                        .help("Overlay the matched pose on the mannequin.")
                }
                characterDisplay
                fitButton.layoutPriority(1)
                zoomControl.layoutPriority(2)
            }
        }.padding(.horizontal,12).frame(height:36).font(.caption).controlSize(.small)
    }

    private var playbackSlider: some View {
        // A narrow window drops the visible label so the track stays long enough to drag.
        let slider = Slider(value:$time,in:0...1) { Text("Playback") }
            .labelsHidden().frame(minWidth:60,idealWidth:80)
        return ViewThatFits(in:.horizontal) {
            HStack(spacing:8) { Text("Playback").fixedSize().accessibilityHidden(true); slider }
            slider
        }.frame(maxWidth:145)
    }

    private var fitButton: some View {
        // The title needs more room in some languages, so a narrow window keeps the icon.
        let button = Button("Fit",systemImage:"viewfinder") { resetCamera() }
            .keyboardShortcut("0",modifiers:.command)
            .accessibilityLabel("Fit character in view")
            .help("Reset the camera and fit the whole character in view.")
        return ViewThatFits(in:.horizontal) {
            button.fixedSize()
            button.labelStyle(.iconOnly).fixedSize()
        }
    }

    private var zoomControl: some View {
        // In a narrow window, job status and Cancel take this space until the job ends.
        let slider = Slider(value:$camera.zoom,in:0.35...3) { Text("Zoom") }.labelsHidden()
        let percent = Text(camera.zoom,format:.percent.precision(.fractionLength(0))).monospacedDigit().frame(width:40)
        return ViewThatFits(in:.horizontal) {
            HStack(spacing:10) { slider.frame(width:76); percent }
            HStack(spacing:10) { slider.frame(width:48); percent }
            Color.clear.frame(width:0,height:0)
        }
    }

    private var characterDisplay: some View {
        // A clip with no usable body mapping shows its skeleton without
        // overwriting this window's preference for the next clip.
        let available = frame?.panes.contains { $0.mannequin != nil } == true
        let selection = Binding(get:{ available && showMannequin },set:{ showMannequin = $0 })
        let picker = Picker("Character display",selection:selection) {
            Text("Mannequin").tag(true).disabled(!available)
            Text("Skeleton").tag(false)
        }.labelsHidden()
        return ViewThatFits(in:.horizontal) {
            picker.pickerStyle(.segmented).fixedSize()
            picker.pickerStyle(.menu).fixedSize()
            Menu("Character display",systemImage:"figure.stand") {
                picker.pickerStyle(.inline)
            }.labelStyle(.iconOnly).fixedSize()
        }
        .help(available ? LocalizedStringKey("Switch between the mannequin and the skeleton.") :
                          LocalizedStringKey("This rig is available in skeleton view only."))
    }

    private func fitZoom() {
        dragStart = nil
        camera.zoom = 1
    }

    private func resetCamera() {
        dragStart = nil
        camera = Camera()
    }
    private func cancel() {
        if exporting { exportJob?.cancel(); return }
        if let clipJob { clipJob.cancel() }
        else if run.running { run.cancel() }
        else { previews.cancel(); busy = false; previewCancelled = frame == nil }
        playing = false
        status = "Cancelled"
    }

    private func playback() async {
        guard playing, scenePhase != .background else { return }
        let clock = ContinuousClock()
        var next = clock.now, last = next
        while !Task.isCancelled {
            next += .seconds(1.0/60)
            if clock.now > next { next = clock.now }
            do { try await Task.sleep(until:next,clock:clock) } catch { return }
            guard !busy,let frame,frame.duration > 0 else { continue }
            if isMotion && controller && active, let pad = GCController.controllers().first?.extendedGamepad {
                let axis = pad.leftThumbstick
                stick = CGPoint(x:Double(axis.xAxis.value),y:max(0,Double(axis.yAxis.value)))
            }
            let now = clock.now
            // Advance with wall time but never jump across a take after a stalled fit.
            let delta = min(0.1,(now-last) / .seconds(1))
            time = (time+delta/frame.duration).truncatingRemainder(dividingBy:1)
            last = now
        }
    }

    private func refresh(_ input: Request) {
        guard input.page != 3 && input.page != Workspace.names.count-1 else {
            previews.cancel()
            busy = false
            return
        }
        busy = true
        previewCancelled = false
        let session = document.motionCache
        previews.submit {
            try Engine.stage(input.project,page:input.page,mode:input.mode,time:input.time,
                             source:input.source,session:session)
        } publish: { result in
            guard input == request else { return }
            busy = false
            switch result {
            case .success(let next):
                frame = next
                revision += 1
                failure = nil
            case .failure(let error):
                if !(error is CancellationError) {
                    failure = error.localizedDescription
                    frame = nil
                    playing = false
                }
            }
        }
    }

    private func saveComparison() {
        guard !exporting, !run.running, clipJob == nil, mode == 2, recoveryChoice == 0 else { return }
        playing = false
        let snapshot = request.project
        let view = camera, mannequin = showMannequin, overlay = showMatchedPose
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.quickTimeMovie]
        panel.nameFieldStringValue = snapshot.name + " " + studioString("Controller comparison") + ".mov"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exporting = true
        movieProgress = 0
        exportFailure = nil
        output = nil
        exportJob = Task {
            defer { exporting = false; movieProgress = nil }
            do {
                try await Engine.writeEditorExport(to: url, document: {
                    (document.configuration?.fileURL, document.history)
                }) { staged in
                    try await ComparisonMovie.write(snapshot, camera: view, mannequin: mannequin,
                                                    overlay: overlay, to: staged) { movieProgress = $0 }
                }
                finished(url)
            } catch is CancellationError { status = "Cancelled" }
            catch { failed(error,movie:true) }
        }
    }

    private func finished(_ url: URL) {
        output = url
        AccessibilityNotification.Announcement(String(localized:"Exported \(url.lastPathComponent)")).post()
    }

    private func failed(_ error: Error, movie: Bool) {
        exportFailure = ExportFailure(message:error.localizedDescription,movie:movie)
        AccessibilityNotification.Announcement(studioString(error.localizedDescription)).post()
    }

    private func save() {
        guard !exporting else { return }
        let source = document.project.withoutHistory
        let file = preparedSource
        let choice = exportChoice
        guard let item = Workspace.exports.first(where:{ $0.id == choice }) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = source.name + (item.destination.hasPrefix(".") ? item.destination : " " + item.destination)
        // A folder export never replaces anything. Say so in the panel, before it offers to replace.
        let guardian = NewFolderPanel()
        if !item.destination.hasPrefix(".") { panel.delegate = guardian }
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // The save panel can agree to replace a folder. Clip export never does, and says so before it starts.
        if choice == "Clips", (try? FileManager.default.attributesOfItem(atPath:url.path)) != nil {
            output = nil
            exportFailure = ExportFailure(message:"A file or folder with this name already exists. Choose a new name. Nothing was replaced.")
            return
        }
        let runtime = Bundle.main.resourceURL?.appendingPathComponent("Runtime")
        let session = document.motionCache
        let format = ClipExport.Format(rawValue:clipFormat) ?? .glb
        exporting = true; exportFailure = nil; output = nil
        exportJob = Task {
            defer { exporting = false }
            do {
                try await Engine.writeEditorExport(to:url,document:{
                    (document.configuration?.fileURL,document.history)
                }) { staged in
                    if choice == "Runtime" {
                        guard let runtime else { throw StudioError("Runtime files are missing from this build.") }
                        try Engine.copyRuntime(runtime,to:staged)
                    } else if choice == "Clips" {
                        try ClipExport.write(source,format:format,to:staged,source:file)
                    } else {
                        try Engine.exportChoice(source,name:choice,to:staged,source:file,session:session)
                    }
                }
                finished(url)
                if let results = TrainedResults.current { Task.detached { results.exported(source,choice:choice) } }
            } catch is CancellationError { status = "Cancelled" }
            catch { failed(error,movie:false) }
        }
    }

    private let isMotion = true
    private var canPlay: Bool { page == 1 || page == 2 }
    private var primaryTitle: String {
        switch page {
        case 0: document.project.input == nil ? "Import…" : "Add Clips…"
        case 3: "Start Run"
        case 4: "Export…"
        default: playing ? "Pause":"Play"
        }
    }
    private var primarySymbol: String { canPlay ? (playing ? "pause.fill":"play.fill") : Workspace.icons[page] }
    private func performPrimary() {
        switch page {
        case 0: replacing = document.project.input == nil; importing = true
        case 3: run.train(document,undo:undo,preparedSource:preparedSource)
        case 4: save()
        default: playing.toggle()
        }
    }
    /// A menu, because three segments leave no room for the other buttons in a narrow window.
    @ViewBuilder private var modePicker: some View {
        if page == 2 {
            Picker("Controller",selection:$mode) {
                Text("Classical").tag(0)
                Text("Learned").tag(1)
                Text("Both").tag(2)
            }.pickerStyle(.menu).labelsHidden().fixedSize()
        }
    }

    @ViewBuilder private var moreItems: some View {
        if page == 0 && document.project.input != nil {
            Button("Replace Clips…", systemImage:"arrow.triangle.2.circlepath") {
                replacing = true
                importing = true
            }.disabled(clipJob != nil)
        }
        if page == 1 {
            Button("Add Clips…", systemImage:"plus") {
                replacing = document.project.input == nil
                importing = true
            }.disabled(clipJob != nil)
            Button("Continue to Match",systemImage:"scope") { page = 2; refreshID += 1 }
            Button("Export Clips…",systemImage:"square.and.arrow.up") { exportChoice = "Clips"; page = Workspace.names.count-1 }
                .disabled(clipJob != nil)
        }
        if page == 2 {
            Button("Save Comparison Movie…", systemImage: "film.stack", action: saveComparison)
                .help("Save both controllers side by side at 60 fps using the current camera.")
                .disabled(mode != 2 || recoveryChoice != 0 || exporting || clipJob != nil || run.running || frame?.panes.count != 2)
        }
    }

    private func paneTitle(_ frame: StageFrame,_ i: Int) -> String {
        let title = frame.titles[i]
        return title == "Skeleton" && showMannequin && frame.panes[i].mannequin != nil ? "Mannequin" : title
    }

    private func accessibleDescription(_ frame: StageFrame,_ i: Int) -> String {
        String(format:studioString("%@, matching %@ frame %lld, heading %lld degrees"),studioString(paneTitle(frame,i)),frame.clip,frame.sourceFrame ?? frame.current,Int(document.project["turn"]))
    }

    @ViewBuilder private func panelOverlay(_ frame: StageFrame,_ i: Int) -> some View {
        VStack(alignment:.leading) {
            if showMetrics {
                HStack(spacing:5) {
                    StudioHUD(text:studioString(paneTitle(frame,i)))
                    if page == 2 && recoveryChoice != 0, let normal = frame.cuts.first {
                        StudioHUD(text:studioString(frame.current < normal ? "Getting up":"Normal control"))
                    } else if page == 2 && mode != 2 {
                        ViewThatFits(in:.horizontal) {
                            HStack(spacing:5) {
                                StudioHUD(text:String(format:studioString("Search every %lld frames"),Int(document.project["interval"])))
                                StudioHUD(text:studioString("Inertialized transitions"))
                            }
                            StudioHUD(text:String(format:studioString("Every %lld frames"),Int(document.project["interval"])))
                            EmptyView()
                        }
                    }
                    Spacer(minLength:0)
                    StudioHUD(text:"60 Hz")
                }
            }
            Spacer()
            if page == 2 && recoveryChoice != 0, let normal = frame.cuts.first {
                StudioHUD(text:String(format:studioString("Normal control at %.3f s"),Double(normal)/60))
            } else if page == 2 {
                HStack(alignment:.bottom) {
                    let input = stick ?? CGPoint(x:document.project["turn"]/100,y:document.project["speed"]/3)
                    VStack(spacing:3) {
                        ZStack {
                            Circle().fill(Theme.hudFill)
                            Circle().stroke(Theme.hudSecondary.opacity(0.6))
                            Circle().fill(Theme.accent).frame(width:11,height:11)
                                .offset(x:input.x*18,y:-input.y*18)
                        }.frame(width:50,height:50)
                        Text("Stick input").font(.caption2)
                    }
                    Spacer()
                    if mode != 2 {
                        VStack(alignment:.leading,spacing:5) {
                            Label("Predicted trajectory",systemImage:"circle.fill").foregroundStyle(Theme.accent)
                            if showMatchedPose || !showMannequin || frame.panes[i].mannequin == nil {
                                Label("Matched database frame",systemImage:"figure.walk")
                            }
                        }.font(.caption).padding(8).background(Theme.hudFill,in:RoundedRectangle(cornerRadius:7))
                    }
                }
            } else {
                StudioHUD(text:String(format:studioString("%lld joints · %lld frames"),frame.joints.count,frame.count))
            }
        }.foregroundStyle(Theme.hudText).padding(12).allowsHitTesting(false)
    }

    @ViewBuilder private var footer: some View {
        if let frame {
            if page == 0 {
                HStack {
                    if document.project.input == nil {
                        Label("Sample motion",systemImage:"figure.walk")
                    } else {
                        Label(frame.clip,systemImage:"checkmark.circle").lineLimit(1).truncationMode(.middle)
                        Button("Review Clips",systemImage:"film") { page = 1 }
                    }
                    Spacer()
                    Text("Drop BVH or glTF clips here").foregroundStyle(.secondary)
                }.padding(12)
            } else {
                ContactTimeline(document:document,frame:frame,time:$time,editable:page == 1)
                    .padding(.horizontal,14).padding(.vertical,8)
            }
        }
    }

    private func load(_ urls: [URL], replace: Bool) {
        guard !urls.isEmpty else { return }
        submitEdit(title: replace ? "Import Clips" : "Add Clips") {
            guard urls.count <= 64 else { throw StudioError("Select 1 to 64 clips.") }
            let files = try urls.map { url in
                try Task.checkCancellation()
                let scope = url.startAccessingSecurityScopedResource()
                defer { if scope { url.stopAccessingSecurityScopedResource() } }
                return try ClipFile(url)
            }
            let inputs = files.flatMap(\.takes)
            return (replace ? .replace(inputs) : .append(inputs), files.flatMap(\.notes))
        }
    }

    private func editClips(_ edit: ClipEdit) {
        let title = switch edit {
        case .remove: "Remove Clip"
        case .move: "Move Clip"
        case .restore: "Restore Clip"
        case .trim: "Trim Clip"
        case .append: "Add Clips"
        case .replace: "Import Clips"
        }
        submitEdit(title:title) { (edit, []) }
    }

    private func submitEdit(title: String, makeEdit: @escaping @Sendable () throws -> (ClipEdit, [String])) {
        guard clipJob == nil else { return }
        playing = false
        clipIssue = nil
        func prepare(_ source: Project) -> Task<(Project,Double,[String]),any Error> { Task.detached(priority:.userInitiated) {
            let (edit, notes) = try makeEdit()
            let (next, spans) = try source.validatedEdit(edit)
            let focus: UUID?
            switch edit {
            case let .move(id,_), let .restore(id), let .trim(id,_,_): focus = id
            case let .append(inputs), let .replace(inputs): focus = inputs.first?.id
            case .remove: focus = nil
            }
            let start = spans.first { $0.id == focus && $0.count > 0 }?.offset ?? 0
            let count = spans.last?.end ?? 1
            return (next, (Double(start) + 0.5) / Double(max(1,count)), notes)
        } }
        clipJob = Task {
            defer { clipJob = nil }
            do {
                func result(_ worker: Task<(Project,Double,[String]),any Error>) async throws -> (Project,Double,[String]) {
                    let value = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                    try Task.checkCancellation()
                    return value
                }
                if TrainingGuard.shared.asks(in:document) {
                    // An edit that fails or changes nothing is no reason to stop a training.
                    let now = document.project
                    guard try await result(prepare(now)).0 != now,
                          await TrainingGuard.shared.allowsNewInput(in:document) else { return }
                }
                let source = document.project
                let generation = document.restoreGeneration
                let (next, position, notes) = try await result(prepare(source))
                guard document.restoreGeneration == generation, document.project == source else {
                    throw StudioError("Project changed during import. Please retry.")
                }
                guard next != source else { return }
                document.change(next,undo:undo,name:studioString(title))
                guard document.project == next else { return }
                run.cancel()
                run = TrainingRun()
                frame = nil
                output = nil
                failure = nil
                exportFailure = nil
                status = nil
                recoveryChoice = 0
                time = position
                refreshID += 1
                if !notes.isEmpty { importNotes = notes.joined(separator:"\n") }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { clipIssue = error.localizedDescription }
            }
        }
    }
}
