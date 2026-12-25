import CompanionFormat
import CompanionLink
import Foundation
import Network
import Synchronization
import Testing
import simd
@testable import MotionCaptureCore

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let walk = root.appendingPathComponent("iOS/Fixtures/walk.motioncapture")
private let app = CaptureManifest.App(name: "Motion Capture", version: "0.1.0", build: "1")
private let device = CaptureManifest.Device(model: "Test", systemVersion: "27.0", capabilities: ["replay"])

private func scratch() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("motion-core-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Collects the pipeline's status updates.
private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var list = [CapturePipeline.Status]()
    func add(_ status: CapturePipeline.Status) { lock.lock(); list.append(status); lock.unlock() }
    var all: [CapturePipeline.Status] { lock.lock(); defer { lock.unlock() }; return list }
    var last: CapturePipeline.Status? { all.last }
}

private func fixture() throws -> (raw: RawTake, skeleton: MotionSkeleton) {
    let bundle = try CaptureBundle.open(walk)
    return (try RawTake(data: bundle.data(role: "raw")), try JSONDecoder().decode(MotionSkeleton.self, from: bundle.data(role: "skeleton")))
}

// MARK: P0-1 · Replay source

@Test func replayPlaysTheFixtureIntoATake() throws {
    let folder = try scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = try ReplaySource(bundle: walk, loop: true, clock: false)
    #expect(source.kind == .arkit && source.frameCount == 120 && abs(source.interval - 1.0 / 60) < 1e-9)
    let seen = Seen()
    let pipeline = CapturePipeline(source: source) { seen.add($0) }
    try pipeline.start()
    for _ in 0..<40 { source.step() }
    var status = try #require(seen.last)
    #expect(status.source == .arkit && status.bodyTracked && status.wholeBody && !status.switched && status.message == nil)
    #expect(status.overlay.count == 91 && status.parents.count == 91 && !status.recording && status.frames == 0)
    #expect(pipeline.finish() == nil)

    pipeline.record()
    for step in 0..<150 {
        if step == 20 { pipeline.mark() }
        source.step()
    }
    status = try #require(seen.last)
    #expect(status.recording && status.frames == 150 && status.markers == 1 && abs(status.seconds - 149.0 / 60) < 1e-6)
    let recording = try #require(pipeline.finish())
    #expect(seen.last?.recording == false)
    // The replay ran past the end of the fixture and started again, with a clock that kept rising.
    #expect(recording.raw.frames.count == 150 && abs(recording.captureRate - 60) < 1e-6 && recording.skeleton?.names.count == 91)
    #expect(zip(recording.raw.frames, recording.raw.frames.dropFirst()).allSatisfy { $0.timestamp < $1.timestamp })
    #expect(recording.raw.frames.filter { $0.flags.contains(.marker) }.count == 1 && recording.raw.frames[20].flags.contains(.marker))

    let store = TakeStore(folder: folder.appendingPathComponent("captures"), protect: false)
    #expect(store.entries().isEmpty && store.bytes() == 0)
    let saved = try store.save(recording, options: .init(performer: "Replay, walk 1"), app: app, device: device,
                               now: Date(timeIntervalSince1970: 1_797_000_100))
    #expect(saved.count == 1 && store.entries().map(\.id) == saved.map(\.id) && store.entries().first?.manifest == saved[0].manifest)
    let entry = saved[0]
    #expect(entry.id.hasPrefix("take-20261211-") && entry.id.hasSuffix(".motioncapture") && !entry.hasVideo)
    #expect(entry.manifest.studio.frameCount == 150 && entry.manifest.studio.markers == [20] && entry.manifest.studio.part == nil)
    #expect(abs(entry.seconds - 149.0 / 60) < 1e-9 && store.bytes() == entry.bytes && entry.bytes > 100_000)
    _ = try CaptureBundle.open(entry.url)

    // Review: trim, filter and label, written again from the same raw frames.
    let loaded = try store.load(entry)
    #expect(loaded.raw == recording.raw && loaded.skeleton == recording.skeleton)
    let raw = try Data(contentsOf: entry.url.appendingPathComponent("raw.bin"))
    let edited = try store.rewrite(entry, options: .init(filter: FilterSettings(enabled: true), performer: "Replay, walk 2",
                                                         action: "walk", range: 30...119))
    #expect(edited.url == entry.url && edited.manifest.captureId == entry.manifest.captureId && edited.manifest.createdAt == entry.manifest.createdAt)
    #expect(edited.manifest.studio.frameCount == 90 && edited.manifest.studio.rawRange == [30, 119] && edited.manifest.studio.filter.enabled)
    #expect(edited.manifest.studio.performer == "Replay, walk 2" && edited.manifest.studio.action == "walk" && edited.manifest.studio.markers == nil)
    #expect(try Data(contentsOf: entry.url.appendingPathComponent("raw.bin")) == raw)
    _ = try CaptureBundle.open(entry.url)
    #expect(store.entries().count == 1)
    #expect(try FileManager.default.contentsOfDirectory(atPath: store.folder.path) == [entry.id])

    try store.delete(edited)
    #expect(store.entries().isEmpty)
    _ = try store.save(recording, options: .init(), app: app, device: device)
    try store.deleteAll()
    #expect(try FileManager.default.contentsOfDirectory(atPath: store.folder.path).isEmpty)
    pipeline.stop()
    #expect(!source.step())
}

@Test func libraryDeletionPreservesFilesOutsideTheVisibleTakes() throws {
    let fm = FileManager.default, root = try scratch()
    defer { try? fm.removeItem(at: root) }
    let store = TakeStore(folder: root.appendingPathComponent("captures"), protect: false)
    let take = try pendingFixture()
    let saved = try #require(store.save(take.recording, options: take.options, app: app, device: device).first)
    let other = root.appendingPathComponent("other.motioncapture")
    try fm.copyItem(at: walk, to: other)
    try fm.createSymbolicLink(at: store.folder.appendingPathComponent("link.motioncapture"), withDestinationURL: other)
    try fm.copyItem(at: walk, to: store.folder.appendingPathComponent(".editing.motioncapture"))
    let kept = ["notes.txt", "broken.motioncapture/raw.bin", ".saving.partial/movie.mov"]
    let bytes = Data("keep me".utf8)
    for path in kept {
        let file = store.folder.appendingPathComponent(path)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file)
    }
    #expect(store.entries().map(\.id) == [saved.id])
    try store.deleteAll()
    #expect(!fm.fileExists(atPath: saved.url.path))
    for path in kept { #expect((try? Data(contentsOf: store.folder.appendingPathComponent(path))) == bytes) }
    #expect(fm.fileExists(atPath: store.folder.appendingPathComponent("link.motioncapture").path))
    #expect(fm.fileExists(atPath: store.folder.appendingPathComponent(".editing.motioncapture").path))
    _ = try CaptureBundle.open(other)
}

