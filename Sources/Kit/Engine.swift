import Foundation
import Darwin
import simd
#if os(macOS)
import ObjectiveC
#endif

/// One document's most recently prepared motion. A fit borrows an immutable
/// database and can pause indefinitely without holding the document lock.
public final class MotionCache: @unchecked Sendable {
    private final class Entry {
        let key: Project
        let directory: String?
        let database: Database
        // Read and published only under lock. Replacing the entry invalidates
        // outstanding fits, even if an edit is later undone.
        var model: MotionModel?

        init(key: Project, directory: String?, database: Database) {
            self.key = key
            self.directory = directory
            self.database = database
        }
    }
    private let lock = NSLock()
    private var saved: Entry?
    private let results: @Sendable () -> TrainedResults?

    public convenience init() { self.init { .current } }
    init(results: @escaping @Sendable () -> TrainedResults?) { self.results = results }

#if os(macOS)
    // The owner is the open document, not a path, project UUID or editor window.
    // Keep one sidecar writer per document and release it on close. Creation is
    // main-actor only. Workers use the returned cache under its existing lock.
    @MainActor private static var documentKey: UInt8 = 0
    @MainActor public static func forDocument(_ owner: AnyObject) -> MotionCache {
        if let cache = objc_getAssociatedObject(owner, &documentKey) as? MotionCache { return cache }
        let cache = MotionCache()
        objc_setAssociatedObject(owner, &documentKey, cache, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return cache
    }
#endif

    /// Only a completed, current fit is eligible for reuse.
    var hasCurrentFit: Bool { lock.withLock { saved?.model != nil } }

    /// Without what only steers, weighs or shows the motion.
    static func key(_ project: Project) -> Project {
        var key = project
        for option in ["speed","turn","interval","trajectory","blend","learned","footPosition","footVelocity","hipVelocity","facing"] { key[option] = 0 }
        key.lockControllerFeet = false
        key.guideStance = false
        key.values["recoveryPreview"] = nil
        return key
    }

    /// `derived` names a store directory. With `refresh` it is the store beside an open
    /// project file: it is written after a computation and followed when the file moves.
    func read(_ project: Project, train: Bool, progress: TrainingProgress? = nil, derived: URL? = nil,
              refresh: Bool = false) throws -> (Database,MotionModel?) {
        let key = Self.key(project)
        let store = refresh && (project.cleanFeet || project.retarget != nil) ? derived?.standardizedFileURL.path : nil

        // Serialize preparation and sidecar replacement for this document.
        // Fitting, progress callbacks and cancellation waits all run outside.
        let (entry, previous) = try lock.withLock { () throws -> (Entry, MotionModel?) in
            try Task.checkCancellation()
            if let saved, saved.key == key, store == nil || saved.directory == store {
                return (saved, saved.model)
            }
            let database = try Database(project: project, derived: derived, refresh: refresh)
            let next = Entry(key: key, directory: store, database: database)
            saved = next
            return (next, nil)
        }
        guard train else { return (entry.database, nil) }
        if let previous, progress == nil { return (entry.database, previous) }
        try Task.checkCancellation()
        // A run with progress was asked for, so it always fits again.
        let kept = progress == nil ? results()?.networks(for: project, on: entry.database) : nil
        let model = try kept ?? MotionModel(entry.database, conditioned: project.conditionedFit, progress: progress)
        try Task.checkCancellation()
        lock.withLock {
            if saved === entry { entry.model = model }
        }
        return (entry.database, model)
    }
}

public enum Engine {
    public static let controls: [Control] = [
        Control("speed","Speed · m/s",0...3,1.2,0.05),
        Control("turn","Turn · degrees",-100...100,28,1),
        Control("interval","Search · frames",1...30,10,1),
        Control("trajectory","Trajectory weight",0...4,0.9,0.1),
        Control("blend","Half-life · frames",0.1...10,2.5,0.1),
        Control("contact","Foot clearance · m",0.005...0.2,0.055,0.005),
        Control("scale","BVH units to m",0.001...1,0.01,0.001),
        Control("learned","Export learned",0...1,0,1)
    ]
    public static let modes = ["Classical","Learned","Both"]
    public static let inputExtensions = ["bvh","glb","gltf"]
    public static let outputExtension = "nmotion"
    public static let help = """
    import clip.bvh|clip.glb|clip.gltf [additional-clips ...] [--bvh-scale metres-per-unit] [--bvh-root channel|add] --out scene.nmotionproject
    contacts project [--mode height|steady --out copy.nmotionproject]
    clips project
    clips project --append clip.bvh [more ...] --out copy.nmotionproject
    clips project --move number destination --out copy.nmotionproject
    clips project --remove number --out copy.nmotionproject
    clips project --trim number first last --out copy.nmotionproject
    clips project --restore number --out copy.nmotionproject
      Clip numbers start at 1. Source frames start at 0, inclusive at 60 Hz.
    tags project
    tags project --mark name first last --out copy.nmotionproject
    tags project --only name --out copy.nmotionproject
    tags project --all --out copy.nmotionproject
      Tag ranges use the full Clips timeline. Match uses the selected rows.
    mirror project --out reflected.nmotionproject
    clean project --out cleaned.nmotionproject
    rig project|skeleton.glb|skeleton.gltf --out rig.json
    retarget project rig.json|skeleton.glb|skeleton.gltf --out adapted.nmotionproject [--no-plants] [--pin-hands]
    derive project --out directory
    derive project --check [directory]
    features project --out clip.nmotiondb
    match project [--frame N] [--guide-stance] [--lock-feet]
    stance-guide project --out guide.nmguide
    foot-clock project --out timing.nmclock
    lock-feet project --out locked.nmotionproject
    train project --out clip.nmotion [--conditioned] [--force]
      Keeps a model that already exists, unless --force replaces it.
    fit-mode project --conditioned|--original --out copy.nmotionproject
    getups project --out demo.nmotionproject
    tag-getup project first last --out tagged.nmotionproject
    recover model.nmotion --pose prone|supine|left|right --out new-folder
    recover model.nmotion --row N --out new-folder
    recover model.nmotion --state returned.nhof --out new-folder [--floor meters]
    evaluate project [--guide-stance] [--lock-feet] [--conditioned]
    holdout --synthetic|--confirmation|--tag-study|--stance-study [--conditioned]
    holdout --stance-study --csv
    holdout --exports database.nmotion learned.nmotion fit.nmotionproject test.nmotionproject [additional-test.nmotionproject ...]
    holdout fit.nmotionproject test.nmotionproject [additional-test.nmotionproject ...] [--conditioned]
    networks project --out new-directory [--conditioned]
    cloth project --out new-directory
    biped-check project|reference.nbref [--require-stride]
    biped project --out reference.nbref
    \(ClipExport.usage)
    """
    static let cache = MotionCache()

