#if os(macOS)
import CompanionFormat
import Foundation
import Testing
import simd
@testable import StudioKit

/// The committed fixture, relative to this file.
enum Fixture {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let walk = root.appendingPathComponent("iOS/Fixtures/walk.motioncapture")

    static func skeleton(_ bundle: CaptureBundle) throws -> MotionSkeleton {
        try JSONDecoder().decode(MotionSkeleton.self, from: bundle.data(role: "skeleton"))
    }

    /// A copy the test may change.
    static func copy(to folder: URL, name: String = "walk.motioncapture") throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.copyItem(at: walk, to: url)
        return url
    }
}

/// Set WRITE_FIXTURES=1 to write the fixture again after changing its generator.
@Test func committedFixtureMatchesItsGenerator() throws {
    if ProcessInfo.processInfo.environment["WRITE_FIXTURES"] == "1" {
        try? FileManager.default.removeItem(at: Fixture.walk)
        try FileManager.default.createDirectory(at: Fixture.walk.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SyntheticWalk.write(StandInBody.skeleton(), to: Fixture.walk)
    }
    let bundle = try CaptureBundle.open(Fixture.walk)
    #expect(bundle.totalBytes < 2 << 20)
    let skeleton = try Fixture.skeleton(bundle), expected = StandInBody.skeleton()
    #expect(skeleton.names == expected.names && skeleton.parents == expected.parents)
    #expect(zip(skeleton.neutral.joined(), expected.neutral.joined()).allSatisfy { abs($0 - $1) < 1e-6 })
    let raw = try RawTake(data: bundle.data(role: "raw")), walk = try SyntheticWalk.make(expected)
    #expect(raw.frames.count == walk.raw.frames.count && raw.jointCount == 91 && raw.source == .arkit)
    for (a, b) in zip(raw.frames, walk.raw.frames) {
        #expect(a.timestamp == b.timestamp && a.flags == b.flags && a.tracked == b.tracked)
        #expect(zip(a.root.flat, b.root.flat).allSatisfy { abs($0 - $1) < 1e-5 })
        #expect(zip(a.local, b.local).allSatisfy { zip($0.flat, $1.flat).allSatisfy { abs($0 - $1) < 1e-5 } })
    }
}

// MARK: P0-2 · BVH writer and rig file

@Test func fixtureImportsThroughTheStudioImporter() throws {
    let bundle = try CaptureBundle.open(Fixture.walk)
    let (project, clip, rig, rigName) = try CaptureImport.load(bundle)
    #expect(rigName == "arkit-rig.json" && project.inputName == "take.bvh" && project["scale"] == 0.01)
    // Two seconds at 60 Hz: the importer keeps round(duration × 60) + 1 frames.
    let text = String(decoding: try bundle.data(role: "motion"), as: UTF8.self)
    #expect(text.contains("Frames: 120\nFrame Time: 0.016666667\n"))
    #expect(clip.poses.count == Int((Float(119) * Float(0.016666667) * 60).rounded()) + 1 && clip.poses.count == 120)
    #expect(clip.names.count == 90 && clip.names[0] == "hips_joint" && clip.parents[0] == -1)
    #expect(clip.feet.map { clip.names[$0] } == ["left_foot_joint", "right_foot_joint"])

    // Joint world positions after import against the positions the generator laid out.
    let skeleton = try Fixture.skeleton(bundle)
    let walk = try SyntheticWalk.make(skeleton)
    let source = try clip.names.map { try #require(skeleton.names.firstIndex(of: $0)) }
    var worst: Float = 0
    for f in 0..<clip.poses.count {
        let world = clip.poses[f].world(clip.parents).t
        for j in clip.names.indices { worst = max(worst, simd_distance(world[j], walk.positions[f][source[j]])) }
    }
    #expect(worst < 0.001)

    // Facing over the first second is +Z.
    let left = try #require(clip.names.firstIndex(of: "left_upLeg_joint")), right = try #require(clip.names.firstIndex(of: "right_upLeg_joint"))
    var facing = V3.zero
    for f in 0..<60 {
        let world = clip.poses[f].world(clip.parents).t
        facing += simd_normalize(simd_cross(world[left] - world[right], V3(0, 1, 0)))
    }
    facing = simd_normalize(facing)
    #expect(facing.z > 0.99999 && abs(facing.x) < 0.002)
    // The walk travels forward.
    #expect(clip.poses[119].t[0].z - clip.poses[0].t[0].z > 0.5)

    // The shipped rig describes the clip and applies to it.
    let shipped = try JSONDecoder().decode(RetargetRig.self, from: rig)
    #expect(shipped.version == 2 && shipped.names == clip.names && shipped.joints.allSatisfy { $0.rotation == nil })
    let chains = try shipped.resolved()
    #expect(chains["leftLeg"]?.map { clip.names[$0] } == ["left_upLeg_joint", "left_leg_joint", "left_foot_joint"])
    #expect(chains["spine"]?.count == 7 && chains["leftArm"]?.count == 3 && chains["neck"]?.count == 4)
    #expect(shipped.sourceChains == shipped.chains && chains["leftIndex"]?.count == 5 && chains["head"]?.count == 1)
    var bound = project
    bound.preservePlants = false
    try bound.setTarget(rig, filename: rigName)
    let database = try Database(project: bound)
    let report = try #require(database.retarget)
    #expect(report.dropped.isEmpty && report.atRest.isEmpty && abs(report.legScale - 1) < 1e-4 && report.targetJoints == 90)
    // Transferring onto its own rig leaves the motion where it was.
    var moved: Float = 0
    for f in stride(from: 0, to: 120, by: 7) {
        let a = database.clip.poses[f].world(database.clip.parents).t, b = clip.poses[f].world(clip.parents).t
        moved = max(moved, zip(a, b).map { simd_distance($0, $1) }.max() ?? 0)
    }
    #expect(moved < 0.0001)
}

@Test func takeIsTheSameWithTheSpineUnderTheHips() throws {
    // ARKit's hierarchy on a device may hang the spine from the hips. The take must not care.
    let beside = try MotionCapture.build(try SyntheticWalk.make(StandInBody.skeleton()).raw, skeleton: StandInBody.skeleton(),
                                         options: SyntheticWalk.options())
    let under = StandInBody.skeletonWithSpineUnderHips()
    var raw = try SyntheticWalk.make(StandInBody.skeleton()).raw
    let spine = try #require(under.names.firstIndex(of: "spine_1_joint")), hips = try #require(under.names.firstIndex(of: "hips_joint"))
    for f in raw.frames.indices { raw.frames[f].local[spine] = raw.frames[f].local[hips].inverse * raw.frames[f].local[spine] }
    let moved = try MotionCapture.build(raw, skeleton: under, options: SyntheticWalk.options())
    #expect(moved.take.names.count == 90 && Set(moved.take.names) == Set(beside.take.names))
    for f in [0, 31, 77, 119] {
        let a = beside.take.worldPositions(f), b = moved.take.worldPositions(f)
        for (j, name) in moved.take.names.enumerated() {
            #expect(simd_distance(b[j], a[try #require(beside.take.names.firstIndex(of: name))]) < 1e-4)
        }
    }
    var project = Project()
    project.input = moved.bvh
    project.inputName = "take.bvh"
    #expect(try Clip.load(project).poses.count == 120)
}

@Test func capturedClipRetargetsToAnotherRig() throws {
    let bundle = try CaptureBundle.open(Fixture.walk)
    let (project, clip, rig, _) = try CaptureImport.load(bundle)

    // A target with 20% longer legs in the same T-pose takes the clip without further settings.
    var target = try #require(JSONSerialization.jsonObject(with: rig) as? [String: Any])
    var joints = try #require(target["joints"] as? [[String: Any]])
    for j in joints.indices {
        let name = joints[j]["name"] as? String ?? ""
        if name.hasSuffix("_leg_joint") || name.hasSuffix("_foot_joint"), let offset = joints[j]["offset"] as? [Double] {
            joints[j]["offset"] = offset.map { $0 * 1.2 }
        }
    }
    target["joints"] = joints
    var long = project
    try long.setTarget(JSONSerialization.data(withJSONObject: target), filename: "long.rig.json")
    let database = try Database(project: long)
    let report = try #require(database.retarget)
    #expect(report.dropped.isEmpty && abs(report.legScale - 1.2) < 1e-3)
    #expect(Set(["leftLeg", "rightLeg", "leftArm", "rightArm", "spine", "neck", "head"]).isSubset(of: Set(report.mappedChains)))
    #expect(database.clip.poses.count == clip.poses.count)
    #expect(abs(database.clip.poses[119].t[0].z - database.clip.poses[0].t[0].z - 1.2 * (clip.poses[119].t[0].z - clip.poses[0].t[0].z)) < 0.02)

    // The sample target rests with its arms down. A capture rests in a T-pose, so the studio
    // asks for reference rotations instead of twisting the arms.
    var sample = project
    let legs = try Data(contentsOf: Fixture.root.appendingPathComponent("Examples/LongLegs.json"))
    do {
        try sample.setTarget(legs, filename: "LongLegs.json")
        _ = try Database(project: sample)
        Issue.record("A T-pose capture was transferred onto an arms-down rig without reference rotations.")
    } catch {
        #expect(error.localizedDescription.contains("reference rotations"))
    }
}

// MARK: P0-4 · Mac import

@Test func captureImportsIntoAProject() throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = try Fixture.copy(to: folder)

    // Without a project the bundle is checked and nothing is written.
    let dry = try CaptureImport.importCapture(source)
    #expect(dry.project == nil && dry.reference == nil && dry.frames == 120 && dry.joints == 90)
    #expect(dry.mappedChains.contains("leftLeg") && dry.source == "arkit" && dry.performer == "Synthetic walk")
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["walk.motioncapture"])

    let work = folder.appendingPathComponent("Work", isDirectory: true)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    let projectURL = work.appendingPathComponent("Walk.nmotionproject")
    let summary = try CaptureImport.importCapture(source, project: projectURL)
    let manifest = try Data(contentsOf: Fixture.walk.appendingPathComponent("manifest.json"))
    let reference = try #require(summary.reference)
    #expect(reference.kind == "capture" && reference.role == "capture" && reference.path == "captures/walk.motioncapture")
    #expect(reference.sha256 == CaptureBundle.sha256(manifest))
    #expect(summary.captureId == SyntheticWalk.captureId.uuidString && summary.frames == 120)

    // The copy beside the project verifies, and the project's suite block pins it.
    _ = try CaptureBundle.open(work.appendingPathComponent("captures/walk.motioncapture"))
    let saved = try Data(contentsOf: projectURL)
    let object = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
    let suite = try #require(object["suite"] as? [String: Any])
    #expect(suite["format"] as? String == "studio.project" && suite["tool"] as? String == "neural-motion")
    let history = try HistoryTimeline(data: saved, tool: Studio.cli)
    let pinned = try HistoryReference.make(file: work.appendingPathComponent("captures/walk.motioncapture"),
                                           relativeTo: projectURL, kind: "capture", role: "capture")
    #expect(history.enrolled && history.references == [pinned])
    #expect(history.references[0].sha256 == CaptureBundle.sha256(manifest))
    #expect(history.references[0].status(relativeTo: projectURL) == "current")
    let project = try Project.read(history.current)
    let take = try Data(contentsOf: Fixture.walk.appendingPathComponent("take.bvh"))
    #expect(project.inputName == "take.bvh" && project.retarget == nil && project.input == take)
    #expect(try Clip.load(project).poses.count == 120)

    // The same bundle again is refused and the project is left alone.
    #expect(throws: StudioError.self) { try CaptureImport.importCapture(source, project: projectURL) }
    #expect(try Data(contentsOf: projectURL) == saved)

    // A second take joins the same project as a further clip with its own reference.
    let second = try Fixture.copy(to: folder, name: "walk-2.motioncapture")
    #expect(throws: StudioError.self) {
        try CaptureImport.importCapture(second, project: projectURL, appendToExisting: false)
    }
    #expect(try Data(contentsOf: projectURL) == saved)
    #expect(!FileManager.default.fileExists(atPath: work.appendingPathComponent("captures/walk-2.motioncapture").path))
    let added = try CaptureImport.importCapture(second, project: projectURL)
    #expect(added.frames == 240 && added.reference?.role == "capture-2")
    let grown = try HistoryTimeline(data: Data(contentsOf: projectURL), tool: Studio.cli)
    #expect(grown.references.map(\.role) == ["capture", "capture-2"] && grown.undoName == "Link Asset")
    #expect(try Project.read(grown.current).additionalClips?.count == 1)
    try grown.verifyPayloads { _ = try Project.read($0) }
}