@Test func libraryDoesNotShareOrEraseUnlistedFilesOrChangedPayloads() throws {
    let fm = FileManager.default, root = try scratch()
    defer { try? fm.removeItem(at: root) }
    let store = TakeStore(folder: root.appendingPathComponent("captures"), protect: false)
    let take = try pendingFixture()
    let a = try #require(store.save(take.recording, options: take.options, app: app, device: device).first)
    let b = try #require(store.save(take.recording, options: take.options, app: app, device: device).first)
    let note = b.url.appendingPathComponent("notes.txt")
    let bytes = Data("private".utf8)
    try bytes.write(to: note)
    _ = try store.load(b)
    #expect(throws: CaptureError.self) { try store.open(b) }
    #expect(throws: CaptureError.self) { try store.rewrite(b, options: .init(action: "walk")) }
    #expect(throws: CaptureError.self) { try store.delete([a, b]) }
    #expect(try Data(contentsOf: note) == bytes)
    try fm.removeItem(at: note)
    let raw = b.url.appendingPathComponent("raw.bin")
    var changed = try Data(contentsOf: raw)
    changed[changed.count - 1] ^= 1
    try changed.write(to: raw)
    #expect(throws: CaptureError.self) { try store.delete([a, b]) }
    #expect(throws: CaptureError.self) { try store.delete(b) }
    #expect(try Data(contentsOf: raw) == changed)
    _ = try store.open(a)
}

@Test func libraryRejectsStaleReviewsAndReusedFilenames() throws {
    let fm = FileManager.default, root = try scratch()
    defer { try? fm.removeItem(at: root) }
    let store = TakeStore(folder: root.appendingPathComponent("captures"), protect: false)
    let take = try pendingFixture()
    let original = try #require(store.save(take.recording, options: .init(performer: "A"), app: app, device: device).first)
    let updated = try store.rewrite(original, options: .init(performer: "B"))
    #expect(original.bytes == updated.bytes && original.manifest.captureId == updated.manifest.captureId)
    #expect(throws: CaptureError.self) { try store.load(original) }
    #expect(throws: CaptureError.self) { try LinkFiles.list(original, in: store) }
    let currentList = try LinkFiles.list(updated, in: store)
    #expect(currentList.captureId == updated.manifest.captureId)
    #expect(try currentList.files.first?.sha256 == CaptureBundle.sha256(store.open(updated).manifestData))
    #expect(throws: CaptureError.self) { try store.rewrite(original, options: .init(performer: "C")) }
    #expect(try CaptureBundle.open(updated.url).manifest.studio.performer == "B")
    try fm.moveItem(at: updated.url, to: root.appendingPathComponent("archived.motioncapture"))
    try fm.copyItem(at: walk, to: updated.url)
    let replacement = try CaptureBundle.open(updated.url)
    #expect(throws: CaptureError.self) { try store.delete(updated) }
    #expect(try CaptureBundle.open(updated.url).manifestData == replacement.manifestData)
    let current = try #require(store.entries().first)
    let foreign = TakeStore(folder: root, protect: false)
    #expect(throws: CaptureError.self) { try foreign.delete(current) }
    try store.delete(current)
    #expect(store.entries().isEmpty)
}

@Test func libraryDeletionChecksTheConfirmedSnapshotBeforeRemovingAnyTake() throws {
    let fm = FileManager.default, root = try scratch()
    defer { try? fm.removeItem(at: root) }
    let store = TakeStore(folder: root.appendingPathComponent("captures"), protect: false)
    let take = try pendingFixture()
    func save(_ name: String) throws -> TakeStore.Entry {
        try #require(store.save(take.recording, options: .init(performer: name), app: app, device: device).first)
    }
    let a = try save("A"), b = try save("B")
    let changed = try store.rewrite(b, options: .init(performer: "C"))
    #expect(throws: CaptureError.self) { try store.delete([a, b]) }
    #expect(Set(store.entries()) == Set([a, changed]))
    let confirmed = store.entries()
    let late = try save("Arrived while confirming")
    try store.delete(confirmed)
    #expect(store.entries() == [late])
    _ = try store.open(late)
}

@Test func libraryRecoveryRejectsASymbolicLinkToAnIdenticalArchive() throws {
    let fm = FileManager.default, root = try scratch()
    defer { try? fm.removeItem(at: root) }
    let store = TakeStore(folder: root.appendingPathComponent("captures"), protect: false)
    let take = try pendingFixture()
    func save() throws -> [TakeStore.Entry] {
        try store.save(take.recording, options: take.options, app: app, device: device, now: take.date, recoveryID: take.id)
    }
    let original = try #require(save().first)
    let archive = root.appendingPathComponent("archive.motioncapture")
    try fm.moveItem(at: original.url, to: archive)
    try fm.createSymbolicLink(at: original.url, withDestinationURL: archive)
    #expect(store.entries().isEmpty)
    #expect(throws: CaptureError.self) { try save() }
    #expect(throws: CaptureError.self) { try store.open(original) }
    #expect(throws: CaptureError.self) { try store.delete(original) }
    #expect(try CaptureBundle.open(archive).manifest == original.manifest)
    #expect(fm.fileExists(atPath: original.url.path))
}

@Test func aTakeWithoutABodyIsNotSaved() throws {
    let folder = try scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    var (raw, skeleton) = try fixture()
    for f in raw.frames.indices { raw.frames[f].flags.remove(.bodyTracked) }
    let source = ReplaySource(raw, skeleton: skeleton, clock: false)
    let seen = Seen()
    let pipeline = CapturePipeline(source: source) { seen.add($0) }
    try pipeline.start()
    pipeline.record()
    for _ in 0..<50 { source.step() }
    #expect(seen.last?.bodyTracked == false && seen.last?.wholeBody == false && seen.last?.overlay.isEmpty == true)
    #expect(seen.last?.switched == false)
    #expect(pipeline.finish() == nil)
    let store = TakeStore(folder: folder, protect: false)
    let empty = CapturePipeline.Recording(raw: raw, skeleton: skeleton, estimatedScale: nil, captureRate: 60)
    #expect(throws: CaptureError.self) { try store.save(empty, options: .init(), app: app, device: device) }
    #expect(store.entries().isEmpty)
}