    public static func preview(_ project: Project, mode: Int, time: Double) throws -> Preview {
        let (db,model) = try cache.read(project,train: mode != 0)
        let f = min(db.features.count-1, max(0,Int(time * Double(db.features.count))))
        let (pose,id) = try db.match(frame: f,project: project,model: nil)
        let orange = V3(1,0.48,0.045), blue = V3(0.18,0.74,0.98)
        var mesh = Mesh()
        let original = pose.world(db.clip.parents).t
        let minY = original.map(\.y).min()!, maxY = original.map(\.y).max()!
        let scale = 1.62 / max(0.1,maxY-minY)
        func draw(_ p: Pose,_ offset: Float,_ color: V3) {
            let points = p.world(db.clip.parents).t.map { (V3($0.x,$0.y-minY,$0.z) * scale) + V3(offset,-0.8,0) }
            for j in points.indices {
                let parent = db.clip.parents[j]
                let head = db.clip.names[j].lowercased().hasSuffix("head")
                if parent >= 0 {
                    mesh.line(points[parent],points[j],color,width: j <= 3 ? 0.115:0.075)
                }
                mesh.sphere(points[j],radius: head ? 0.107 : 0.043,color: V3(0.88,0.91,0.96))
            }
            for (i,j) in db.clip.feet.enumerated() where db.contacts[i][id] > 0 {
                mesh.box(V3(points[j].x,-0.825,points[j].z),size: V3(0.15,0.018,0.26),color: color)
            }
        }
        if mode != 1 { draw(pose,mode == 2 ? -0.53 : 0,orange) }
        if let model { draw(try db.match(frame: f,project: project,model: model).0,mode == 2 ? 0.53:0,blue) }
        let q = db.query(frame: f,project: project)
        var prev = V3(0,-0.86,0)
        for j in [15,17,19] {
            let x = q[j]/db.invSD[j]+db.mean[j], z = q[j+1]/db.invSD[j+1]+db.mean[j+1]
            let point = V3(x * 0.58,-0.86,z * 0.58)
            mesh.line(prev,point,orange,width: 0.013)
            mesh.sphere(point,radius: 0.025,color: orange)
            prev = point
        }
        return Preview(mesh: mesh,metrics: [("Source","\(db.features.count) frames · \(db.clip.segments.count) clips"),("Skeleton","\(db.clip.names.count) joints"),("Match","Frame \(id)"),("Features","27 · 60 Hz")], curves: db.contacts, labels: ["Left foot","Right foot"],duration:Double(db.features.count) / 60)
    }

