import CompanionFormat
import Foundation
import simd

/// Writes the prepared motion of a project as one animation file per take.
public enum ClipExport {
    public enum Format: String, Codable, Sendable, CaseIterable { case glb, bvh }

    struct Take {
        let name: String
        let clip: Clip
        let source: Int
    }

    public struct Written: Codable, Equatable, Sendable {
        public let file, take, sha256: String
        public let frames, joints: Int
        /// Joints below the root whose translation is animated.
        public let movingJoints: [String]
        public let renamedJoints: [Rename]
        public let commercialUse: String
    }

    public struct Rename: Codable, Equatable, Sendable { public let from, to: String }

    private struct Origin: Encodable {
        struct Source: Encodable { let name: String; let sha256: String?; let commercialUse: String; let motion: String? }
        let format = "nmotion.origin", version = 1
        let file, sha256, take, tool, toolVersion, commercialUse: String
        let motion: String?
        let frames: Int, framesPerSecond = 60
        let sources: [Source]
        let renamedJoints: [Rename]
    }

    // MARK: Takes

    /// After trim, mirror, cleanup and retargeting. A selected tag gives one take per tagged interval.
    static func takes(_ project: Project, derived: URL? = nil) throws -> [Take] {
        let clip = try Database.prepare(project,derived:derived).clip
        let spans = (clip.spans).filter { $0.count > 0 }
        guard spans.count == clip.segments.count else { throw StudioError("The clip list does not match the source files.") }
        let included: IndexSet? = try project.matchTag.map { tag in
            let name = try Annotation.searchName(tag)
            var rows = IndexSet()
            for mark in project.marks where mark.valid && Annotation.key(mark.tag) == name { rows.insert(integersIn:mark.first...mark.last) }
            return rows
        }
        let ids = project.clipInputs.map(\.id)
        var result = [Take](), start = 0
        for (span,end) in zip(spans,clip.segments) {
            defer { start = end }
            let ranges = included.map { Array($0.intersection(IndexSet(integersIn:start..<end)).rangeView) } ?? [start..<end]
            let file = (span.name as NSString)
            let name = ["bvh","glb","gltf"].contains(file.pathExtension.lowercased()) ? file.deletingPathExtension : span.name
            for range in ranges {
                guard range.count >= 2 else { throw StudioError("Keep 2 or more frames in each tagged interval.") }
                let part = try Clip(names:clip.names,parents:clip.parents,poses:Array(clip.poses[range])).assigningFeet(clip.feet)
                result.append(Take(name:name,clip:part,source:ids.firstIndex(of:span.id) ?? 0))
            }
        }
        guard !result.isEmpty else { throw StudioError("No ordinary motion has this tag. Edit the ranges in Clips or choose All motion.") }
        return result
    }

    /// Names that a file system can hold, unique without regard to case.
    static func fileNames(_ names: [String]) -> [String] {
        var used = Set<String>()
        return names.map { name in
            var clean = String(name.unicodeScalars.map { scalar -> Character in
                "/:\\?*\"<>|".unicodeScalars.contains(scalar) || scalar.properties.generalCategory == .control ? "_" : Character(scalar)
            }).trimmingCharacters(in:.whitespacesAndNewlines)
            while clean.hasPrefix(".") { clean.removeFirst() }
            while clean.utf8.count > 200 { clean.removeLast() }
            while clean.hasSuffix(".") || clean.hasSuffix(" ") { clean.removeLast() }
            if clean.isEmpty { clean = "Take" }
            var unique = clean, copy = 1
            while !used.insert(unique.precomposedStringWithCanonicalMapping.lowercased()).inserted { copy += 1; unique = "\(clean) \(copy)" }
            return unique
        }
    }

    // MARK: Files

