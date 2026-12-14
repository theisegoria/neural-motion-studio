import CompanionFormat
import CompanionLink
import Foundation
import Network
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