    public static func checkDestination(_ url: URL, source: URL?) throws {
        guard let source else { return }
        let a = url.standardizedFileURL.resolvingSymlinksInPath()
        let b = source.standardizedFileURL.resolvingSymlinksInPath()
        let first = try? a.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        let second = try? b.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        guard a.path != b.path, first?.isEqual(second) != true else {
            throw StudioError("Choose an output separate from the source project.")
        }
    }

    public static func export(_ project: Project, to url: URL, source: URL? = nil) throws {
        try checkExportDestination(url, project: source)
        let (db,model) = try cache.read(project,train: project["learned"] > 0.5,derived:source.flatMap(DerivedStore.sidecar))
        try db.pack(model: model).write(to: url,options: .atomic)
    }

    public static func writeDemo(to destination: URL) throws {
        try writeNewProject(Project().encoded(), to: destination)
    }

    // Publish the complete document at once, even if another command claims
    // the requested path while this motion is being prepared.
    private static func writeNewProject(_ bytes: Data, to destination: URL) throws {
        let scratch = destination.deletingLastPathComponent()
            .appendingPathComponent(".motion-edit-" + UUID().uuidString)
        try Task.checkCancellation()
        try bytes.write(to: scratch, options: .atomic)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try Task.checkCancellation()
        guard renamex_np(scratch.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw StudioError("Choose a new output path. Existing files are preserved.") }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    public static func run(_ args: [String]) throws -> String {
        if args.first == "holdout" { return try MotionHoldout.command(Array(args.dropFirst())) }
        var arguments = args
        guard arguments.count >= 2 else { throw StudioError(help) }
        let source = URL(fileURLWithPath: arguments[1])
        if arguments[0] == "biped-check" { return try BipedReadiness.command(arguments,source:source) }
        if arguments[0] == "clips" { return try editClips(arguments, source:source) }
        if arguments[0] == "contacts" { return try FootDetection.command(arguments,source:source) }
        if arguments[0] == "tags" { return try tagCommand(arguments, source:source) }
        if arguments[0] == "recover" { return try RecoveryRun.command(arguments) }
        func out() throws -> URL {
            guard arguments.count == 4, arguments[2] == "--out" else { throw StudioError(help) }
            let destination = URL(fileURLWithPath: arguments[3])
            try checkDestination(destination, source: source)
            if ["features","train","rig","networks","biped","cloth","foot-clock","stance-guide"].contains(arguments[0]) {
                let rawRig = arguments[0] == "rig" && ["glb","gltf"].contains(source.pathExtension.lowercased())
                try checkExportDestination(destination, project: rawRig ? nil : source)
            }
            return destination
        }
        if arguments[0] == "import" {
            var p = Project()
            if let index = arguments.firstIndex(of:"--bvh-scale") {
                guard index >= 2, index == arguments.count-4,
                      arguments[1..<index].contains(where:{ ($0 as NSString).pathExtension.lowercased() == "bvh" }),
                      let value = Double(arguments[index+1]), (0.001...1.0).contains(value) else {
                    throw StudioError("Choose a BVH scale between 0.001 and 1 metre per unit.")
                }
                p["scale"] = value
                arguments.removeSubrange(index...index+1)
            }
            var rootReading = BVHOffsets.replace
            if let index = arguments.firstIndex(of:"--bvh-root") {
                guard index >= 2, index == arguments.count-4, ["channel","add"].contains(arguments[index+1]) else {
                    throw StudioError("Use --bvh-root channel or --bvh-root add after the input files.")
                }
                if arguments[index+1] == "add" { rootReading = .addRoot }
                arguments.removeSubrange(index...index+1)
            }
            guard (4...67).contains(arguments.count), arguments[arguments.count-2] == "--out" else { throw StudioError(help) }
            let files = try arguments[1..<(arguments.count-2)].map { try ClipFile(URL(fileURLWithPath:$0)) }
            let takes = files.flatMap(\.takes)
            guard takes.count <= 64 else {
                throw StudioError("These files hold \(takes.count) takes. A project accepts at most 64.")
            }
            p.input = takes[0].bytes; p.inputName = takes[0].name; p.inputAnimation = takes[0].animation; p.inputOrigin = takes[0].origin
            if takes.count > 1 { p.additionalClips = Array(takes.dropFirst()) }
            if p.clipInputs.contains(where: \.isBVH) { p.bvhOffsets = rootReading }
            let clip = try Clip.load(p)
            let rootConflict = try p.bvhOffsetConflicts().root
            let destination = URL(fileURLWithPath:arguments.last!)
            for file in arguments[1..<(arguments.count-2)] {
                try checkDestination(destination, source: URL(fileURLWithPath:file))
            }
            try writeNewProject(p.encoded(), to: destination)
            var report = "Imported \(clip.poses.count) frames at 60 Hz."
            if takes.count > files.count { report += "\nTakes: " + takes.map(\.name).joined(separator:", ") + "." }
            for note in files.flatMap(\.notes) { report += "\n" + note }
            if rootConflict {
                report += rootReading == .replace ?
                    "\nThe BVH root has an offset and a position channel. The channel was used alone. Use --bvh-root add to add the offset." :
                    "\nThe BVH root has an offset and a position channel. The two were added. Use --bvh-root channel to use the channel alone."
            }
            return report
        }
        if arguments[0] == "rig", ["glb","gltf"].contains(source.pathExtension.lowercased()) {
            let destination = try out()
            guard destination.standardizedFileURL != source.standardizedFileURL else { throw StudioError(help) }
            let rig = try RetargetRig(gltf:GLTF(Data(contentsOf:source,options:.mappedIfSafe)))
            _ = try rig.resolved()
            try rig.encoded().write(to:destination,options:.atomic)
            let rotated = rig.joints.filter { $0.rotation != nil }.count
            return "Wrote a version 2 rig with \(rig.joints.count) joints and \(rotated) rest rotations."
        }
        // A project edit must carry the verified timeline and linked assets into
        // the copy. Runtime exports continue to read only the visible payload.
        let editName = [
            "fit-mode": "Change training method", "getups": "Include four get-ups",
            "tag-getup": "Tag get-up", "lock-feet": "Lock controller feet",
            "retarget": "Apply Rig", "clean": "Clean planted feet", "mirror": "Mirror motion"
        ][arguments[0]]
        let timeline = try editName.map { _ in
            try HistoryTimeline(data: HistoryTimeline.file(source), tool: Studio.cli)
        }
        let original = try Project.read(timeline?.current ?? Data(contentsOf: source))
        func saveEdit(_ project: Project, to destination: URL) throws {
            guard var history = timeline, let editName, history.warnings.isEmpty else {
                throw StudioError("Verify the project history before editing.")
            }
            if history.enrolled {
                guard destination.pathExtension == Studio.projectExtension,
                      destination.deletingLastPathComponent().standardizedFileURL ==
                        source.deletingLastPathComponent().standardizedFileURL else {
                    throw StudioError("Choose a new .nmotionproject beside the original to keep relative history references valid.")
                }
            }
            // Leave redo intact when the setting already has the requested value.
            if project != original { try history.record(project.encoded(), op: editName) }
            try writeNewProject(history.encoded(), to: destination)
        }
        var p = original
        if arguments[0] == "derive" { return try DerivedStore.command(p,source:source,Array(arguments.dropFirst(2))) }
        // A current store beside the project supplies cleaned and retargeted poses.
        let derived = DerivedStore.sidecar(source)
        if arguments[0] == "fit-mode" {
            guard arguments.count == 5, ["--conditioned","--original"].contains(arguments[2]),
                  arguments[3] == "--out" else { throw StudioError(help) }
            p.conditionedFit = arguments[2] == "--conditioned"
            try saveEdit(p, to: URL(fileURLWithPath:arguments[4]))
            return p.conditionedFit ? "Saved the conditioned fit.":"Saved the original fit."
        }
        var replaces = false
        if arguments[0] == "train", let i = arguments.lastIndex(of:"--force"), i > 3 {
            arguments.remove(at:i)
            replaces = true
        }
        if ["train","networks","evaluate"].contains(arguments[0]), arguments.last == "--conditioned" {
            arguments.removeLast()
            p.conditionedFit = true
        }
        if arguments[0] == "getups" || arguments[0] == "tag-getup" {
            if arguments[0] == "getups" {
                p.demoGetups = true
            } else {
                guard arguments.count == 6, let a = Int(arguments[2]), let b = Int(arguments[3]) else { throw StudioError(help) }
                let mark = Annotation(first:a,last:b,tag:"getup",left:nil,right:nil)
                guard mark.valid, p.marks.count < 2000 else { throw StudioError("Invalid getup annotation.") }
                p.marks.append(mark)
                arguments.removeSubrange(2...3)
            }
            let target = try out()
            _ = try Database(project:p)
            try saveEdit(p, to: target)
            return "Saved a project with recovery. Export features or train to include the get-up set."
        }
        if ["match","evaluate"].contains(arguments[0]),
           let i = arguments.dropFirst(2).firstIndex(of:"--guide-stance") {
            p.guideStance = true
            arguments.remove(at:i)
        }
        if ["match","evaluate"].contains(arguments[0]), arguments.last == "--lock-feet" {
            p.lockControllerFeet = true
            arguments.removeLast()
        }
        if arguments[0] == "evaluate" && arguments.count != 2 { throw StudioError(help) }
        if arguments[0] == "lock-feet" {
            let destination = try out()
            guard destination.standardizedFileURL != source.standardizedFileURL else { throw StudioError(help) }
            p.lockControllerFeet = true
            try Database(project:p).validatePlantChains()
            try saveEdit(p, to: destination)
            return "Enabled controller plants. NMOT model bytes are unchanged."
        }
        if arguments[0] == "rig" {
            let rig = try RetargetRig(Clip.load(p))
            _ = try rig.resolved()
            let destination = try out()
            guard destination.standardizedFileURL != source.standardizedFileURL else { throw StudioError(help) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys,.prettyPrinted]
            try encoder.encode(rig).write(to:destination,options:.atomic)
            return "Wrote a neutral rig with \(rig.joints.count) joints."
        }
        if arguments[0] == "retarget" {
            guard arguments.count >= 5, arguments[3] == "--out" else { throw StudioError(help) }
            let rig = URL(fileURLWithPath:arguments[2])
            let output = URL(fileURLWithPath:arguments[4])
            guard ![source.standardizedFileURL,rig.standardizedFileURL].contains(output.standardizedFileURL) else {
                throw StudioError("Choose a separate output project.")
            }
            var next = p
            try next.setTarget(Data(contentsOf:rig,options:.mappedIfSafe),filename:rig.lastPathComponent)
            for flag in arguments.dropFirst(5) {
                switch flag {
                case "--no-plants": next.preservePlants = false
                case "--pin-hands": next["retargetHands"] = 1
                default: throw StudioError(help)
                }
            }
            let (db,_) = try cache.read(next,train:false)
            guard let report = db.retarget else { throw StudioError("Missing retarget report.") }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys,.prettyPrinted]
            let json = try encoder.encode(report)
            try saveEdit(next, to: output)
            return String(decoding:json,as:UTF8.self)
        }
        if arguments[0] == "clean" {
            let destination = try out()
            guard destination.standardizedFileURL != source.standardizedFileURL else {
                throw StudioError("Choose a separate destination for the cleaned project.")
            }
            var next = p
            next.cleanFeet = true
            let (db,_) = try cache.read(next,train:false)
            guard let report = db.cleanup else { throw StudioError("Missing cleanup measurements.") }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
            let json = try encoder.encode(report)
            try saveEdit(next, to: destination)
            return String(decoding:json,as:UTF8.self)
        }
        if arguments[0] == "mirror" {
            var reflected = p
            reflected["mirror"] = p["mirror"] > 0.5 ? 0:1
            _ = try Clip.load(reflected)
            try saveEdit(reflected, to: out())
            return "Saved reflected project."
        }
        if arguments[0] == "train" {
            let destination = try out()
            var report = ""
            let name = try ModelOutput.write(to: destination, source: source, force: replaces) { file in
                let (db,model) = try cache.read(p,train: true,derived: derived)
                let packed = db.pack(model: model)
                try packed.write(to: file)
                report = "\(packed.count) bytes, \(db.features.count) frames"
            }
            return name == destination.lastPathComponent ? report : report + "\nSaved as " + name + "."
        }
        let (db,model) = try cache.read(p,train: ["evaluate","networks"].contains(arguments[0]),derived:derived)
        switch arguments[0] {
        case "foot-clock":
            let destination = try out()
            let clock = db.clockFile()
            try clock.write(to:destination,options:.withoutOverwriting)
            return "\(clock.count) bytes, \(db.features.count) frames at 60 Hz across \(db.clip.segments.count) segments."
        case "stance-guide":
            let destination = try out()
            let guide = try db.guideFile()
            try guide.write(to:destination,options:.withoutOverwriting)
            return "\(guide.count) bytes, \(db.stanceGuide.spans[0]) left and \(db.stanceGuide.spans[1]) right stance intervals."
        case "networks":
            guard let model else { throw StudioError("No trained model.") }
            try db.exportNetworks(model,directory:out())
            return "Exported Core ML and ONNX projector, stepper and decompressor."
        case "biped":
            let destination = try out()
            guard source.standardizedFileURL.resolvingSymlinksInPath() != destination.standardizedFileURL.resolvingSymlinksInPath() else {
                throw StudioError("Choose a reference file separate from the project.")
            }
            let report = try db.biped(p,to:destination)
            return "Exported a 60 Hz Biped motion reference. " + report.summary
        case "cloth":
            try db.cloth(out())
            return "Exported local rotations, local translations and root track."
        case "features":
            let packed = db.pack(model: model)
            try packed.write(to: out(),options: .atomic)
            return "\(packed.count) bytes, \(db.features.count) frames"
        case "match":
            let f = arguments.count == 2 ? 0 : (arguments.count == 4 && arguments[2] == "--frame" ? Int(arguments[3]) : nil)
            guard let f, db.features.indices.contains(f) else { throw StudioError("Frame out of range.") }
            let (pose,id) = try db.match(frame: f,project: p,model: nil)
            var result = ["match":[Float(id)],"pose":pose.vector]
            if p.matchTag != nil, let rows = db.clip.sourceRows { result["sourceFrame"] = [Float(rows[id])] }
            return String(decoding: try JSONEncoder().encode(result),as: UTF8.self)
        case "evaluate":
            guard let model else { throw StudioError("No trained model.") }
            return try db.compare(p,model)
        default: throw StudioError(help)
        }
    }
}

/// Only the names of the linked assets are needed. Reading this projection
/// skips the embedded clips and avoids reconstructing each prior version of the motion.
private enum MotionInputs {
    struct Links: Decodable { let references: [HistoryReference] }
    struct Change: Decodable { let before, after: Links }
    struct Head: Decodable { let original, base: Links }
    struct Storage: Decodable { let head: Head, journal: String }
    struct Suite: Decodable { let references: [HistoryReference], history: Storage }
    struct Saved: Decodable { let suite: Suite? }