@Test func theBodyMustBeWhollyInView() throws {
    let (raw, skeleton) = try fixture()
    let joints = BodyExtent.names(.arkit).compactMap(skeleton.names.firstIndex(of:))
    #expect(joints.count == 5)
    var overlay = ReplaySource.overlay(raw.frames[0], parents: skeleton.parents, vision: false)
    #expect(BodyExtent.inView(overlay, joints: joints))
    overlay[joints[0]].y = -0.05
    #expect(!BodyExtent.inView(overlay, joints: joints))
    overlay[joints[0]].y = 0.01
    #expect(!BodyExtent.inView(overlay, joints: joints) && BodyExtent.inView(overlay, joints: joints, margin: 0))
    #expect(!BodyExtent.inView([], joints: joints) && !BodyExtent.inView(overlay, joints: []))
}

// MARK: P0-3 · Body tracking that delivers no joints

@Test func emptyJointsSwitchToTheCameraPosePath() throws {
    let folder = try scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let (raw, skeleton) = try fixture()
    let broken = ReplaySource(raw, skeleton: skeleton, emptyJoints: true, clock: false)
    let camera = ReplaySource(try ReplaySource.visionTake(from: raw, skeleton: skeleton), skeleton: nil, clock: false)
    let seen = Seen()
    let pipeline = CapturePipeline(source: broken, fallback: { camera }) { seen.add($0) }
    try pipeline.start()
    pipeline.record()
    for _ in 0..<29 { broken.step() }
    #expect(seen.last?.switched == false && seen.last?.message == nil && seen.last?.frames == 29 && seen.last?.source == .arkit)
    broken.step()
    var status = try #require(seen.last)
    #expect(status.switched && status.source == .vision && status.frames == 0 && status.recording)
    #expect(status.message == "Body tracking returns no joints on this iOS build; switching to camera pose")
    // The old source was stopped and the new one is running.
    #expect(!broken.step())
    for step in 0..<120 {
        if step == 10 { pipeline.mark() }
        camera.step()
    }
    status = try #require(seen.last)
    #expect(status.source == .vision && status.bodyTracked && status.wholeBody && status.frames == 120 && status.overlay.count == 17)
    #expect(status.message == BodyTrackingCheck.message && status.parents == VisionBody.parents)
    let recording = try #require(pipeline.finish())
    #expect(recording.raw.source == .vision && recording.raw.jointCount == 17 && recording.raw.frames.count == 120)

    // P1-1: the take is written with the Vision rig and says that twist is unknown.
    let store = TakeStore(folder: folder, protect: false)
    let entry = try #require(try store.save(recording, options: .init(performer: "Camera pose"), app: app, device: device).first)
    #expect(entry.manifest.studio.source == "vision" && entry.manifest.studio.twist == "unknown" && entry.manifest.studio.jointCount == 17)
    #expect(entry.manifest.file(role: "rig")?.path == "vision-rig.json" && entry.manifest.studio.markers == [10])
    _ = try CaptureBundle.open(entry.url)
    #expect(try store.load(entry).skeleton == nil)
    pipeline.stop()
}

/// Re-enter stop synchronously at each boundary, without sleeps or hardware.
private final class HandoffSource: CaptureSource {
    let replay: ReplaySource
    var kind: RawTake.Source { replay.kind }
    var skeleton: MotionSkeleton? { replay.skeleton }
    private let hook: @Sendable () -> Void
    private let counts = Mutex((starts: 0, stops: 0))
    var starts: Int { counts.withLock { $0.starts } }
    var stops: Int { counts.withLock { $0.stops } }

    init(_ replay: ReplaySource, hook: @escaping @Sendable () -> Void) {
        self.replay = replay
        self.hook = hook
    }

    func start(_ deliver: @escaping @Sendable (CaptureFrame) -> Void) throws {
        counts.withLock { $0.starts += 1 }
        if kind == .vision { hook() }
        try replay.start(deliver)
    }

    func stop() {
        counts.withLock { $0.stops += 1 }
        replay.stop()
        if kind == .arkit { hook() }
    }
}

private final class HandoffStop: Sendable {
    let owner = Mutex<CapturePipeline?>(nil)

    func fire() {
        let pipeline = owner.withLock { value in
            defer { value = nil }
            return value
        }
        pipeline?.stop()
    }
}

