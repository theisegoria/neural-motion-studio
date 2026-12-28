import Foundation
import simd

/// Checks a folder of clips file by file, without a project. Each file is released before the next.
public enum ClipCheck {
    /// What a clip may do before it is flagged. A JSON null turns a check off.
    public struct Limits: Codable, Equatable, Sendable {
        public var jointJumpDegrees: Double? = 60
        public var footSlideCmPerSecond: Double? = 4
        public var rootPopCm: Double? = 3
        public var loopGapCm: Double? = 3
        public var loopGapDegrees: Double? = 5
        public var frozenJoints = true
        /// Clip names, or `file.glb/Take`, that must loop. `*` matches any characters.
        public var loops = [String]()
        public var bvhMetersPerUnit = 0.01

        public init() {}

        public init(data: Data) throws {
            guard let object = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else {
                throw StudioError("The limits file is not a JSON object.")
            }
            self.init()
            func number(_ value: Any,_ key: String,_ range: ClosedRange<Double>) throws -> Double {
                guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), range.contains(n.doubleValue) else {
                    throw StudioError("Invalid limit: \(key).")
                }
                return n.doubleValue
            }
            for key in object.keys.sorted() {
                let value = object[key]!
                func limit(_ range: ClosedRange<Double>) throws -> Double? { value is NSNull ? nil : try number(value,key,range) }
                switch key {
                case "jointJumpDegrees": jointJumpDegrees = try limit(0...180)
                case "footSlideCmPerSecond": footSlideCmPerSecond = try limit(0...10_000)
                case "rootPopCm": rootPopCm = try limit(0...10_000)
                case "loopGapCm": loopGapCm = try limit(0...10_000)
                case "loopGapDegrees": loopGapDegrees = try limit(0...180)
                case "frozenJoints":
                    guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw StudioError("Invalid limit: \(key).") }
                    frozenJoints = n.boolValue
                case "loops":
                    guard let names = value as? [String], names.count <= 4096, names.allSatisfy({ !$0.isEmpty }) else {
                        throw StudioError("Invalid limit: \(key).")
                    }
                    loops = names
                case "bvhMetersPerUnit": bvhMetersPerUnit = try number(value,key,0.001...1)
                default: throw StudioError("Unknown limit: \(key).")
                }
            }
        }

        /// Writes a disabled check as null, so the limits of a report work as a limits file.
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy:CodingKeys.self)
            try c.encode(jointJumpDegrees,forKey:.jointJumpDegrees)
            try c.encode(footSlideCmPerSecond,forKey:.footSlideCmPerSecond)
            try c.encode(rootPopCm,forKey:.rootPopCm)
            try c.encode(loopGapCm,forKey:.loopGapCm)
            try c.encode(loopGapDegrees,forKey:.loopGapDegrees)
            try c.encode(frozenJoints,forKey:.frozenJoints)
            try c.encode(loops,forKey:.loops)
            try c.encode(bvhMetersPerUnit,forKey:.bvhMetersPerUnit)
        }

        func isLoop(file: String, take: String?) -> Bool {
            let name = (file as NSString).lastPathComponent
            let names = [take,file,name,(name as NSString).deletingPathExtension].compactMap { $0 } +
                (take.map { ["\(file)/\($0)","\(name)/\($0)"] } ?? [])
            return loops.contains { pattern in names.contains { Self.matches(Array(pattern),Array($0)) } }
        }

        private static func matches(_ pattern: [Character],_ text: [Character]) -> Bool {
            var p = 0, t = 0, star = -1, mark = 0
            while t < text.count {
                if p < pattern.count, pattern[p] == "*" { star = p; mark = t; p += 1 }
                else if p < pattern.count, pattern[p] == text[t] { p += 1; t += 1 }
                else if star >= 0 { p = star+1; mark += 1; t = mark }
                else { return false }
            }
            return pattern[p...].allSatisfy { $0 == "*" }
        }
    }

    /// Frames count from 0 on the 60 Hz timeline that Clips shows.
    public struct Finding: Codable, Equatable, Sendable {
        public enum Check: String, Codable, Sendable { case jointJump, footSlide, rootPop, loopGap, loopAngle, frozenJoint }
        public let check: Check
        public let joint: String
        public let frame: Int
        /// Degrees, cm/s or cm. Nil for a frozen joint.
        public let value, limit: Double?
    }

    public struct Measure: Codable, Equatable, Sendable {
        public let value: Double
        public let joint: String
        public let frame: Int
    }

    public struct Foot: Codable, Equatable, Sendable {
        public let joint: String
        /// Share of the clip in which the foot is planted. Read the slide beside it: a foot
        /// that slides fast is not planted at all.
        public let plantedPercent: Double
        /// Mean horizontal speed over adjacent planted frames. Nil without a planted pair.
        public let slideCmPerSecond: Double?
        /// The planted interval of 0.1 s or more that slides fastest.
        public let worst: Measure?
    }

    public struct Row: Codable, Equatable, Sendable, Identifiable {
        public var id: String { file + "\n" + String(animation ?? -1) }
        public let file: String
        public let take: String?
        public let animation: Int?
        public var error: String?
        public var frames = 0
        public var isLoop = false
        public var jointJumpDegrees: Measure?
        public var feet = [Foot]()
        public var rootPopCm: Measure?
        public var loopGapCm: Measure?
        public var loopGapDegrees: Measure?
        public var findings = [Finding]()
        /// How far the worst finding is past its limit, for sorting. Unreadable files come first.
        public var severity: Double {
            if error != nil { return .infinity }
            return findings.map { min(1_000_000,($0.value ?? 1)/max($0.limit ?? 1,0.001)) }.max() ?? 0
        }
        public var worst: Finding? { findings.max { ($0.value ?? 1)/max($0.limit ?? 1,0.001) < ($1.value ?? 1)/max($1.limit ?? 1,0.001) } }
        public var title: String { take.map { "\(file) / \($0)" } ?? file }

        init(file: String, take: String?, animation: Int?) {
            self.file = file; self.take = take; self.animation = animation
        }
    }

    public struct Report: Codable, Equatable, Sendable {
        public var format = "nmotion.check"
        public var version = 1
        public let limits: Limits
        public let files: Int
        public let flagged, failed: Int
        public let notes: [String]
        public let rows: [Row]
        public var passed: Bool { flagged == 0 && failed == 0 }

        public func json() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys,.prettyPrinted,.withoutEscapingSlashes]
            return try encoder.encode(self) + Data("\n".utf8)
        }
    }

    // MARK: Folder

    public static let fileExtensions = ["bvh","glb","gltf"]

    /// Clip files below `folder` as relative paths in byte order. Hidden files and links are left out.
    public static func files(in folder: URL) throws -> [String] { try scan(folder).files }

    /// A subfolder that cannot be read is listed and does not stop the others.
    private static func scan(_ folder: URL) throws -> (files: [String], unreadable: [String]) {
        let manager = FileManager.default
        var isFolder: ObjCBool = false
        guard manager.fileExists(atPath:folder.path,isDirectory:&isFolder), isFolder.boolValue else {
            throw StudioError("Choose a folder of BVH or glTF clips.")
        }
        var result = [String](), unreadable = [String](), pending = [""]
        while let relative = pending.popLast() {
            let url = relative.isEmpty ? folder : folder.appendingPathComponent(relative)
            let names: [String]
            do { names = try manager.contentsOfDirectory(atPath:url.path) } catch {
                guard !relative.isEmpty else { throw StudioError("This folder could not be read: \(folder.lastPathComponent).") }
                unreadable.append(relative)
                continue
            }
            for name in names where !name.hasPrefix(".") {
                let path = relative.isEmpty ? name : relative + "/" + name
                let type = (try? manager.attributesOfItem(atPath:folder.appendingPathComponent(path).path))?[.type] as? FileAttributeType
                if type == .typeDirectory { pending.append(path) }
                else if type == .typeRegular, fileExtensions.contains((name as NSString).pathExtension.lowercased()) { result.append(path) }
            }
        }
        guard !result.isEmpty || !unreadable.isEmpty else { throw StudioError("No BVH or glTF clips in this folder.") }
        func sorted(_ paths: [String]) -> [String] { paths.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) } }
        return (sorted(result),sorted(unreadable))
    }

    /// `progress` receives the number of files done and the total.
    public static func run(_ folder: URL, limits: Limits = Limits(),
                           progress: (@Sendable (Int, Int) -> Void)? = nil) throws -> Report {
        let (paths,unreadable) = try scan(folder)
        var rows = [Row](), motions = [Motion?](), notes = [String]()
        for path in unreadable {
            var row = Row(file:path,take:nil,animation:nil)
            row.error = "This folder could not be read."
            rows.append(row); motions.append(nil)
        }
        for (i,path) in paths.enumerated() {
            try Task.checkCancellation()
            try autoreleasepool {
                let (found,moved,said) = try read(folder.appendingPathComponent(path),path:path,limits:limits)
                rows += found; motions += moved; notes += said
            }
            progress?(i+1,paths.count)
        }
        if limits.frozenJoints { findFrozen(&rows,motions) }
        return Report(limits:limits,files:paths.count,flagged:rows.filter { !$0.findings.isEmpty }.count,
                      failed:rows.filter { $0.error != nil }.count,notes:notes,rows:rows)
    }

    /// Largest turn or move of each joint away from its first pose, for comparison between clips.
    struct Motion {
        let skeleton: Int
        let degrees, meters: [Float]
        let names: [String]
    }

    private static func read(_ url: URL, path: String, limits: Limits) throws -> ([Row],[Motion?],[String]) {
        func failure(_ error: Error,_ row: Row) throws -> Row {
            if error is CancellationError { throw error }
            var row = row
            // Decoder and file errors carry absolute paths or change between systems.
            row.error = (error as? StudioError)?.localizedDescription ?? "The file could not be read as BVH or glTF."
            return row
        }
        let file: ClipFile
        do { file = try ClipFile(name:url.lastPathComponent,bytes:Data(contentsOf:url),keepingUnreadable:true) } catch {
            return ([try failure(error,Row(file:path,take:nil,animation:nil))],[nil],[])
        }
        var rows = [Row](), motions = [Motion?](), scene: GLTF?
        for take in file.takes {
            try Task.checkCancellation()
            var row = Row(file:path,take:take.animation == nil ? nil : take.name,animation:take.animation)
            row.isLoop = limits.isLoop(file:path,take:row.take)
            do {
                let keyed: KeyedClip
                if take.isBVH { keyed = try KeyedClip(bvh:take.bytes,scale:Float(limits.bvhMetersPerUnit)) } else {
                    if scene == nil { scene = try GLTF(take.bytes) }
                    keyed = try KeyedClip(gltf:scene!,animation:take.animation)
                }
                motions.append(measure(keyed,&row,limits))
            } catch {
                row = try failure(error,row)
                motions.append(nil)
            }
            rows.append(row)
        }
        return (rows,motions,file.reportNotes(path:path))
    }

    /// A project that shows one checked take in Clips, read the way the check read it.
    public static func project(_ row: Row, in folder: URL, limits: Limits = Limits()) throws -> Project {
        let file = try ClipFile(folder.appendingPathComponent(row.file))
        guard let take = file.takes.first(where:{ $0.animation == row.animation }) else {
            throw StudioError("The file changed after the check. Check the folder again.")
        }
        var project = Project()
        if take.isBVH { project["scale"] = limits.bvhMetersPerUnit }
        project = try project.editingClips(.replace([take]))
        project.steadyFeet = true
        guard try Clip.load(project).poses.count == row.frames else {
            throw StudioError("The file changed after the check. Check the folder again.")
        }
        return project
    }

    static func measured(clip bytes: Data, animation: Int?) -> Row? {
        var row = Row(file:"",take:nil,animation:animation)
        guard let scene = try? GLTF(bytes), let keyed = try? KeyedClip(gltf:scene,animation:animation) else { return nil }
        _ = measure(keyed,&row,Limits())
        return row
    }

    // MARK: One clip

    /// A clip at 60 Hz beside the keys that its file holds.
    struct KeyedClip {
        struct Track {
            let joint: Int, rotation: Bool, step: Bool
            let count: Int
            let time: (Int) -> Float
            let key: (Int) -> SIMD4<Float>
        }
        let clip: Clip
        let tracks: [Track]

        init(bvh bytes: Data, scale: Float) throws {
            var parser = try BVH(data:bytes)
            let (poses,step) = try parser.keys(scale:scale,offsets:.replace)
            clip = try parser.clip(poses,step:step)
            tracks = clip.names.indices.flatMap { j in
                [true,false].map { rotation in
                    Track(joint:j,rotation:rotation,step:false,count:poses.count,time:{ Float($0)*step },
                          key:{ rotation ? poses[$0].q[j].vector : SIMD4(poses[$0].t[j],0) })
                }
            }
        }

        init(gltf scene: GLTF, animation: Int?) throws {
            let curves = try GLTFCurves(scene,animation:animation)
            clip = try curves.clip()
            tracks = curves.tracks.map { track in
                Track(joint:track.joint,rotation:track.rotation,step:track.interpolation == .step,count:track.times.count,
                      time:{ track.times[$0] },key:{ track.key($0) })
            }.sorted { ($0.joint,$0.rotation ? 1:0) < ($1.joint,$1.rotation ? 1:0) }
        }

        /// The first 60 Hz frame that shows key `k`. A rounded frame time in the file may put a key just after
        /// its frame, so a blended curve gets a quarter of the key interval as slack, up to a quarter frame.
        func frame(_ track: Track,_ k: Int) -> Int {
            let tick = track.time(k)*60
            let slack = track.step || k == 0 ? 0.01 : min(0.25,max(0.01,0.25*(tick-track.time(k-1)*60)))
            return min(clip.poses.count-1,max(0,Int((tick-slack).rounded(.up))))
        }
    }

    /// Keys further apart than this are poses to blend between, not neighbouring samples.
    static let sampleGap: Float = 0.0505

    private static func rounded(_ value: Float) -> Double { (Double(value)*10_000).rounded()/10_000 }

    /// The angle of the rotation between two unit quaternions. The chord stays accurate near zero.
    static func degrees(_ a: SIMD4<Float>,_ b: SIMD4<Float>) -> Float {
        let u = simd_normalize(a), v = simd_normalize(b)
        let chord = min(simd_length(u-v),simd_length(u+v))
        return 4*asin(min(1,chord/2))*180/Float.pi
    }

    /// Joints from the root down to the lowest one above both feet.
    static func pelvisChain(_ clip: Clip) -> [Int] {
        func chain(_ joint: Int) -> [Int] {
            var result = [joint]
            while let j = result.last, clip.parents[j] >= 0 { result.append(clip.parents[j]) }
            return result.reversed()
        }
        let common = zip(chain(clip.feet[0]),chain(clip.feet[1])).prefix { $0 == $1 }.map(\.0)
        return common.isEmpty ? [0] : common
    }

    private static func measure(_ keyed: KeyedClip,_ row: inout Row,_ limits: Limits) -> Motion {
        let clip = keyed.clip, count = clip.poses.count, names = clip.names
        let chain = pelvisChain(clip)
        row.frames = count

        var jump: (Float,Int,Int)?, pop: (Float,Int,Int)?
        for track in keyed.tracks where track.count > 1 {
            if track.rotation {
                for k in 1..<track.count where track.step || track.time(k)-track.time(k-1) <= sampleGap {
                    let angle = degrees(track.key(k-1),track.key(k))
                    if angle > jump?.0 ?? -1 { jump = (angle,track.joint,keyed.frame(track,k)) }
                }
            } else if track.count > 2, chain.contains(track.joint) {
                // A STEP key counts by how long it is held, whatever came before it.
                for k in 1..<(track.count-1) where track.step ? track.time(k+1)-track.time(k) <= sampleGap
                                                             : track.time(k+1)-track.time(k-1) <= 2*sampleGap {
                    let a = track.key(k-1), b = track.key(k), c = track.key(k+1)
                    // The detour out to one key and back. Steady travel has none.
                    let detour = max(0,simd_length(b-a)+simd_length(c-b)-simd_length(c-a))/2
                    if detour > pop?.0 ?? -1 { pop = (detour,track.joint,keyed.frame(track,k)) }
                }
            }
        }
        row.jointJumpDegrees = jump.map { Measure(value:rounded($0.0),joint:names[$0.1],frame:$0.2) }
        row.rootPopCm = pop.map { Measure(value:rounded($0.0*100),joint:names[$0.1],frame:$0.2) }

        let world = clip.poses.map { $0.world(clip.parents) }
        row.feet = feet(clip,world)

        // Remove travel and turn about the vertical, then compare the last pose with the first.
        let first = world[0], last = world[count-1], pelvis = chain.last!
        let turn = (last.q[pelvis]*first.q[pelvis].inverse).vector
        let flat = SIMD4<Float>(0,turn.y,0,turn.w)
        let back = simd_length_squared(flat) > 1e-8 ? Q(vector:simd_normalize(flat)).inverse : identityQ
        let a = first.t[pelvis], b = last.t[pelvis]
        var gap: (Float,Int) = (-1,0), bend: (Float,Int) = (-1,0)
        for j in names.indices {
            let from = first.t[j]-V3(a.x,0,a.z), to = back.act(last.t[j]-V3(b.x,0,b.z))
            // A joint must exceed its parents by a hair to be named instead of them.
            let distance = simd_distance(from,to)
            if distance > gap.0+1e-5 { gap = (distance,j) }
            let angle = chain.contains(j) ? degrees(first.q[j].vector,(back*last.q[j]).vector)
                                          : degrees(clip.poses[0].q[j].vector,clip.poses[count-1].q[j].vector)
            if angle > bend.0+1e-3 { bend = (angle,j) }
        }
        row.loopGapCm = Measure(value:rounded(gap.0*100),joint:names[gap.1],frame:count-1)
        row.loopGapDegrees = Measure(value:rounded(bend.0),joint:names[bend.1],frame:count-1)

        func flag(_ check: Finding.Check,_ measure: Measure?,_ limit: Double?) {
            guard let measure, let limit, measure.value > limit else { return }
            row.findings.append(Finding(check:check,joint:measure.joint,frame:measure.frame,value:measure.value,limit:limit))
        }
        flag(.jointJump,row.jointJumpDegrees,limits.jointJumpDegrees)
        for foot in row.feet { flag(.footSlide,foot.worst,limits.footSlideCmPerSecond) }
        flag(.rootPop,row.rootPopCm,limits.rootPopCm)
        if row.isLoop {
            flag(.loopGap,row.loopGapCm,limits.loopGapCm)
            flag(.loopAngle,row.loopGapDegrees,limits.loopGapDegrees)
        }

        var degreesMoved = [Float](repeating:0,count:names.count), metersMoved = degreesMoved
        let start = clip.poses[0]
        for pose in clip.poses {
            for j in names.indices {
                degreesMoved[j] = max(degreesMoved[j],degrees(start.q[j].vector,pose.q[j].vector))
                metersMoved[j] = max(metersMoved[j],simd_distance(start.t[j],pose.t[j]))
            }
        }
        var hasher = FNV()
        for j in names.indices { hasher.add(names[j]); hasher.add(String(clip.parents[j])) }
        return Motion(skeleton:hasher.value,degrees:degreesMoved,meters:metersMoved,names:names)
    }

    /// The steady contact detector of Clips, on the clip as it stands.
    static func feet(_ clip: Clip,_ world: [Pose]) -> [Foot] {
        let mask = FootDetection.steady(clip,world:world,clearance:Float(Project()["contact"]))
        return clip.feet.enumerated().map { side,joint in
            var planted = 0, pairs = 0, travel = 0.0
            var worst: (Double,Int)?
            var i = 0
            while i < world.count {
                guard mask[side][i] > 0 else { i += 1; continue }
                let start = i
                var distance = 0.0
                while i < world.count, mask[side][i] > 0, clip.starts[i] == clip.starts[start] {
                    if i > start {
                        let d = world[i].t[joint]-world[i-1].t[joint]
                        distance += hypot(Double(d.x),Double(d.z))
                    }
                    i += 1
                }
                planted += i-start
                pairs += i-start-1
                travel += distance
                if i-start >= 6 {
                    let speed = distance*60/Double(i-start-1)
                    if speed > worst?.0 ?? -1 { worst = (speed,start) }
                }
            }
            func centimeters(_ speed: Double) -> Double { (speed*1_000_000).rounded()/10_000 }
            return Foot(joint:clip.names[joint],plantedPercent:(Double(planted)*1000/Double(world.count)).rounded()/10,
                        slideCmPerSecond:pairs > 0 ? centimeters(travel*60/Double(pairs)) : nil,
                        worst:worst.map { Measure(value:centimeters($0.0),joint:clip.names[joint],frame:$0.1) })
        }
    }

    private struct FNV {
        private var state: UInt64 = 14695981039346656037
        var value: Int { Int(truncatingIfNeeded:state) }
        mutating func add(_ text: String) {
            for byte in Array(text.utf8)+[0] { state = (state ^ UInt64(byte)) &* 1099511628211 }
        }
    }

    /// A joint that turns 1° or moves 1 mm in most clips of a skeleton, and is still in this one.
    private static func findFrozen(_ rows: inout [Row],_ motions: [Motion?]) {
        for group in Dictionary(grouping:motions.indices.filter { motions[$0] != nil },by:{ motions[$0]!.skeleton }).values
            where group.count >= 3 {
            let names = motions[group[0]]!.names
            for j in names.indices {
                let moving = group.filter { motions[$0]!.degrees[j] >= 1 || motions[$0]!.meters[j] >= 0.001 }.count
                guard moving*2 > group.count else { continue }
                for i in group where motions[i]!.degrees[j] < 0.05 && motions[i]!.meters[j] < 0.00005 {
                    rows[i].findings.append(Finding(check:.frozenJoint,joint:names[j],frame:0,value:nil,limit:nil))
                }
            }
        }
    }

    // MARK: Command

    public static let usage = "check <folder> [--limits limits.json] [--out new-directory] [--json]"

    /// Exit 0 when nothing passed a limit, 1 when something did or a file failed, 64 for wrong usage.
    public static func command(_ arguments: [String]) -> (output: String, error: String?, code: Int32) {
        var folder: URL?, limits = Limits(), destination: URL?, json = false
        do {
            var i = 0
            func value() throws -> String {
                i += 1
                guard arguments.indices.contains(i) else { throw StudioError(usage) }
                return arguments[i]
            }
            while i < arguments.count {
                switch arguments[i] {
                case "--json" where !json: json = true
                case "--limits":
                    guard let data = try? Data(contentsOf:URL(fileURLWithPath:value())) else { throw StudioError("The limits file could not be read.") }
                    limits = try Limits(data:data)
                case "--out" where destination == nil: destination = URL(fileURLWithPath:try value())
                case let text where !text.hasPrefix("--") && folder == nil: folder = URL(fileURLWithPath:text)
                default: throw StudioError(usage)
                }
                i += 1
            }
            guard let folder else { throw StudioError(usage) }
            _ = try files(in:folder)
            if let destination, (try? FileManager.default.attributesOfItem(atPath:destination.path)) != nil {
                throw StudioError("\(destination.lastPathComponent) already exists. Choose a new folder for the report.")
            }
        } catch { return ("",error.localizedDescription,64) }
        do {
            let report = try run(folder!,limits:limits)
            let data = try report.json(), text = report.text
            if let destination {
                try writeMotionDirectory(to:destination) { staged in
                    try data.write(to:staged.appendingPathComponent("report.json"))
                    try Data((text+"\n").utf8).write(to:staged.appendingPathComponent("report.txt"))
                }
            }
            return (json ? String(decoding:data.dropLast(),as:UTF8.self) : text,nil,report.passed ? 0:1)
        } catch { return ("",error.localizedDescription,1) }
    }
}