    static func check(_ url: URL, project: URL, live: HistoryTimeline?) throws {
        let decoder = JSONDecoder()
        let bytes = try Data(contentsOf: project, options: .mappedIfSafe)
        var paths = Set<String>()
        func include(_ references: [HistoryReference]) throws {
            for reference in references {
                try reference.validate()
                paths.insert(reference.path)
            }
        }
        func includeStep(_ data: Data) throws {
            try Task.checkCancellation()
            let step = try decoder.decode(Change.self, from: data)
            try include(step.before.references)
            try include(step.after.references)
        }
        if let saved = try decoder.decode(Saved.self, from: bytes).suite {
            try include(saved.references)
            try include(saved.history.head.base.references)
            try include(saved.history.head.original.references)
            for line in saved.history.journal.utf8.split(separator: 10) {
                try includeStep(Data(line))
            }
        }
        if let live {
            try include(live.references)
            let encoder = JSONEncoder()
            for step in live.steps { try includeStep(encoder.encode(step)) }
        }

        // A linked directory protects the whole bundle, including a new
        // output beneath a symlink to a subdirectory of that bundle.
        // A project can itself be opened through an alias in a different folder.
        let sources = Set([project.standardizedFileURL, project.standardizedFileURL.resolvingSymlinksInPath()])
        let output = url.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(url.lastPathComponent)
        var ancestors = Set<String>()
        var part = output
        while part.path != "/" && !part.path.isEmpty {
            ancestors.insert(part.path.lowercased())
            part.deleteLastPathComponent()
        }
        for source in sources {
            let root = source.deletingLastPathComponent()
            let inputs = paths.map { root.appendingPathComponent($0) } + [DerivedStore.directory(for: source)]
            for input in inputs {
                try Task.checkCancellation()
                if ancestors.contains(input.standardizedFileURL.resolvingSymlinksInPath().path.lowercased()) {
                    throw StudioError("Choose an output outside the project’s linked files and prepared motion.")
                }
            }
        }
    }
}

/// A save panel may authorize replacing a particular file. A new file at
/// the same path during a long fit has not been approved for replacement.
private struct MotionOutput: Equatable {
    let device: dev_t
    let inode: ino_t
    let seconds: Int
    let nanoseconds: Int