@Test func stoppingDuringVisionHandoffDoesNotRestartTheCamera() throws {
    let (raw, skeleton) = try fixture()
    let vision = try ReplaySource.visionTake(from: raw, skeleton: skeleton)
    for boundary in ["stop", "fallback", "update", "start"] {
        let interrupt = HandoffStop()
        let body = HandoffSource(ReplaySource(raw, skeleton: skeleton, emptyJoints: true, clock: false)) {
            if boundary == "stop" { interrupt.fire() }
        }
        let camera = HandoffSource(ReplaySource(vision, skeleton: nil, clock: false)) {
            if boundary == "start" { interrupt.fire() }
        }
        let pipeline = CapturePipeline(source: body, fallback: {
            if boundary == "fallback" { interrupt.fire() }
            return camera
        }) { status in
            if status.switched, boundary == "update" { interrupt.fire() }
        }
        interrupt.owner.withLock { $0 = pipeline }
        defer { interrupt.owner.withLock { $0 = nil }; pipeline.stop() }
        try pipeline.start()
        for _ in 0..<30 { try #require(body.replay.step()) }
        let stopped = interrupt.owner.withLock { $0 == nil }
        #expect(stopped)
        #expect(!body.replay.step() && !camera.replay.step())
        pipeline.stop()
        #expect(body.starts == 1 && body.stops == 1)
        #expect(camera.starts == (boundary == "start" ? 1 : 0))
        #expect(camera.stops == camera.starts)
    }
}

@Test func aLateJointOutageKeepsTheWholeTakeAndResumesOnTheSameRig() throws {
    let folder = try scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let (original, skeleton) = try fixture()
    var interrupted = original
    let gap = 25..<63
    for i in gap {
        interrupted.frames[i].local = Array(repeating: matrix_identity_float4x4, count: original.jointCount)
    }
    let body = ReplaySource(interrupted, skeleton: skeleton, loop: false, clock: false)
    let camera = ReplaySource(try ReplaySource.visionTake(from: original, skeleton: skeleton), skeleton: nil, clock: false)
    let seen = Seen()
    let pipeline = CapturePipeline(source: body, fallback: { camera }) { seen.add($0) }
    try pipeline.start()
    defer { pipeline.stop() }
    pipeline.record()
    let marks = [5, 32, 83]
    for i in interrupted.frames.indices {
        if marks.contains(i) { pipeline.mark() }
        try #require(body.step())
        if i == 25 || i == 60 {
            let status = pipeline.current
            #expect(!status.bodyTracked && !status.wholeBody && status.overlay.isEmpty)
            #expect((status.message != nil) == (i == 60))
        }
    }
    #expect(!camera.step())
    #expect(pipeline.current.message == nil && pipeline.current.bodyTracked)
    #expect(seen.all.allSatisfy { !$0.switched && $0.source == .arkit })
    let saved = try #require(pipeline.finish())
    #expect(saved.raw.source == .arkit && saved.skeleton == skeleton)
    #expect(saved.raw.frames.map(\.timestamp) == original.frames.map(\.timestamp))
    #expect(saved.raw.frames[25].local == interrupted.frames[25].local)
    #expect(saved.raw.frames.indices.filter { !saved.raw.frames[$0].flags.contains(.bodyTracked) } == Array(gap))
    let store = TakeStore(folder: folder, protect: false)
    let entry = try #require(store.save(saved, options: .init(), app: app, device: device).first)
    #expect(entry.manifest.studio.untrackedFrames == gap.count && entry.manifest.studio.markers == marks)
    let loaded = try store.load(entry)
    #expect(loaded.raw == saved.raw)
    let preview = try MotionCapture.preview(loaded.raw, skeleton: loaded.skeleton, options: .init())
    let clean = try MotionCapture.preview(original, skeleton: skeleton, options: .init())
    #expect(preview.frameCount == 120 && preview.markers == marks)
    #expect(preview.worldPositions(24) == preview.worldPositions(62))
    // Position magnitudes are unchanged by the new whole-take facing estimate.
    #expect(abs(simd_length(preview.positions[83]) - simd_length(clean.positions[83])) < 1e-5)
    #expect(preview.bodyTracked[63] && !preview.bodyTracked[62])
}

@Test func aSustainedJointOutageDefersFallbackOnlyForTheRecordedTake() throws {
    let (original, skeleton) = try fixture()
    var interrupted = original
    for i in 20..<interrupted.frames.count { interrupted.frames[i].local = skeleton.neutralTransforms }
    let body = ReplaySource(interrupted, skeleton: skeleton, loop: false, clock: false)
    let camera = ReplaySource(try ReplaySource.visionTake(from: original, skeleton: skeleton), skeleton: nil, clock: false)
    let pipeline = CapturePipeline(source: body, fallback: { camera }) { _ in }
    try pipeline.start()
    defer { pipeline.stop() }
    pipeline.record()
    for _ in 0..<60 { try #require(body.step()) }
    #expect(!pipeline.current.switched && pipeline.current.message != nil)
    let saved = try #require(pipeline.finish())
    #expect(saved.raw.source == .arkit && saved.raw.frames.count == 60)
    #expect(saved.raw.frames.suffix(40).allSatisfy { !$0.flags.contains(.bodyTracked) })
    try #require(body.step())
    #expect(pipeline.current.switched && pipeline.current.source == .vision)
    pipeline.record()
    for _ in 0..<10 { try #require(camera.step()) }
    let next = try #require(pipeline.finish())
    #expect(next.raw.source == .vision && next.raw.frames.count == 10)
}

@Test func aGoodTakeDoesNotSwitch() throws {
    let (raw, skeleton) = try fixture()
    let source = ReplaySource(raw, skeleton: skeleton, clock: false)
    let seen = Seen()
    let pipeline = CapturePipeline(source: source, fallback: { nil }) { seen.add($0) }
    try pipeline.start()
    for _ in 0..<360 { source.step() }
    #expect(seen.all.count == 360 && seen.all.allSatisfy { !$0.switched && $0.message == nil && $0.source == .arkit })

    // Twenty-nine empty frames, then a body, then twenty-nine more: never thirty in a row.
    var mixed = raw
    for f in 0..<120 where f != 29 && f < 59 {
        mixed.frames[f].local = [simd_float4x4](repeating: matrix_identity_float4x4, count: 91)
    }
    let interrupted = ReplaySource(mixed, skeleton: skeleton, loop: false, clock: false)
    let again = Seen()
    let second = CapturePipeline(source: interrupted, fallback: { nil }) { again.add($0) }
    try second.start()
    while interrupted.step() {}
    #expect(again.all.count == 120 && again.all.allSatisfy { !$0.switched })

    // Without a camera pose source the message still appears and the pipeline stops.
    let broken = ReplaySource(raw, skeleton: skeleton, emptyJoints: true, clock: false)
    let alone = Seen()
    let third = CapturePipeline(source: broken) { alone.add($0) }
    try third.start()
    for _ in 0..<40 { broken.step() }
    #expect(alone.last?.switched == true && alone.last?.message == BodyTrackingCheck.message && alone.all.count == 30)
}

// MARK: P1-1 · Camera pose path

@Test func cameraPoseTakeFollowsTheBodyTrackingTake() throws {
    let (raw, skeleton) = try fixture()
    let vision = try ReplaySource.visionTake(from: raw, skeleton: skeleton)
    #expect(vision.source == .vision && vision.frames.count == 120 && vision.frames[30].flags == raw.frames[30].flags)
    let body = try MotionCapture.build(raw, skeleton: skeleton, options: .init())
    let camera = try MotionCapture.build(vision, skeleton: nil, options: .init())
    #expect(camera.rigName == "vision-rig.json" && camera.studio.twist == "unknown" && camera.take.names == VisionBody.names)
    // Both takes face +Z. The camera pose rig has its own proportions, so bones are compared
    // by direction: every limb bone points the way the body tracking take's bone does.
    let bones = [("leftShoulder", "leftElbow"), ("leftElbow", "leftWrist"), ("rightShoulder", "rightElbow"), ("rightElbow", "rightWrist"),
                 ("leftHip", "leftKnee"), ("leftKnee", "leftAnkle"), ("rightHip", "rightKnee"), ("rightKnee", "rightAnkle"),
                 ("spine", "centerShoulder"), ("centerShoulder", "centerHead")]
    var worst: Float = 0
    for f in stride(from: 0, to: 120, by: 7) {
        let a = body.take.worldPositions(f), b = camera.take.worldPositions(f)
        func point(_ name: String) throws -> (SIMD3<Float>, SIMD3<Float>) {
            let from = try #require(ReplaySource.visionFromARKit[name])
            return (a[try #require(body.take.names.firstIndex(of: from))], b[try #require(camera.take.names.firstIndex(of: name))])
        }
        for (parent, child) in bones {
            let (p, q) = (try point(parent), try point(child))
            let u = simd_normalize(q.0 - p.0), v = simd_normalize(q.1 - p.1)
            worst = max(worst, acos(min(1, simd_dot(u, v))) * 180 / .pi)
        }
        // The hips travel the same path.
        let (hipsA, hipsB) = try point("root")
        #expect(simd_distance(hipsA, hipsB) < 0.002)
    }
    #expect(worst < 1)
    #expect(throws: CaptureError.self) { try ReplaySource.visionTake(from: vision, skeleton: skeleton) }
}

// MARK: Long takes

@Test func aLongTakeIsSplitIntoParts() throws {
    let folder = try scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let (raw, skeleton) = try fixture()
    // At one frame a second the importer's limit for ninety joints is 369 frames a file.
    let limit = MotionTake.maximumFrames(jointCount: 90, frameRate: 1)
    #expect(limit == 369)
    var long = RawTake(source: .arkit, jointCount: 91)
    for f in 0..<800 {
        var frame = raw.frames[f % 120]
        frame.timestamp = 50 + Double(f)
        long.frames.append(frame)
    }
    let store = TakeStore(folder: folder, protect: false)
    let recording = CapturePipeline.Recording(raw: long, skeleton: skeleton, estimatedScale: 1.04, captureRate: 1)
    let saved = try store.save(recording, options: .init(frameRate: 1), app: app, device: device)
    #expect(saved.count == 3 && saved.map(\.manifest.studio.part) == [1, 2, 3])
    #expect(saved.map(\.manifest.studio.frameCount).reduce(0, +) >= 798 && saved.allSatisfy { $0.manifest.studio.frameCount <= limit })
    #expect(Set(saved.map(\.manifest.captureId)).count == 3 && saved.allSatisfy { $0.manifest.studio.estimatedScale == 1.04 })
    for entry in saved { _ = try CaptureBundle.open(entry.url) }
    #expect(store.entries().count == 3)
}

@Test func savingBelowTheExportRatePreservesEveryRawSample() throws {
    let folder = try scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let (input, skeleton) = try fixture()
    // The same duration as a 400-second walk, at a smaller synthetic clock rate.
    // The recorded average is intentionally wrong to model late thermal throttling.
    var raw = RawTake(source: .arkit, jointCount: input.jointCount)
    for i in 0...200 {
        var frame = input.frames[i % input.frames.count]
        frame.timestamp = 30 + Double(i * 2)
        raw.frames.append(frame)
    }
    let recording = CapturePipeline.Recording(raw: raw, skeleton: skeleton, estimatedScale: 1, captureRate: 1)
    let store = TakeStore(folder: folder, protect: false)
    let saved = try store.save(recording, options: .init(frameRate: 1), app: app, device: device)
    #expect(saved.map(\.manifest.studio.part) == [1, 2])
    var roundTrip = [RawTake.Frame]()
    for entry in saved {
        let piece = try store.load(entry)
        roundTrip.append(contentsOf: piece.raw.frames)
        let verified = try CaptureBundle.open(entry.url)
        _ = try RawTake.measure(verified.data(role: "raw"), skeleton: skeleton, studio: verified.manifest.studio)
        #expect(entry.manifest.studio.frameCount <= MotionTake.maximumFrames(jointCount: 90, frameRate: 1))
    }
    #expect(roundTrip == raw.frames)
}

// MARK: P1-3 · Local link

@Test func aTakeTravelsOverTheLocalLink() async throws {
    let folder = try scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let identity = try LinkIdentity.loadOrCreate(folder: folder.appendingPathComponent("identity"), secrets: MemorySecretStore(),
                                                 commonName: "Motion Capture Test")
    var configuration = LinkHost.Configuration(instance: UUID(), studio: "neural-motion", name: "Test Mac",
                                               accepts: [CaptureFormat.motion: CaptureFormat.motionExtension],
                                               live: [LivePose.format], inbox: folder.appendingPathComponent("inbox"))
    configuration.advertise = false
    configuration.loopbackOnly = true
    let host = LinkHost(identity: identity.identity, leafSHA256: identity.leafSHA256, configuration: configuration) { _ in true }
    let arrived = AsyncStream.makeStream(of: URL.self)
    host.onBundle { url, _ in arrived.continuation.yield(url) }
    let received = AsyncStream.makeStream(of: Data.self)
    host.onLive { session, _ in
        Task {
            do { for try await event in session.events { received.continuation.yield(event) } } catch {}
            received.continuation.finish()
        }
    }
    let port = try await host.start()
    defer { host.stop() }
    let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: port)))

    let listed = try LinkFiles.list(walk)
    #expect(listed.files.first?.path == "manifest.json" && listed.files.count == 5 && listed.captureId == "5B6F2C1E-7A0D-4C55-9E21-3D4F8A9B0C11")
    let ack = try await LinkClient.send(bundle: walk, format: CaptureFormat.motion, captureId: listed.captureId, files: listed.files,
                                        to: endpoint, code: host.newPairingCode())
    #expect(ack.ok && ack.captureId == listed.captureId)
    var bundles = arrived.stream.makeAsyncIterator()
    let url = try #require(await bundles.next())
    #expect(url.pathExtension == "motioncapture")
    let copy = try CaptureBundle.open(url)
    #expect(copy.manifestData == (try Data(contentsOf: walk.appendingPathComponent("manifest.json"))))

    // P2-1: poses stream to the studio in order while a take records.
    let (raw, skeleton) = try fixture()
    let session = try await LinkClient.live(format: LivePose.format, to: endpoint, code: host.newPairingCode())
    try await session.send(LivePose.skeleton(source: "arkit", names: skeleton.names, parents: skeleton.parents).encoded())
    for frame in raw.frames.prefix(20) { try await session.send(LivePose.pose(frame, source: .arkit, parents: skeleton.parents).encoded()) }
    var events = received.stream.makeAsyncIterator()
    #expect(try LivePose.decode(try #require(await events.next())) == .skeleton(source: "arkit", names: skeleton.names, parents: skeleton.parents))
    var times = [Double]()
    for _ in 0..<20 {
        guard case .pose(let time, let tracked, let positions) = try LivePose.decode(try #require(await events.next())) else {
            Issue.record("Expected a pose.")
            return
        }
        #expect(tracked && positions.count == 273)
        times.append(time)
    }
    #expect(times == raw.frames.prefix(20).map(\.timestamp))
    session.close()
}

@Test func livePoseEventsAreSmallAndChecked() throws {
    let (raw, skeleton) = try fixture()
    let event = LivePose.pose(raw.frames[40], source: .arkit, parents: skeleton.parents)
    let data = try event.encoded()
    #expect(data.count < 8 << 10)
    guard case .pose(let time, _, let positions) = try LivePose.decode(data) else { Issue.record("Expected a pose."); return }
    #expect(time == raw.frames[40].timestamp)
    // World positions: the anchor's transform applied to the model positions, to the millimetre.
    let model = MotionSkeleton.model(raw.frames[40].local, parents: skeleton.parents)
    for j in [1, 20, 90] {
        let world = raw.frames[40].root * SIMD4(model[j].position, 1)
        #expect(simd_distance(SIMD3(world.x, world.y, world.z), SIMD3(positions[j * 3], positions[j * 3 + 1], positions[j * 3 + 2])) < 0.001)
    }
    let vision = try ReplaySource.visionTake(from: raw, skeleton: skeleton)
    guard case .pose(_, _, let seventeen) = LivePose.pose(vision.frames[40], source: .vision, parents: VisionBody.parents) else { return }
    let hips = try #require(skeleton.names.firstIndex(of: "hips_joint"))
    #expect(seventeen.count == 51 && abs(seventeen[1] - positions[hips * 3 + 1]) < 0.001)

    #expect(throws: CaptureError.self) { try LivePose.decode(Data("{}".utf8)) }
    #expect(throws: CaptureError.self) { try LivePose.decode(Data(#"{"type":"event","kind":"pose","time":1,"positions":[1,2]}"#.utf8)) }
    #expect(throws: CaptureError.self) { try LivePose.decode(Data(#"{"type":"event","kind":"skeleton","names":["a","b","c"],"parents":[-1,2,0]}"#.utf8)) }
    #expect(throws: CaptureError.self) { try LivePose.decode(Data(#"{"type":"event","kind":"other"}"#.utf8)) }
    #expect(throws: CaptureError.self) { try LivePose.skeleton(source: "x", names: [String](repeating: String(repeating: "n", count: 300), count: 256), parents: []).encoded() }
}

// MARK: Failed library writes and cold launch

private func pendingFixture(movie: URL? = nil, useVision: Bool = false) throws -> PendingTake {
    let walk = try fixture()
    let raw = try useVision ? ReplaySource.visionTake(from: walk.raw, skeleton: walk.skeleton) : walk.raw
    let recording = CapturePipeline.Recording(raw: raw, skeleton: useVision ? nil : walk.skeleton,
                                              estimatedScale: useVision ? nil : 1.04, captureRate: 59.94)
    return PendingTake(recording: recording,
                       options: .init(frameRate: 30, filter: .init(enabled: true), performer: "Walk / 右", dropUntracked: true),
                       movie: movie, date: Date(timeIntervalSinceReferenceDate: 2_345_678.125))
}

@Test(arguments: [false, true])
func recoveryRoundTripsRawTakeAndOriginalOptions(useVision: Bool) throws {
    let fm = FileManager.default, root = try scratch()
    defer { try? fm.removeItem(at: root) }
    let recovery = CaptureRecovery(folder: root.appendingPathComponent("private"), protect: false)
    #expect(try !recovery.hasPendingTake())
    let take = try pendingFixture(useVision: useVision)
    #expect(try recovery.preserve(take) == .complete)
    #expect(try recovery.hasPendingTake())
    #expect(throws: CaptureError.self) { try recovery.preserve(try pendingFixture()) }
    let restored = try CaptureRecovery(folder: recovery.folder, protect: false).restore()
    #expect(restored.id == take.id && restored.date == take.date)
    #expect(restored.recording.raw == take.recording.raw && restored.recording.skeleton == take.recording.skeleton)
    #expect(restored.options == take.options && restored.movie == nil && !restored.expectedMovie)
    #expect(restored.recording.estimatedScale == take.recording.estimatedScale && restored.recording.captureRate == 59.94)
    let store = TakeStore(folder: root.appendingPathComponent("captures"), protect: false)
    let result = try store.save(restored.recording, options: restored.options, app: app, device: device,
                                now: restored.date, recoveryID: restored.id)
    #expect(result.count == 1 && result[0].manifest.studio.performer == "Walk / 右")
    #expect(try store.load(result[0]).raw == take.recording.raw)
    try recovery.clear()
    try recovery.clear()
    #expect(try !recovery.hasPendingTake())
    #expect(store.entries().count == 1)
}

@Test func recoveryRepairsOversizedPerformerWithoutChangingTheRecording() throws {
    let fm = FileManager.default, root = try scratch()
    defer { try? fm.removeItem(at: root) }
    let movie = root.appendingPathComponent("reference.mov")
    let video = Data("test movie".utf8)
    try video.write(to: movie)
    let original = try pendingFixture(movie: movie)
    let exact = String(repeating: "歩", count: 85) + "A"
    #expect(exact.utf8.count == 256 && CaptureFormat.acceptsPerformer(exact))
    #expect(CaptureFormat.acceptsPerformer("") && !CaptureFormat.acceptsPerformer(exact + "B"))
    #expect(try original.repairingLabel(exact).options == original.options)
    var options = original.options
    options.performer = String(repeating: "歩", count: 86)
    let legacy = PendingTake(id: original.id, recording: original.recording, options: options,
                             movie: movie, date: original.date)
    let store = TakeStore(folder: root.appendingPathComponent("captures"), protect: false)
    #expect(throws: CaptureError.self) {
        try store.save(legacy.recording, options: options, app: app, device: device, video: movie)
    }
    #expect(!fm.fileExists(atPath: store.folder.path))
    let recovery = CaptureRecovery(folder: root.appendingPathComponent("private"), protect: false)
    #expect(try recovery.preserve(legacy) == .complete)
    try fm.removeItem(at: movie)
    let restored = try recovery.restore()
    #expect(throws: CaptureError.self) { try restored.repairingLabel(exact + "B") }
    let repaired = try restored.repairingLabel(exact)
    options.performer = exact
    #expect(repaired.id == original.id && repaired.date == original.date && repaired.options == options)
    #expect(repaired.movie == restored.movie && repaired.expectedMovie)
    #expect(try recovery.restore().options == legacy.options)
    let saved = try #require(store.save(repaired, app: app, device: device).first)
    let bundle = try store.open(saved)
    #expect(bundle.manifest.studio.performer == exact)
    #expect(UUID(uuidString: bundle.manifest.captureId) == original.id)
    let originalRaw = try original.recording.raw.encoded()
    #expect(try bundle.data(role: "raw") == originalRaw)
    #expect(try bundle.data(role: "video") == video)
    #expect(throws: CaptureError.self) { try store.rewrite(saved, options: legacy.options) }
    #expect(try store.open(saved).manifestData == bundle.manifestData)
    var invalid = bundle.manifest
    invalid.studio.performer = legacy.options.performer
    #expect(throws: CaptureError.self) { try invalid.validate() }
}

@Test func oversizedActionCannotReplaceOrPublishAnUnreadableTake() throws {
    let fm = FileManager.default, root = try scratch()
    defer { try? fm.removeItem(at: root) }
    let movie = root.appendingPathComponent("reference.mov")
    let video = Data("preserved reference".utf8)
    try video.write(to: movie)
    let original = try pendingFixture(movie: movie)
    let store = TakeStore(folder: root.appendingPathComponent("captures"), protect: false)
    let first = try #require(store.save(original, app: app, device: device).first)
    let before = try store.open(first)
    let raw = try before.data(role: "raw")

    // Quotes and line breaks take more bytes in JSON than in the text field.
    var draft = before.manifest
    let prefix = "歩\n\""
    draft.studio.action = prefix
    let room = CaptureFormat.maximumManifestBytes - (try draft.encoded().count)
    let exact = prefix + String(repeating: "\"", count: room / 2) + String(repeating: "x", count: room % 2)
    var options = original.options
    options.action = exact + "x"
    draft.studio.action = options.action
    #expect(try draft.encoded().count == CaptureFormat.maximumManifestBytes + 1)
    #expect(throws: CaptureError.self) { try store.rewrite(first, options: options) }
    #expect(throws: CaptureError.self) {
        try store.save(original.recording, options: options, app: app, device: device, video: movie)
    }
    #expect(try fm.contentsOfDirectory(atPath: store.folder.path) == [first.id])
    let unchanged = try store.open(first)
    #expect(unchanged.manifestData == before.manifestData)
    #expect(try unchanged.data(role: "raw") == raw)
    #expect(try unchanged.data(role: "video") == video)

    options.action = exact
    let retry = try store.rewrite(first, options: options)
    let saved = try store.open(retry)
    #expect(saved.manifestData.count == CaptureFormat.maximumManifestBytes)
    #expect(saved.manifest.studio.action == exact)
    #expect(try saved.data(role: "raw") == raw)
    #expect(try saved.data(role: "video") == video)
}

