import CompanionFormat
import Foundation
import simd

/// Imports `.motioncapture` bundles from the iPhone companion and measures their quality.
public enum CaptureImport {
    public static let usage = """
        import-capture take.motioncapture [--project scene.nmotionproject]
        capture-report take.motioncapture [--out history.jsonl]
    """
    public static let bundleExtension = CaptureFormat.motionExtension
    public static let referenceKind = "capture"

    public struct Reference: Codable, Equatable, Sendable {
        public let kind: String
        public let role: String
        public let path: String
        public let sha256: String
    }

    public struct Summary: Codable, Equatable, Sendable {
        public let captureId: String
        public let source: String
        public let performer: String
        public let joints: Int
        /// Frames in `take.bvh` and after the importer's 60 Hz resampling.
        public let capturedFrames: Int
        public let frames: Int
        public let rig: String
        /// Chains the shipped rig maps when the clip is transferred onto it.
        public let mappedChains: [String]
        public let project: String?
        public let reference: Reference?
    }

    public struct Report: Codable, Equatable, Sendable {
        public let captureId: String
        public let source: String
        public let rawFrames: Int
        public let trackedFrames: Int
        public let trackedRatio: Double
        public let longestGapFrames: Int
        public let longestGapSeconds: Double
        /// Planted intervals found by the studio's contact detector, left then right.
        public let contacts: [Int]
        public let contactCount: Int
        /// Variance of each bone's captured length in square metres, by joint name.
        public let boneLengthVariance: [String:Double]
        public let largestBoneLengthVariance: Double
        public let meanBoneLengthVariance: Double
        public let records: String?
    }