    init?(_ url: URL, project: URL?, live: HistoryTimeline? = nil) throws {
        guard url.isFileURL, url.pathExtension.lowercased() != Studio.projectExtension else {
            throw StudioError("Choose an output separate from the source project.")
        }
        if let project {
            try Engine.checkDestination(url, source: project)
            try MotionInputs.check(url, project: project, live: live)
        }
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw StudioError("Choose a new destination instead of a folder or linked file.")
        }
        device = info.st_dev
        inode = info.st_ino
        seconds = info.st_ctimespec.tv_sec
        nanoseconds = info.st_ctimespec.tv_nsec
    }
}

extension Engine {
    static func checkExportDestination(_ url: URL, project: URL?) throws {
        _ = try MotionOutput(url, project: project)
    }

    /// Keep disk I/O and generation off the main actor. Recheck the saved
    /// and unsaved links at publication, including links added during a fit.
    @concurrent public static func writeEditorExport(to destination: URL,
        document: @MainActor @Sendable () -> (URL?, HistoryTimeline?),
        write: @Sendable (URL) async throws -> Void) async throws {
        try Task.checkCancellation()
        let (source, history) = await document()
        let prior = try MotionOutput(destination, project: source, live: history)
        let directory = destination.deletingLastPathComponent()
            .appendingPathComponent(".motion-export-" + UUID().uuidString, isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        let staged = directory.appendingPathComponent(destination.lastPathComponent)
        try Task.checkCancellation()
        try await write(staged)
        try Task.checkCancellation()
        let (current, updated) = await document()
        guard current == source, try MotionOutput(destination, project: current, live: updated) == prior else {
            throw StudioError("The project location or output changed during export. Choose the destination again.")
        }
        try Task.checkCancellation()
        if prior == nil {
            guard renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                if code == .ENOTSUP || code == .EOPNOTSUPP {
                    throw StudioError(String(localized: "This disk cannot publish an export without the risk of replacing a file. Export to a Mac-formatted disk, then copy the result."))
                }
                throw POSIXError(code)
            }
        } else {
            guard try staged.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw StudioError("Choose a new folder for this export.")
            }
            _ = try files.replaceItemAt(destination, withItemAt: staged)
        }
    }
}