    static func glb(_ take: Take, rest rotations: [String:Q]) throws -> Data {
        let clip = take.clip, first = clip.poses[0]
        let q = clip.names.enumerated().map { $0.offset == 0 ? identityQ : rotations[$0.element] ?? identityQ }
        var t = first.t
        t[0] = V3(0,first.t[0].y,0)
        // Neighbouring keys on one hemisphere, so that a component-wise blend also turns the short way.
        var poses = clip.poses
        for f in poses.indices.dropFirst() {
            for j in poses[f].q.indices where simd_dot(poses[f].q[j].vector,poses[f-1].q[j].vector) < 0 {
                poses[f].q[j] = Q(vector:-poses[f].q[j].vector)
            }
        }
        return try GLTF.encode(names:clip.names,parents:clip.parents,rest:Pose(t:t,q:q),poses:poses,take:take.name)
    }

    /// BVH in centimetres. Joints are written depth first, as the format requires. The root offset is
    /// zero. A joint whose translation changes gets a position channel that holds the whole translation.
    static func bvh(_ clip: Clip) throws -> (data: Data, renamed: [Rename]) {
        var used = Set<String>(), renamed = [Rename]()
        let names = clip.names.map { name in
            let words = name.split { $0.isWhitespace || $0 == "{" || $0 == "}" || $0.unicodeScalars.contains { $0.properties.generalCategory == .control } }
            // Keep one mark per removed run, including at the ends, so distinct names stay readable.
            let clean = words.isEmpty ? "Joint" : words.joined(separator:"_")
            var unique = clean, copy = 1
            while !used.insert(unique).inserted { copy += 1; unique = "\(clean)_\(copy)" }
            if unique != name { renamed.append(Rename(from:name,to:unique)) }
            return unique
        }
        let first = clip.poses[0], moving = moved(clip)
        var children = [[Int]](repeating:[],count:names.count)
        for (j,p) in clip.parents.enumerated() where p >= 0 { children[p].append(j) }
        var out = [UInt8](), order = [Int]()
        func text(_ s: String) { out.append(contentsOf:Array(s.utf8)) }
        func numbers(_ v: V3) { for x in [v.x,v.y,v.z] { out.append(32); MotionTake.append(Double(x)*100,decimals:6,to:&out) } }
        func joint(_ j: Int,_ depth: Int) {
            order.append(j)
            let pad = String(repeating:"\t",count:depth), position = j == 0 || moving.contains(j)
            text("\(pad)\(j == 0 ? "ROOT" : "JOINT") \(names[j])\n\(pad){\n\(pad)\tOFFSET")
            numbers(j == 0 ? .zero : first.t[j])
            text("\n\(pad)\tCHANNELS \(position ? "6 Xposition Yposition Zposition" : "3") Zrotation Xrotation Yrotation\n")
            if children[j].isEmpty { text("\(pad)\tEnd Site\n\(pad)\t{\n\(pad)\t\tOFFSET 0 0 0\n\(pad)\t}\n") }
            for child in children[j] { joint(child,depth+1) }
            text("\(pad)}\n")
        }
        text("HIERARCHY\n")
        joint(0,0)
        guard order.count == names.count else { throw StudioError("Invalid rig for BVH output.") }
        text("MOTION\nFrames: \(clip.poses.count)\nFrame Time: 0.016666666667\n")
        for (f,pose) in clip.poses.enumerated() {
            if f.isMultiple(of:64) { try Task.checkCancellation() }
            for j in order {
                if j == 0 || moving.contains(j) { numbers(pose.t[j]) }
                let angles = MotionTake.eulerZXY(pose.q[j])
                for angle in [angles.z,angles.x,angles.y] { out.append(32); MotionTake.append(Double(angle)*180 / .pi,decimals:6,to:&out) }
            }
            out.append(10)
        }
        return (Data(out),renamed)
    }

    private static func moved(_ clip: Clip) -> [Int] {
        let first = clip.poses[0].t
        return clip.names.indices.dropFirst().filter { j in clip.poses.contains { $0.t[j] != first[j] } }
    }