@Test func captureMetadataMustMatchTheRecordingBeforeAnImport() throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = try Fixture.copy(to: folder)
    let project = folder.appendingPathComponent("Untouched.nmotionproject")
    let history = folder.appendingPathComponent("history.jsonl")
    let bundle = try CaptureBundle.open(source)
    let url = source.appendingPathComponent("manifest.json")
    var edits = [CaptureManifest]()
    func edit(_ mutate: (inout CaptureManifest) -> Void) {
        var manifest = bundle.manifest
        mutate(&manifest)
        edits.append(manifest)
    }
    edit { $0.studio.frameRate = 30 }
    edit { $0.studio.frameCount -= 1 }
    edit { $0.studio.source = "vision" }
    edit { $0.studio.rawRange = [1] }
    edit { $0.studio.rawRange = [0, 120] }
    edit { $0.studio.markers = [-1] }
    edit { $0.files[1].bytes = Int.max }
    edit { $0.files[1].role = $0.files[0].role }
    for manifest in edits {
        try manifest.encoded().write(to: url)
        #expect(throws: StudioError.self) { try CaptureImport.importCapture(source, project: project) }
        #expect(throws: StudioError.self) { try CaptureImport.report(source, history: history) }
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["walk.motioncapture"])
}

@Test func captureQualityUsesOnlyTheTrimEvenAtAnotherRate() throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let bundle = try CaptureBundle.open(Fixture.walk)
    let skeleton = try Fixture.skeleton(bundle)
    var raw = try RawTake(data: bundle.data(role: "raw"))
    for i in 0..<25 { raw.frames[i].flags.remove(.bodyTracked) }
    for i in 50..<55 { raw.frames[i].flags.remove(.bodyTracked) }
    let shin = try #require(skeleton.names.firstIndex(of: "left_leg_joint"))
    raw.frames[100].local[shin].columns.3 *= SIMD4(2, 2, 2, 1)
    var options = SyntheticWalk.options()
    options.range = 30...90
    options.frameRate = 30
    let url = folder.appendingPathComponent("Trim.motioncapture")
    try MotionCapture.write(raw: raw, rawData: raw.encoded(), skeleton: skeleton, options: options,
                            captureId: UUID(), createdAt: Date(), app: SyntheticWalk.app, device: SyntheticWalk.device, to: url)
    let summary = try CaptureImport.importCapture(url)
    #expect(summary.capturedFrames == 31 && summary.frames == 61)
    let report = try CaptureImport.report(url)
    #expect(report.rawFrames == 61 && report.trackedFrames == 56 && report.longestGapFrames == 5)
    #expect(abs(report.longestGapSeconds - 0.1) < 1e-6 && report.largestBoneLengthVariance < 1e-10)
    let bytes = try CaptureBundle.open(url).data(role: "raw")
    #expect(try RawTake(data: bytes) == raw)
}