@Test func repairedLabelRetryRequiresExactBytesButNormalRecoveryPreservesLibraryEdits() throws {
    let fm = FileManager.default, root = try scratch()
    defer { try? fm.removeItem(at: root) }
    let store = TakeStore(folder: root.appendingPathComponent("captures"), protect: false)
    let recovery = CaptureRecovery(folder: root.appendingPathComponent("private"), protect: false)
    let original = try pendingFixture()
    var options = original.options
    options.performer = String(repeating: "歩", count: 86)
    let legacy = PendingTake(id: original.id, recording: original.recording, options: options,
                             movie: nil, date: original.date)
    try #require(try recovery.preserve(legacy) == .complete)
    let previous = try legacy.repairingLabel("Café")
    let first = try #require(store.save(previous, app: app, device: device).first)
    let before = try store.open(first).manifestData
    // Relaunch after publication but before the recovery copy was cleared.
    let request = try recovery.restore().repairingLabel("Cafe\u{301}")
    #expect(request.options.performer == previous.options.performer)
    #expect(!request.options.performer.utf8.elementsEqual(previous.options.performer.utf8))
    #expect(throws: CaptureError.self) { try store.save(request, app: app, device: device) }
    #expect(throws: CaptureError.self) {
        try store.save(request.repairingLabel("Other"), app: app, device: device)
    }
    #expect(try recovery.restore().options == legacy.options)
    #expect(try store.open(first).manifestData == before)
    let retry = try request.repairingLabel("Café")
    #expect(try store.save(retry, app: app, device: device) == [first])

    // A regular retry never requests a new label. Keep the version already
    // edited in the library even if it differs from the original header.
    #expect(!original.allowsLabelRepair)
    #expect(try store.save(original, app: app, device: device) == [first])
    #expect(try store.open(first).manifestData == before)
}