    /// Writes a new folder. The caller publishes it or passes a path that does not exist.
    @discardableResult
    public static func write(_ project: Project, format: Format, to directory: URL, source: URL? = nil) throws -> [Written] {
        let takes = try takes(project,derived:source.flatMap(DerivedStore.sidecar))
        let names = fileNames(takes.map(\.name))
        var rest = [String:Q]()
        if let binding = project.retarget {
            for joint in try binding.decode().joints { if let q = joint.rotation { rest[joint.name] = Q(vector:q) } }
        } else if let known = try? Clip.restRotations(project) { rest = known.mapValues { Q(vector:$0) } }

        var sources = project.clipInputs.map { input in
            Origin.Source(name:(input.name as NSString).lastPathComponent,sha256:RetargetBinding.hash(input.bytes),
                          commercialUse:(input.origin?.commercialUse ?? .unknown).rawValue,motion:input.origin?.motion?.rawValue)
        }
        if sources.isEmpty {
            // Generated by this program and covered by its license.
            sources = [Origin.Source(name:Studio.sample,sha256:nil,commercialUse:"yes",motion:"scripted")]
        }
        let rig = project.retarget.map { Origin.Source(name:$0.filename,sha256:$0.sha256,commercialUse:"unknown",motion:nil) }
        var written = [Written]()
        try writeMotionDirectory(to:directory) { staged in
            for (take,name) in zip(takes,names) {
                try Task.checkCancellation()
                let (data,renamed) = format == .glb ? (try glb(take,rest:rest),[]) : try bvh(take.clip)
                let file = name + "." + format.rawValue, used = [sources[take.source]] + (rig.map { [$0] } ?? [])
                let uses = used.map(\.commercialUse)
                // Yes only when every source says yes.
                let use = uses.contains("no") ? "no" : uses.allSatisfy { $0 == "yes" } ? "yes" : "unknown"
                let origin = Origin(file:file,sha256:RetargetBinding.hash(data),take:take.name,tool:Studio.name,toolVersion:Studio.version,
                                    commercialUse:use,motion:sources[take.source].motion,frames:take.clip.poses.count,sources:used,renamedJoints:renamed)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
                try data.write(to:staged.appendingPathComponent(file))
                try (encoder.encode(origin)+Data("\n".utf8)).write(to:staged.appendingPathComponent(name+".origin.json"))
                written.append(Written(file:file,take:take.name,sha256:origin.sha256,frames:take.clip.poses.count,joints:take.clip.names.count,
                                       movingJoints:moved(take.clip).map { take.clip.names[$0] },renamedJoints:renamed,commercialUse:use))
            }
        }
        return written
    }

    // MARK: Command

    public static let usage = "clips-out project --format glb|bvh --out new-directory [--json]"

    /// Exit 0 when every take was written, 1 when the export failed, 64 for wrong usage.
    public static func command(_ arguments: [String]) -> (output: String, error: String?, code: Int32) {
        var source: URL?, destination: URL?, format: Format?, json = false, i = 0
        while i < arguments.count {
            let next = arguments.indices.contains(i+1) ? arguments[i+1] : nil
            switch arguments[i] {
            case "--json" where !json: json = true
            case "--format" where format == nil && next.flatMap(Format.init) != nil: format = Format(rawValue:next!); i += 1
            case "--out" where destination == nil && next != nil: destination = URL(fileURLWithPath:next!); i += 1
            case let text where !text.hasPrefix("--") && source == nil: source = URL(fileURLWithPath:text)
            default: return ("",usage,64)
            }
            i += 1
        }
        guard let source, let destination, let format else { return ("",usage,64) }
        do {
            // Refuse an existing folder before any work.
            guard (try? FileManager.default.attributesOfItem(atPath:destination.path)) == nil else {
                throw StudioError("\(destination.lastPathComponent) already exists. Choose a new folder. Nothing was replaced.")
            }
            try Engine.checkExportDestination(destination,project:source)
            let project = try Project.read(Data(contentsOf:source))
            let written = try write(project,format:format,to:destination,source:source)
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
                return (String(decoding:try encoder.encode(written),as:UTF8.self),nil,0)
            }
            var lines = written.map { "\($0.file): \($0.frames) frames, \($0.joints) joints, commercial use \($0.commercialUse)" }
            let renames = written.flatMap(\.renamedJoints).count
            if renames > 0 { lines.append("Some joint names changed for BVH. The origin files list them.") }
            lines.append("Facial weights are not written.")
            return (lines.joined(separator:"\n"),nil,0)
        } catch { return ("",error.localizedDescription,1) }
    }
}