    public static func run(_ arguments: [String]) throws -> String {
        guard arguments.count >= 2, arguments.count == 2 || arguments.count == 4 else { throw StudioError(usage) }
        let bundle = URL(fileURLWithPath:arguments[1])
        let option = arguments.count == 4 ? URL(fileURLWithPath:arguments[3]) : nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted,.withoutEscapingSlashes]
        switch (arguments[0],arguments.count == 4 ? arguments[2] : nil) {
        case ("import-capture",nil), ("import-capture","--project"):
            return String(decoding:try encoder.encode(importCapture(bundle,project:option)),as:UTF8.self)
        case ("capture-report",nil), ("capture-report","--out"):
            let history = option ?? URL(fileURLWithPath:".bench/history.jsonl")
            return String(decoding:try encoder.encode(report(bundle,history:history)),as:UTF8.self)
        default: throw StudioError(usage)
        }
    }

    /// The clip and rig of a verified bundle as a project, checked through the normal BVH import.
    static func load(_ bundle: CaptureBundle) throws -> (project: Project, clip: Clip, rig: Data, rigName: String) {
        guard let motion = bundle.manifest.file(role:"motion"), let rigFile = bundle.manifest.file(role:"rig") else {
            throw StudioError("The capture has no motion or rig file.")
        }
        let rig = try bundle.data(role:"rig")
        var project = Project()
        project.name = bundle.url.deletingPathExtension().lastPathComponent
        let motionData = try bundle.data(role:"motion")
        project.input = motionData
        project.inputName = motion.path
        let studio = bundle.manifest.studio
        let clip = try Clip.captureBVH(motionData, scale: Float(project["scale"]),
                                       frameCount: studio.frameCount, frameRate: studio.frameRate)
        guard clip.names.count == bundle.manifest.studio.jointCount else {
            throw StudioError("The BVH has \(clip.names.count) joints. The manifest says \(bundle.manifest.studio.jointCount).")
        }
        let shipped: RetargetRig
        do { shipped = try JSONDecoder().decode(RetargetRig.self,from:rig) } catch {
            throw StudioError("\(rigFile.path) is not a rig file.")
        }
        _ = try shipped.resolved()
        guard shipped.names == clip.names, shipped.parents == clip.parents,
              zip(shipped.joints.dropFirst(),clip.poses[0].t.dropFirst()).allSatisfy({ simd_distance($0.offset,$1) <= 1e-4 }) else {
            throw StudioError("\(rigFile.path) does not describe the skeleton of \(motion.path).")
        }
        return (project,clip,rig,rigFile.path)
    }

    private static func rawMeasurements(_ bundle: CaptureBundle, includeVariance: Bool) throws -> RawTake.Measurements {
        do {
            let skeleton = try JSONDecoder().decode(MotionSkeleton.self, from: bundle.data(role: "skeleton"))
            return try RawTake.measure(bundle.data(role: "raw"), skeleton: skeleton,
                                       studio: bundle.manifest.studio, includeVariance: includeVariance)
        } catch {
            throw StudioError(error.localizedDescription)
        }
    }

    /// Verifies a bundle and imports it. Without `project` nothing is written.
    ///
    /// A new project file gets the clip as its source. An existing project gets it as a further
    /// clip, which must be on the same skeleton. The bundle is copied to `captures/` beside the
    /// project and pinned in the project's history as a reference of kind `capture`.
    public static func importCapture(_ url: URL, project destination: URL? = nil,
                                     appendToExisting: Bool = true) throws -> Summary {
        let bundle: CaptureBundle
        do { bundle = try CaptureBundle.open(url) } catch { throw StudioError(error.localizedDescription) }
        let (fresh,clip,rig,rigName) = try load(bundle)
        _ = try rawMeasurements(bundle, includeVariance: false)
        // The shipped rig must apply to its own clip: this runs the transfer once without saving it.
        var probe = fresh
        try probe.setTarget(rig,filename:rigName)
        let mapped = try Database(project:probe).retarget?.mappedChains ?? []
        let studio = bundle.manifest.studio
        func summary(_ frames: Int,_ project: URL?,_ reference: HistoryReference?) -> Summary {
            Summary(captureId:bundle.manifest.captureId,source:studio.source,performer:studio.performer,
                    joints:clip.names.count,capturedFrames:studio.frameCount,frames:frames,rig:rigName,
                    mappedChains:mapped,project:project?.path,
                    reference:reference.map { Reference(kind:$0.kind,role:$0.role,path:$0.path,sha256:$0.sha256) })
        }
        guard let destination else { return summary(clip.poses.count,nil,nil) }

        let target = destination.absoluteURL.standardizedFileURL
        guard target.pathExtension == Studio.projectExtension else {
            throw StudioError("Choose a .\(Studio.projectExtension) project file.")
        }
        let fm = FileManager.default
        let exists = fm.fileExists(atPath:target.path)
        var history: HistoryTimeline
        var project = fresh
        var original: Data?
        if exists {
            guard appendToExisting else {
                throw StudioError(String(localized: "Choose a new project name. The existing project has been left unchanged."))
            }
            let bytes = try HistoryTimeline.file(target)
            history = try HistoryTimeline(data:bytes,tool:Studio.cli)
            guard history.warnings.isEmpty else { throw StudioError("Verify the project's history before importing into it.") }
            project = try Project.read(history.current)
            guard project.input != nil else { throw StudioError("Import into a new project, or one that already holds imported clips.") }
            guard project.retarget == nil else {
                throw StudioError("Remove the project's target rig before adding a clip, then apply it again.")
            }
            let input = ClipInput(name:fresh.inputName ?? MotionCapture.takeName,bytes:fresh.input ?? Data())
            project = try project.editingClips(.append([input]))
            original = bytes
        } else {
            history = try HistoryTimeline(data:project.encoded(),tool:Studio.cli)
        }
        let frames = try Clip.load(project).poses.count

        let folder = target.deletingLastPathComponent().appendingPathComponent("captures",isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        let copy = folder.appendingPathComponent(url.lastPathComponent)
        guard !fm.fileExists(atPath:copy.path) else {
            throw StudioError("captures/\(url.lastPathComponent) already exists beside the project.")
        }
        var role = referenceKind, index = 1
        while history.references.contains(where:{ $0.role == role }) {
            index += 1
            role = "\(referenceKind)-\(index)"
        }
        do { try bundle.copy(to:copy) } catch { throw StudioError(error.localizedDescription) }
        do {
            history.enable()
            if exists { try history.record(project.encoded(),op:"Import Capture",params:["captureId":bundle.manifest.captureId]) }
            let reference = try HistoryReference.make(file:copy,relativeTo:target,kind:referenceKind,role:role)
            try history.link(reference)
            let bytes = try history.encoded()
            _ = try Project.read(HistoryTimeline(data:bytes,tool:Studio.cli).current)
            if let original {
                guard try HistoryTimeline.file(target) == original else { throw StudioError("The project changed during the import.") }
                try bytes.write(to:target,options:.atomic)
            } else {
                try bytes.write(to:target,options:.withoutOverwriting)
            }
            return summary(frames,target,reference)
        } catch {
            try? fm.removeItem(at:copy)
            throw error
        }
    }

    /// Measures a capture: tracking coverage from `raw.bin`, planted intervals from the studio's
    /// contact detector on `take.bvh`, and how much each bone's captured length varies.
    /// With `history` the summary values are appended as `studio.bench` records.
    public static func report(_ url: URL, history: URL? = nil) throws -> Report {
        let bundle: CaptureBundle
        do { bundle = try CaptureBundle.open(url) } catch { throw StudioError(error.localizedDescription) }
        let (project,clip,_,_) = try load(bundle)
        let raw = try rawMeasurements(bundle, includeVariance: true)
        let tracked = raw.tracked
        var gap = 0, gapSeconds = 0.0, start: Int?
        for f in 0...tracked.count {
            if f < tracked.count, !tracked[f] {
                if start == nil { start = f }
                continue
            }
            if let first = start {
                if f-first > gap { gap = f-first }
                // A gap lasts from the last tracked frame before it to the first one after it.
                let before = raw.timestamps[max(0,first-1)]
                let after = raw.timestamps[min(tracked.count-1,f)]
                gapSeconds = max(gapSeconds,after-before)
            }
            start = nil
        }

        let world = clip.poses.map { $0.world(clip.parents) }
        let mask = Database.contactMask(clip,world,Float(project["contact"]),[],steady:project.steadyFeet)
        let contacts = mask.map { side in side.indices.filter { side[$0] > 0 && ($0 == 0 || side[$0-1] == 0) }.count }

        let variance = raw.variance
        let values = variance.values.sorted()
        let largest = values.max() ?? 0, mean = values.isEmpty ? 0 : values.reduce(0,+)/Double(values.count)
        let ratio = Double(tracked.filter { $0 }.count)/Double(tracked.count)

        var written: String?
        if let history {
            let hash = bundle.manifest.file(role:"motion")?.sha256
            let metrics = [
                BenchMetric("capture.tracked_ratio",ratio,"ratio",better:"higher"),
                BenchMetric("capture.longest_gap",gapSeconds,"s"),
                BenchMetric("capture.contacts",Double(contacts.reduce(0,+)),"count",better:"exact",hash:hash),
                BenchMetric("capture.bone_length_variance_max",largest,"m2"),
                BenchMetric("capture.bone_length_variance_mean",mean,"m2")
            ]
            _ = try StudioBench.append(gate:"capture-quality",item:"capture-report",to:history) { (metrics,0) }
            written = history.path
        }
        return Report(captureId:bundle.manifest.captureId,source:bundle.manifest.studio.source,rawFrames:tracked.count,
                      trackedFrames:tracked.filter { $0 }.count,trackedRatio:ratio,longestGapFrames:gap,
                      longestGapSeconds:gapSeconds,contacts:contacts,contactCount:contacts.reduce(0,+),
                      boneLengthVariance:variance,largestBoneLengthVariance:largest,meanBoneLengthVariance:mean,
                      records:written)
    }
}
