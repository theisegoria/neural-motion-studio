import CryptoKit
import Darwin
import Foundation
import simd

/// A directory holding the operation journal and derived pose arrays of one project.
///
///     derived.json                         index, reports and file hashes
///     retarget.json                        mapping, options, target name and SHA-256
///     clip.<i>.ops.json                    ordered operations for clip i
///     clip.<i>.clean.rotations.f32         XYZW per joint per frame, as in the pose interchange
///     clip.<i>.clean.root.f32              XYZ in metres per frame
///     clip.<i>.retarget.rotations.f32      the same layout in the target joint order
///     clip.<i>.retarget.root.f32
///
/// The project stays authoritative. A store is used only while its key matches
/// the project and every array matches its recorded hash.
enum DerivedStore {
    /// Increase when cleanup, transfer or import arithmetic changes stored results.
    static let revision = 6
    static let indexName = "derived.json"

    struct Operation: Codable, Equatable {
        var name: String
        var parameters: [String:Double]
        var text: [String:String]?
        /// Zero marks a deterministic step without a random seed.
        var seed: UInt64 = 0
    }

    struct File: Codable, Equatable {
        var name: String
        var bytes: Int
        var sha256: String
    }

    struct Journal: Codable, Equatable {
        var format = "studio.motion.ops"
        var version = 1
        var key: String
        var clip: Int
        var firstFrame: Int
        var frames: Int
        var operations: [Operation]
        var derived: [File]
    }

    struct Chain: Codable, Equatable {
        var source: [String]
        var target: [String]
    }

    struct Mapping: Codable, Equatable {
        var format = "studio.motion.retarget"
        var version = 1
        /// The target file name, relative to the project that embeds its bytes.
        var target: String
        var sha256: String
        var options: [String:Bool]
        var legScale: Float
        var chains: [String:Chain]
        var copied: [String]
        var dropped: [String]
        var atRest: [String]
    }

    struct Index: Codable {
        var format = "studio.motion.derived"
        var version = 1
        var revision = DerivedStore.revision
        var key: String
        var clipEndExclusive: [Int]
        var sourceJoints: Int
        var joints: Int
        var stages: [String]
        var cleanup: FootCleanupReport?
        var retarget: RetargetReport?
        var files: [File]
    }

    /// Where the store of a project file lives, whether or not it exists yet.
    static func directory(for project: URL) -> URL {
        URL(fileURLWithPath:project.path+".derived")
    }