@Test func invalidRawTimeAndSkeletonAreRefusedBeforeMeasuring() throws {
    let bundle = try CaptureBundle.open(Fixture.walk)
    let data = try bundle.data(role: "raw")
    var skeleton = try Fixture.skeleton(bundle)
    skeleton.parents.removeLast()
    #expect(throws: CaptureError.self) {
        try RawTake.measure(data, skeleton: skeleton, studio: bundle.manifest.studio)
    }
    var raw = try RawTake(data: data)
    raw.frames[1].timestamp = raw.frames[0].timestamp
    #expect(throws: CaptureError.self) { try RawTake.index(raw.encoded()) }
}

@Test func tamperedCaptureFailsWithAHashError() throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = try Fixture.copy(to: folder)
    let take = source.appendingPathComponent("take.bvh")
    var bytes = try Data(contentsOf: take)
    let digit = try #require(bytes.lastIndex(of: 53))
    bytes[digit] = 54
    try bytes.write(to: take)
    let projectURL = folder.appendingPathComponent("Walk.nmotionproject")
    do {
        _ = try CaptureImport.importCapture(source, project: projectURL)
        Issue.record("A tampered capture was imported.")
    } catch {
        #expect(error.localizedDescription.contains("Hash mismatch for take.bvh"))
    }
    #expect(!FileManager.default.fileExists(atPath: projectURL.path))
    #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("captures/walk.motioncapture").path))
    do {
        _ = try CaptureImport.run(["capture-report", source.path, "--out", folder.appendingPathComponent("h.jsonl").path])
        Issue.record("A tampered capture was measured.")
    } catch {
        #expect(error.localizedDescription.contains("Hash mismatch"))
    }
    #expect(throws: StudioError.self) { try CaptureImport.run(["import-capture", source.path, "--into", projectURL.path]) }
    #expect(throws: StudioError.self) { try CaptureImport.importCapture(try Fixture.copy(to: folder, name: "ok.motioncapture"), project: folder.appendingPathComponent("Walk.json")) }
}