@Test func recoveryRetainsMotionIfMovieDisappearsOrChanges() throws {
    let fm = FileManager.default, root = try scratch()
    defer { try? fm.removeItem(at: root) }
    let recovery = CaptureRecovery(folder: root.appendingPathComponent("private"), protect: false)
    let movie = root.appendingPathComponent("private-original.mov")
    let take = try pendingFixture(movie: movie)
    #expect(try recovery.preserve(take) == .motion)
    let motion = try recovery.restore()
    #expect(motion.movie == nil && motion.expectedMovie)
    try recovery.clear()
    let bytes = Data("synthetic movie".utf8)
    try bytes.write(to: movie)
    #expect(try recovery.preserve(take) == .complete)
    try fm.removeItem(at: movie)
    let copy = try #require(try recovery.restore().movie)
    #expect(try Data(contentsOf: copy) == bytes)
    try Data("truncated".utf8).write(to: copy)
    let retrieved = try recovery.restore()
    #expect(retrieved.expectedMovie && retrieved.movie == nil && retrieved.recording.raw == take.recording.raw)
    try fm.removeItem(at: copy)
    try bytes.write(to: movie)
    try fm.createSymbolicLink(at: copy, withDestinationURL: movie)
    #expect(try recovery.restore().movie == nil)
    try recovery.clear()
    #expect(try Data(contentsOf: movie) == bytes)
}