    static func sidecar(_ project: URL) -> URL? {
        let url = directory(for:project)
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath:url.path,isDirectory:&directory) && directory.boolValue ? url : nil
    }

    /// Every setting that can change prepared motion takes part. Controller and
    /// training settings do not, so tuning them keeps the store current.
    static func key(_ project: Project) throws -> String {
        // Get-up tags select recovery rows after preparation. Clips and Match share one key.
        var p = project.sourceTimeline
        p.name = ""
        p.trainingHistory = nil
        for option in ["speed","turn","interval","trajectory","blend","learned","footPosition","footVelocity",
                       "hipVelocity","facing","recoveryPreview","lockControllerFeet","conditionedFit","demoGetups"] {
            p.values[option] = nil
        }
        var hash = SHA256()
        hash.update(data:Data("studio.motion.derived \(revision)\n".utf8))
        if p.steadyFeet { hash.update(data:Data("stationary support \(FootDetection.supportRevision)\n".utf8)) }
        hash.update(data:try p.encoded())
        return hash.finalize().map { String(format:"%02x",$0) }.joined()
    }

    private static func name(_ clip: Int,_ stage: String,_ part: String) -> String {
        "clip.\(clip).\(stage).\(part).f32"
    }

    private static func owns(_ file: String) -> Bool {
        if file == indexName || file == "retarget.json" { return true }
        let parts = file.split(separator:".",omittingEmptySubsequences:false).map(String.init)
        guard parts.count >= 4, parts[0] == "clip", Int(parts[1]) != nil else { return false }
        let rest = parts.dropFirst(2).joined(separator:".")
        return ["ops.json","clean.rotations.f32","clean.root.f32","retarget.rotations.f32","retarget.root.f32"].contains(rest)
    }

    private static func operations(_ project: Project,_ prepared: Database.Prepared) -> [Operation] {
        var list = [Operation(name:"import",parameters:["clips":Double(1+(project.additionalClips?.count ?? 0)),
                                                         "bvhUnitsToMeters":project["scale"],"framesPerSecond":60],
                              text:["input":project.inputName ?? "built-in sample",
                                    "sha256":project.input.map(RetargetBinding.hash) ?? "none"])]
        if project["up"] > 0.5 || project.values["trimStart"] != nil || project.values["trimEnd"] != nil {
            var values = ["zUp":project["up"] > 0.5 ? 1.0:0]
            values["trimStart"] = project.values["trimStart"]
            values["trimEnd"] = project.values["trimEnd"]
            list.append(Operation(name:"trim",parameters:values))
        }
        if let trims = project.clipTrims {
            for (i, range) in trims.enumerated() {
                list.append(Operation(name:"clipTrim",parameters:["index":Double(i),"start":Double(range.start),
                                                                  "endExclusive":Double(range.end)]))
            }
        }
        if project["mirror"] > 0.5 {
            let pairs = project.mirrorPairs ?? MirrorPair.discover(prepared.source.names)
            list.append(Operation(name:"mirror",parameters:["pairs":Double(pairs.count)],
                                  text:["pairs":pairs.map(\.id).joined(separator:" ")]))
        }
        list.append(Operation(name:"feet",parameters:["left":Double(prepared.source.feet[0]),"right":Double(prepared.source.feet[1])]))
        var contactParameters = ["clearanceMeters":project["contact"],
                                 "editedRanges":Double(project.marks.filter { $0.left != nil || $0.right != nil }.count)]
        if project.steadyFeet {
            contactParameters["steadyFeet"] = 1
            contactParameters["supportRevision"] = Double(FootDetection.supportRevision)
        }
        list.append(Operation(name:"contacts",parameters:contactParameters))
        if project.cleanFeet {
            list.append(Operation(name:"clean",parameters:["easeFrames":Double(FootCleanup.easeFrames),
                                                            "rootDropLimitMeters":Double(FootCleanup.dropLimit)]))
        }
        if let binding = project.retarget {
            list.append(Operation(name:"retarget",parameters:["preservePlants":project.preservePlants ? 1:0,
                                                               "pinHands":project["retargetHands"] > 0.5 ? 1:0],
                                  text:["target":binding.filename,"sha256":binding.sha256]))
        }
        return list
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted,.withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    /// Write or refresh a store. Only files this store owns are replaced, all at once when the new ones are complete.
    /// A write that is cancelled or finds no space leaves the old store as it was.
    @discardableResult
    static func write(_ project: Project, to directory: URL) throws -> Index {
        guard project.cleanFeet || project.retarget != nil else {
            throw StudioError("Nothing to derive. Enable cleanup or choose a target rig first.")
        }
        return try write(project,prepared:Database.prepare(project),to:directory)
    }

    /// Store motion that was just prepared for `project`, without preparing it again.
    @discardableResult
    static func write(_ project: Project, prepared: Database.Prepared, to destination: URL) throws -> Index {
        guard prepared.cleaned != nil || prepared.retargeted != nil else {
            throw StudioError("Nothing to derive. Enable cleanup or choose a target rig first.")
        }
        let manager = FileManager.default
        // Follow a link, so the swap below replaces the folder and not the link to it.
        let target = destination.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        let replaces = manager.fileExists(atPath:target.path,isDirectory:&isDirectory)
        if replaces {
            // A directory that holds only store files is a store, with or without the
            // index an interrupted write of an earlier version never reached.
            let existing = try isDirectory.boolValue ? manager.contentsOfDirectory(atPath:target.path) : []
            guard isDirectory.boolValue, existing.allSatisfy({ owns($0) || $0 == ".DS_Store" }) else {
                throw StudioError("Choose a new directory, an empty one or an existing derived store.")
            }
        }
        removeLeftovers(beside:target)
        let directory = staging(for:target)
        try manager.createDirectory(at:directory,withIntermediateDirectories:false)
        defer { discard(directory) }
        let key = try key(project)
        let steps = operations(project,prepared)
        var files = [File]()
        func save(_ name: String,_ data: Data) throws -> File {
            try data.write(to:directory.appendingPathComponent(name),options:.atomic)
            let file = File(name:name,bytes:data.count,sha256:RetargetBinding.hash(data))
            files.append(file)
            return file
        }
        var stages = [(String,Clip)]()
        if let clip = prepared.cleaned { stages.append(("clean",clip)) }
        if let clip = prepared.retargeted { stages.append(("retarget",clip)) }
        var first = 0
        for (i,end) in prepared.source.segments.enumerated() {
            try Task.checkCancellation()
            var derived = [File]()
            for (stage,clip) in stages {
                var rotations = Data(), root = Data()
                rotations.reserveCapacity((end-first)*clip.names.count*16)
                for pose in clip.poses[first..<end] {
                    root.floats([pose.t[0].x,pose.t[0].y,pose.t[0].z])
                    for q in pose.q { rotations.floats([q.vector.x,q.vector.y,q.vector.z,q.vector.w]) }
                }
                derived.append(try save(name(i,stage,"rotations"),rotations))
                derived.append(try save(name(i,stage,"root"),root))
            }
            let journal = Journal(key:key,clip:i,firstFrame:first,frames:end-first,operations:steps,derived:derived)
            _ = try save("clip.\(i).ops.json",encode(journal))
            first = end
        }
        if let binding = project.retarget, let report = prepared.report {
            let mapping = Mapping(target:binding.filename,sha256:binding.sha256,
                                  options:["preservePlants":project.preservePlants,"pinHands":project["retargetHands"] > 0.5],
                                  legScale:report.legScale,
                                  chains:try Retarget.chains(prepared.cleaned ?? prepared.source,binding.decode()),
                                  copied:try Retarget.copied(prepared.cleaned ?? prepared.source,binding.decode()),
                                  dropped:report.dropped,atRest:report.atRest)
            _ = try save("retarget.json",encode(mapping))
        }
        let index = Index(key:key,clipEndExclusive:prepared.source.segments,sourceJoints:prepared.source.names.count,
                          joints:prepared.clip.names.count,stages:stages.map(\.0),cleanup:prepared.cleanup,
                          retarget:prepared.report,files:files)
        try encode(index).write(to:directory.appendingPathComponent(indexName),options:.atomic)
        try Task.checkCancellation()
        try publish(directory,as:target,replaces:replaces)
        return index
    }

    // MARK: Swapping a complete store in

    private static func staging(for target: URL) -> URL {
        target.deletingLastPathComponent()
            .appendingPathComponent("." + target.lastPathComponent + "." + UUID().uuidString + ".writing",isDirectory:true)
    }

    /// Afterwards the old store, if there was one, is at `directory`.
    private static func publish(_ directory: URL, as target: URL, replaces: Bool) throws {
        if renamex_np(directory.path,target.path,UInt32(replaces ? RENAME_SWAP : RENAME_EXCL)) != 0 {
            // Some network volumes can't do this in one step.
            guard errno == ENOTSUP || errno == EINVAL else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
            let manager = FileManager.default
            guard replaces else { return try manager.moveItem(at:directory,to:target) }
            let old = staging(for:target)
            try manager.moveItem(at:target,to:old)
            do { try manager.moveItem(at:directory,to:target) }
            catch {
                try? manager.moveItem(at:old,to:target)
                throw error
            }
            try? manager.moveItem(at:old,to:directory)
        }
        guard replaces, let files = try? FileManager.default.contentsOfDirectory(atPath:directory.path) else { return }
        for file in files where !owns(file) {
            try? FileManager.default.moveItem(at:directory.appendingPathComponent(file),to:target.appendingPathComponent(file))
        }
    }

    /// Removes the files of a store and then its folder, unless something else is in it.
    private static func discard(_ directory: URL) {
        for file in (try? FileManager.default.contentsOfDirectory(atPath:directory.path)) ?? [] where owns(file) {
            unlink(directory.appendingPathComponent(file).path)
        }
        rmdir(directory.path)
    }

    /// What a crash during a write left behind. A day is longer than any write takes.
    private static func removeLeftovers(beside target: URL) {
        let parent = target.deletingLastPathComponent()
        for name in (try? FileManager.default.contentsOfDirectory(atPath:parent.path)) ?? []
        where name.hasPrefix("." + target.lastPathComponent + ".") && name.hasSuffix(".writing") {
            let folder = parent.appendingPathComponent(name,isDirectory:true)
            var item = stat()
            guard lstat(folder.path,&item) == 0, item.st_mode & S_IFMT == S_IFDIR,
                  Date().timeIntervalSince1970-Double(item.st_mtimespec.tv_sec) > 86_400 else { continue }
            discard(folder)
        }
    }

    enum State: String { case current, stale, missing, damaged }

    /// Read the final stage when the store is current. Every failure reads as "not current".
    static func load(_ project: Project, source: Clip, from directory: URL) -> (State,Database.Prepared?) {
        let url = directory.appendingPathComponent(indexName)
        guard let bytes = try? Data(contentsOf:url) else { return (.missing,nil) }
        guard let index = try? JSONDecoder().decode(Index.self,from:bytes), index.format == "studio.motion.derived",
              index.version == 1 else { return (.damaged,nil) }
        guard index.revision == revision, let key = try? key(project), index.key == key else { return (.stale,nil) }
        let wanted = (project.cleanFeet ? ["clean"]:[])+(project.retarget != nil ? ["retarget"]:[])
        guard index.stages == wanted, let stage = wanted.last, index.clipEndExclusive == source.segments,
              index.sourceJoints == source.names.count, index.cleanup != nil || !project.cleanFeet else { return (.damaged,nil) }
        let recorded = Dictionary(index.files.map { ($0.name,$0) },uniquingKeysWith:{ a,_ in a })
        func read(_ name: String,_ count: Int) -> [Float]? {
            guard let file = recorded[name], file.bytes == count*4,
                  let data = try? Data(contentsOf:directory.appendingPathComponent(name),options:.mappedIfSafe),
                  data.count == file.bytes, RetargetBinding.hash(data) == file.sha256 else { return nil }
            return data.withUnsafeBytes { raw in
                var values = [Float](repeating:0,count:count)
                values.withUnsafeMutableBytes { $0.copyMemory(from:raw) }
                return values
            }
        }
        var result = Database.Prepared(source:source,mask:[])
        var names = source.names, parents = source.parents, feet = source.feet, rest: [V3]?
        if let binding = project.retarget {
            guard let rig = try? binding.decode(), let chains = try? rig.resolved(), index.retarget != nil,
                  let left = chains["leftLeg"]?.last, let right = chains["rightLeg"]?.last else { return (.damaged,nil) }
            names = rig.names; parents = rig.parents; feet = [left,right]; rest = rig.joints.map(\.offset)
        }
        guard index.joints == names.count else { return (.damaged,nil) }
        var poses = [Pose]()
        poses.reserveCapacity(source.poses.count)
        var first = 0
        for (i,end) in source.segments.enumerated() {
            let frames = end-first
            guard let rotations = read(name(i,stage,"rotations"),frames*names.count*4),
                  let root = read(name(i,stage,"root"),frames*3),
                  rotations.allSatisfy(\.isFinite), root.allSatisfy(\.isFinite) else { return (.damaged,nil) }
            for f in 0..<frames {
                var t = rest ?? source.poses[first+f].t
                t[0] = V3(root[3*f],root[3*f+1],root[3*f+2])
                let q = (0..<names.count).map { j -> Q in
                    let k = 4*(f*names.count+j)
                    return Q(vector:SIMD4<Float>(rotations[k],rotations[k+1],rotations[k+2],rotations[k+3]))
                }
                poses.append(Pose(t:t,q:q))
            }
            first = end
        }
        guard var clip = try? Clip(names:names,parents:parents,poses:poses,segments:source.segments).assigningFeet(feet) else {
            return (.damaged,nil)
        }
        clip.spans = source.spans
        if project.retarget != nil { result.retargeted = clip } else { result.cleaned = clip }
        result.cleanup = index.cleanup
        result.report = index.retarget
        return (.current,result)
    }

    /// Restore the store beside a project file when it is current. Otherwise prepare the
    /// motion and write the store there, so the next open restores it. A store that cannot
    /// be written never fails the preparation.
    static func refresh(_ prepared: inout Database.Prepared, project: Project, at directory: URL,
                        compute: (inout Database.Prepared) throws -> Void) throws {
        if restore(&prepared,project:project,from:directory) {
            prepared.store = .restored
            return
        }
        try compute(&prepared)
        do {
            try write(project,prepared:prepared,to:directory)
            prepared.store = .written
        } catch let stop as CancellationError {
            throw stop
        } catch {
            prepared.store = .unavailable
        }
    }

    static func restore(_ prepared: inout Database.Prepared, project: Project, from directory: URL) -> Bool {
        guard project.cleanFeet || project.retarget != nil,
              let loaded = load(project,source:prepared.source,from:directory).1 else { return false }
        prepared.cleaned = loaded.cleaned
        prepared.retargeted = loaded.retargeted
        prepared.cleanup = loaded.cleanup
        prepared.report = loaded.report
        return true
    }

    static func command(_ project: Project, source: URL, _ options: [String]) throws -> String {
        var summary = [String:String]()
        if options.first == "--check", options.count <= 2 {
            let directory = options.count == 2 ? URL(fileURLWithPath:options[1]) : URL(fileURLWithPath:source.path+".derived")
            summary["state"] = load(project,source:try Clip.load(project),from:directory).0.rawValue
            summary["directory"] = directory.lastPathComponent
        } else if options.count == 2, options[0] == "--out" {
            let directory = URL(fileURLWithPath:options[1])
            guard directory.standardizedFileURL != source.standardizedFileURL else { throw StudioError(Engine.help) }
            let index = try write(project,to:directory)
            summary = ["state":"current","directory":directory.lastPathComponent,"clips":String(index.clipEndExclusive.count),
                       "frames":String(index.clipEndExclusive.last ?? 0),"joints":String(index.joints),
                       "stages":index.stages.joined(separator:" "),
                       "bytes":String(index.files.reduce(0) { $0+$1.bytes }),"key":index.key]
        } else {
            throw StudioError(Engine.help)
        }
        return String(decoding:try encode(summary),as:UTF8.self)
    }
}