// MARK: P1-2 · Capture report

@Test func captureReportCountsTheGeneratedPlants() throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let history = folder.appendingPathComponent("history.jsonl")
    let report = try CaptureImport.report(Fixture.walk, history: history)
    // The generator counts its own stances: left, right, left, right, left over two seconds.
    let plants = try SyntheticWalk.make(StandInBody.skeleton()).plants
    #expect(plants == 5)
    #expect(report.contactCount == plants && report.contacts == [3, 2])
    #expect(report.rawFrames == 120 && report.trackedFrames == 120 && report.trackedRatio == 1)
    #expect(report.longestGapFrames == 0 && report.longestGapSeconds == 0)
    // The fixture's bones never change length. Float32 matrices leave a tiny residue.
    #expect(report.boneLengthVariance.count == 40 && report.largestBoneLengthVariance < 1e-10)
    #expect(report.boneLengthVariance["left_leg_joint"] != nil && report.boneLengthVariance["root"] == nil)

    let records = try StudioBench.read(Data(contentsOf: history))
    #expect(records.count == 5 && records.allSatisfy { $0.gate == "capture-quality" && $0.tool == "neural-motion" })
    #expect(Set(records.map(\.runID)).count == 1)
    let contacts = try #require(records.first { $0.metric == "capture.contacts" })
    #expect(contacts.value == 5 && contacts.better == "exact")
    let motion = try CaptureBundle.open(Fixture.walk).manifest.file(role: "motion")
    #expect(contacts.hash == motion?.sha256)
    #expect(records.first { $0.metric == "capture.tracked_ratio" }?.value == 1)

    // A gap in tracking and a stretching bone show up in the numbers.
    let bundle = try CaptureBundle.open(Fixture.walk)
    let skeleton = try Fixture.skeleton(bundle)
    var raw = try RawTake(data: bundle.data(role: "raw"))
    for f in 50..<65 { raw.frames[f].flags.remove(.bodyTracked) }
    let shin = try #require(skeleton.names.firstIndex(of: "left_leg_joint"))
    for f in 0..<50 { raw.frames[f].local[shin].columns.3 *= SIMD4(1.1, 1.1, 1.1, 1) }
    let gapped = folder.appendingPathComponent("gap.motioncapture")
    try MotionCapture.write(raw: raw, rawData: raw.encoded(), skeleton: skeleton, options: SyntheticWalk.options(),
                            captureId: UUID(), createdAt: Date(), app: SyntheticWalk.app, device: SyntheticWalk.device, to: gapped)
    let text = try CaptureImport.run(["capture-report", gapped.path, "--out", history.path])
    let second = try JSONDecoder().decode(CaptureImport.Report.self, from: Data(text.utf8))
    #expect(second.longestGapFrames == 15 && abs(second.longestGapSeconds - 16.0 / 60) < 1e-6)
    #expect(second.trackedFrames == 105 && abs(second.trackedRatio - 0.875) < 1e-9)
    #expect(second.boneLengthVariance.max { $0.value < $1.value }?.key == "left_leg_joint")
    #expect(second.largestBoneLengthVariance > 1e-4)
    #expect(try StudioBench.read(Data(contentsOf: history)).count == 10)
}
#endif