@Test(arguments: [false, true])
func launchRescuesStagedMotionBeforeOrAfterMovieCommit(movieComplete: Bool) throws {
    let fm = FileManager.default, root = try scratch()
    defer { try? fm.removeItem(at: root) }
    let folder = root.appendingPathComponent("private")
    let recovery = CaptureRecovery(folder: folder, protect: false)
    let original = root.appendingPathComponent("recording.mov")
    let take = try pendingFixture(movie: original)
    let bytes = Data("finished reference video".utf8)
    if movieComplete { try bytes.write(to: original) }
    #expect(try recovery.preserve(take) == (movieComplete ? .complete : .motion))
    // Simulate exiting after the atomic metadata write, before the rename.
    let staging = folder.appendingPathComponent("writing")
    try fm.moveItem(at: folder.appendingPathComponent("pending"), to: staging)
    if !movieComplete { try Data([1]).write(to: staging.appendingPathComponent("reference.mov")) }
    let next = CaptureRecovery(folder: folder, protect: false)
    try #require(try next.hasPendingTake())
    let restored = try next.restore()
    #expect(restored.id == take.id && restored.recording.raw == take.recording.raw)
    #expect(restored.expectedMovie && restored.options == take.options)
    if movieComplete {
        let movie = try #require(restored.movie)
        #expect(try Data(contentsOf: movie) == bytes)
    } else {
        #expect(restored.movie == nil)
    }
    #expect(try next.hasPendingTake())
    #expect(!fm.fileExists(atPath: staging.path))
}