extension ClipCheck.Report {
    /// Fixed wording and number format, so that two runs give the same bytes.
    public var text: String {
        func number(_ value: Double) -> String { String(format:"%.1f",locale:Locale(identifier:"en_US_POSIX"),value) }
        func at(_ m: ClipCheck.Measure?,_ unit: String) -> String { m.map { "\(number($0.value))\(unit) \($0.joint) @\($0.frame)" } ?? "none" }
        func count(_ n: Int,_ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        var lines = ["\(count(files,"file")), \(count(rows.count,"take")). \(flagged) flagged, \(failed) could not be read."]
        for row in rows {
            lines.append("")
            lines.append("\(row.findings.isEmpty && row.error == nil ? "ok  " : "FLAG") \(row.title)")
            if let error = row.error { lines.append("     could not be read: \(error)"); continue }
            lines.append("     \(row.frames) frames at 60 Hz · largest joint step \(at(row.jointJumpDegrees,"°")) · root pop \(at(row.rootPopCm," cm"))")
            for foot in row.feet {
                let slide = foot.slideCmPerSecond.map { "slides \(number($0)) cm/s" } ?? "no slide measured"
                lines.append("     \(foot.joint): planted \(number(foot.plantedPercent))%, \(slide)")
            }
            lines.append("     loop gap \(at(row.loopGapCm," cm")) · \(at(row.loopGapDegrees,"°"))\(row.isLoop ? "" : " (not marked as a loop)")")
            for f in row.findings {
                let limit = number(f.limit ?? 0), value = number(f.value ?? 0)
                let what = switch f.check {
                case .jointJump: "joint jump \(value)° (limit \(limit)°)"
                case .footSlide: "planted foot slides \(value) cm/s (limit \(limit) cm/s)"
                case .rootPop: "one-frame root pop \(value) cm (limit \(limit) cm)"
                case .loopGap: "loop gap \(value) cm (limit \(limit) cm)"
                case .loopAngle: "loop gap \(value)° (limit \(limit)°)"
                case .frozenJoint: "frozen joint, moves in most clips on this skeleton"
                }
                lines.append("   > frame \(f.frame) \(f.joint): \(what)")
            }
        }
        if !notes.isEmpty { lines += [""] + notes }
        return lines.joined(separator:"\n")
    }
}