extension Retarget {
    private static func resolved(_ clip: Clip,_ target: RetargetRig) throws -> ([String:[Int]],[String:[Int]]) {
        var source = try RetargetRig(clip)
        if let overrides = target.sourceChains {
            for (role,labels) in overrides { source.chains[role] = labels.isEmpty ? nil : labels }
        }
        return (try source.resolved(),try target.resolved())
    }

    /// Source and target joint names of every role present on both rigs.
    static func chains(_ clip: Clip,_ target: RetargetRig) throws -> [String:DerivedStore.Chain] {
        let (a,b) = try resolved(clip,target)
        var result = [String:DerivedStore.Chain]()
        for (role,ids) in a {
            guard let other = b[role] else { continue }
            result[role] = DerivedStore.Chain(source:ids.map { clip.names[$0] },target:other.map { target.names[$0] })
        }
        return result
    }

    /// Joints outside every chain that transfer by exact name.
    static func copied(_ clip: Clip,_ target: RetargetRig) throws -> [String] {
        let (a,b) = try resolved(clip,target)
        let assigned = Set(a.values.flatMap { $0 }), reserved = Set(b.values.flatMap { $0 })
        return target.names.indices.filter { j in
            guard j > 0, !reserved.contains(j), let i = clip.names.firstIndex(of:target.names[j]) else { return false }
            return i > 0 && !assigned.contains(i)
        }.map { target.names[$0] }
    }
}