@Test(arguments: [false, true])
func recoveredMovieMustMatchAnAlreadyPublishedTake(hasMovie: Bool) throws {
    let fm = FileManager.default, root = try scratch()
    defer { try? fm.removeItem(at: root) }
    let movie = root.appendingPathComponent("original.mov")
    let bytes = Data("original movie".utf8)
    try bytes.write(to: movie)
    let take = try pendingFixture(movie: movie)
    let store = TakeStore(folder: root.appendingPathComponent("library"), protect: false)
    func retry(_ source: URL?) throws -> [TakeStore.Entry] {
        try store.save(take.recording, options: take.options, app: app, device: device, video: source,
                       now: take.date, recoveryID: take.id)
    }
    let first = try retry(hasMovie ? movie : nil)
    if hasMovie { #expect(try retry(movie) == first) }
    let changed = Data("different movie".utf8)
    try changed.write(to: movie)
    #expect(throws: CaptureError.self) { try retry(movie) }
    #expect(try Data(contentsOf: movie) == changed)
    #expect(store.entries().map(\.manifest) == first.map(\.manifest))
    if hasMovie {
        #expect(try CaptureBundle.open(first[0].url).data(role: "video") == bytes)
    } else {
        #expect(try retry(nil) == first)
    }
}

@Test func recoveryRejectsTruncatedMotionOrUnknownVersionAndPreservesTheCopy() throws {
    let fm = FileManager.default, root = try scratch()
    defer { try? fm.removeItem(at: root) }
    let recovery = CaptureRecovery(folder: root, protect: false)
    let staging = root.appendingPathComponent("writing")
    try fm.createDirectory(at: staging, withIntermediateDirectories: true)
    try Data([1]).write(to: staging.appendingPathComponent("raw.bin"))
    #expect(try !recovery.hasPendingTake())
    #expect(!fm.fileExists(atPath: staging.path))
    let take = try pendingFixture()
    _ = try recovery.preserve(take)
    let metadata = root.appendingPathComponent("pending/take.json")
    let bytes = try Data(contentsOf: metadata)
    var fields = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    fields["version"] = 99
    try JSONSerialization.data(withJSONObject: fields).write(to: metadata)
    #expect(throws: CaptureError.self) { try recovery.restore() }
    try bytes.write(to: metadata)
    let raw = root.appendingPathComponent("pending/raw.bin")
    try Data([0xFF]).write(to: raw)
    #expect(throws: CaptureError.self) { try recovery.restore() }
    #expect(try recovery.hasPendingTake())
    try recovery.clear()
    #expect(try !recovery.hasPendingTake())
}

@Test func retryAfterPublicationRecognizesPartsAndPreservesExistingDataOnCollision() throws {
    let fm = FileManager.default, root = try scratch()
    defer { try? fm.removeItem(at: root) }
    let store = TakeStore(folder: root.appendingPathComponent("library"), protect: false)
    let take = try pendingFixture()
    var recording = take.recording
    let frames = recording.raw.frames
    recording.raw.frames = (0..<800).map { tick in
        var frame = frames[tick % frames.count]
        frame.timestamp = Double(tick)
        return frame
    }
    func retry(_ recording: CapturePipeline.Recording) throws -> [TakeStore.Entry] {
        try store.save(recording, options: .init(frameRate: 1), app: app, device: device,
                       now: take.date, recoveryID: take.id)
    }
    let first = try retry(recording)
    #expect(first.count == 3)
    try store.delete(first[1])
    let second = try retry(recording)
    #expect(store.entries().count == 3)
    #expect(second.map(\.url) == first.map(\.url))
    #expect(second.map(\.bytes) == first.map(\.bytes))
    #expect(second.map(\.manifest) == first.map(\.manifest))
    #expect(second == first)
    try store.delete(first[1])
    recording.raw.frames[790].flags.insert(.marker)
    #expect(throws: CaptureError.self) { try retry(recording) }
    #expect(Set(store.entries().map(\.id)) == Set([first[0].id, first[2].id]))
    _ = try CaptureBundle.open(first[0].url)
    _ = try CaptureBundle.open(first[2].url)
}

@Test(arguments: [false, true])
func recoveryPreviewSkipsTrackingHolesAndShowsSourceJoints(useVision: Bool) throws {
    let original = try pendingFixture(useVision:useVision)
    var recording = original.recording
    for i in [0,1,57,58,59,60,118,119] { recording.raw.frames[i].flags.remove(.bodyTracked) }
    let take = PendingTake(recording:recording,options:original.options,movie:nil,date:original.date)
    let samples = take.previewPoses
    #expect(samples.map(\.frame) == [2,61,117])
    #expect(samples.allSatisfy { $0.joints.count == (useVision ? 17:91) && $0.parents.count == $0.joints.count })
    for (i,sample) in samples.enumerated() {
        #expect(recording.raw.frames[sample.frame].flags.contains(.bodyTracked))
        let positions = MotionSkeleton.model(recording.raw.frames[sample.frame].local,parents:sample.parents)
        #expect(sample.joints == positions.map { SIMD2(i == 1 ? $0.position.z : -$0.position.x, $0.position.y) })
    }
    for i in recording.raw.frames.indices { recording.raw.frames[i].flags.remove(.bodyTracked) }
    #expect(PendingTake(recording:recording,options:original.options,movie:nil,date:original.date).previewPoses.isEmpty)
}
