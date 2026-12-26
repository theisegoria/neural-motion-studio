import AVFoundation
import CoreVideo
import ARKit
import CompanionFormat
import CompanionLink
import Foundation
import MotionCaptureCore
import Testing
import Vision
@testable import MotionCapture

@Test func trimHandlesAlwaysKeepTwoRealSamples() {
    var pair = ReviewTrim(count: 2)
    pair.start(at: 1)
    pair.end(at: 2)
    #expect(pair.range == 0...1)
    var trim = ReviewTrim(count: 120, saved: [30, 89])
    #expect(trim.range == 30...89)
    trim.start(at: 100)
    #expect(trim.range == 100...101)
    trim.end(at: 60)
    #expect(trim.range == 59...60)
    trim.end(at: 0)
    #expect(trim.range == 0...1)
    trim.start(at: .max)
    #expect(trim.range == 118...119)
    #expect(ReviewTrim(count: 120, saved: [0, .max]).range == 0...119)
}

private func scratch() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("motion-capture-tests-\(UUID().uuidString)", isDirectory: true)
}

private func defaults() throws -> UserDefaults {
    let name = "motion-capture-tests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defaults.removePersistentDomain(forName: name)
    return defaults
}

@MainActor private func wait(_ seconds: Double = 10, until condition: () -> Bool) async -> Bool {
    let end = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

@Test func jointNamesMatchTheSDK() {
    // The rig's chains and the whole-body check use these names. The SDK's constants agree.
    #expect(ARSkeleton.JointName.root.rawValue == "root")
    #expect(ARSkeleton.JointName.head.rawValue == "head_joint")
    #expect(ARSkeleton.JointName.leftHand.rawValue == "left_hand_joint" && ARSkeleton.JointName.rightHand.rawValue == "right_hand_joint")
    #expect(ARSkeleton.JointName.leftFoot.rawValue == "left_foot_joint" && ARSkeleton.JointName.rightFoot.rawValue == "right_foot_joint")
    #expect(ARSkeleton.JointName.leftShoulder.rawValue == "left_shoulder_1_joint" && ARSkeleton.JointName.rightShoulder.rawValue == "right_shoulder_1_joint")
    let named = Set(BodyExtent.names(.arkit))
    #expect(named.isSuperset(of: [ARSkeleton.JointName.head, .leftHand, .rightHand, .leftFoot, .rightFoot].map(\.rawValue)))
    #expect(ARKitBody.chains["leftShoulder"] == [ARSkeleton.JointName.leftShoulder.rawValue])
    #expect(ARKitBody.chains["head"] == [ARSkeleton.JointName.head.rawValue])
    #expect(VisionPoseSource.joints.count == VisionBody.names.count && Set(VisionPoseSource.joints.map(\.rawValue)).count == 17)
    #expect(VisionPoseSource.joints[0] == .root && VisionPoseSource.joints[11] == .leftHip && VisionBody.names[11] == "leftHip")
}

@Test func skeletonDefinitionIsReadWhereARKitHasOne() throws {
    #if targetEnvironment(simulator)
    // The simulator's ARKit has no body skeleton, so the app replays the fixture there.
    #expect(ARKitBodySource.definition() == nil && !ARKitBodySource.supported)
    #expect(LaunchOptions(arguments: []).replay)
    #else
    guard ARKitBodySource.supported else { return }
    let skeleton = try #require(ARKitBodySource.definition())
    #expect(skeleton.names.count == 91 && skeleton.names.contains(ARKitBody.root))
    for joints in ARKitBody.chains.values { #expect(joints.allSatisfy(skeleton.names.contains)) }
    #endif
}

@Test func visionPointsLandInAFilledView() {
    // A 3:4 image fills a 9:19.5 view by height, so the sides are cut off.
    let narrow = VisionPoseSource.viewPoint(SIMD2(0.5, 0.25), imageAspect: 0.75, viewAspect: 0.4615)
    #expect(abs(narrow.x - 0.5) < 1e-6 && abs(narrow.y - 0.75) < 1e-6)
    let edge = VisionPoseSource.viewPoint(SIMD2(0, 1), imageAspect: 0.75, viewAspect: 0.375)
    #expect(abs(edge.x + 0.5) < 1e-6 && abs(edge.y) < 1e-6)
    let wide = VisionPoseSource.viewPoint(SIMD2(1, 0), imageAspect: 0.5, viewAspect: 1)
    #expect(abs(wide.x - 1) < 1e-6 && abs(wide.y - 1.5) < 1e-6)
    // The portrait camera's right is the sensor's up.
    let right = VisionPoseSource.portraitCamera * SIMD4<Float>(1, 0, 0, 0)
    #expect(abs(right.y - 1) < 1e-6 && abs(right.x) < 1e-6)
}

@Test func settingsAndLaunchOptions() throws {
    let store = try defaults()
    #expect(CaptureSettings.load(store) == CaptureSettings())
    #expect(!CaptureSettings().referenceVideo && CaptureSettings().frameRate == 60 && !CaptureSettings().filterEnabled)
    var settings = CaptureSettings()
    settings.referenceVideo = true
    settings.frameRate = 30
    settings.filterEnabled = true
    settings.filterMinCutoff = 2
    settings.forceVision = true
    settings.performer = "walk 1"
    settings.save(store)
    #expect(CaptureSettings.load(store) == settings && settings.filter == FilterSettings(enabled: true, minCutoff: 2))
    store.set(45.0, forKey: "capture.frameRate")
    #expect(CaptureSettings.load(store).frameRate == 60)

    let options = LaunchOptions(arguments: ["app", "-replay-empty", "-countdown", "0", "-reset"])
    #expect(options.replay && options.replayEmpty && options.reset && options.countdown == 0)
    #expect(LaunchOptions(arguments: ["app", "-countdown", "99"]).countdown == 3)
}

@MainActor @Test func resetKeepsSavedTakesRecoveryPreferencesAndPairingPrivate() async throws {
    let fm = FileManager.default, directory = scratch()
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: directory) }
    let folder = directory.appendingPathComponent("captures")
    let preferences = try defaults(), pairing = MemorySecretStore()
    let code = PairingCode(leafSHA256: String(repeating: "ab", count: 32), token: CompanionLink.randomToken(),
                           expires: Date().addingTimeInterval(200), instance: UUID().uuidString, name: "Owner Mac", studio: "neural-motion")
    try TrustedMacs(store: pairing).trust(code)
    let ordinary = LaunchOptions(arguments: ["-replay", "-countdown", "0"])
    let owner = AppModel(options: ordinary, defaults: preferences, folder: folder, pairingStore: pairing)
    owner.settings.performer = "Original performer"
    owner.firstRunDone = true

    // Block a save to create a real recovery copy, then populate the library separately.
    let sentinel = directory.appendingPathComponent("sentinel")
    let marker = Data("private library".utf8)
    try marker.write(to: folder)
    owner.capture.start()
    owner.capture.toggle()
    try #require(await wait { owner.capture.status.frames >= 20 })
    owner.capture.stop()
    try #require(await wait { owner.capture.phase == .saveFailed })
    let pending = try owner.recovery.restore()
    try fm.moveItem(at: folder, to: sentinel)
    let saved = try owner.store.save(pending.recording, options: pending.options, app: AppModel.app, device: owner.device())
    try #require(saved.count == 1)
    let markerURL = folder.appendingPathComponent("sentinel")
    try fm.moveItem(at: sentinel, to: markerURL)

    let reset = LaunchOptions(arguments: ["-reset"])
    let isolated = AppModel(options: reset, defaults: preferences, folder: folder, pairingStore: pairing)
    #expect(isolated.options.replay && isolated.entries.isEmpty && isolated.capture.phase == .idle)
    #expect(isolated.store.folder != folder && isolated.recovery.folder != owner.recovery.folder)
    #expect(isolated.settings == CaptureSettings() && !isolated.firstRunDone && isolated.link.macs.isEmpty)
    isolated.settings.performer = "Test performer"
    isolated.firstRunDone = false
    isolated.link.revokeAll()
    let fresh = AppModel(options: reset, defaults: preferences, folder: folder, pairingStore: pairing)
    #expect(fresh.store.folder != isolated.store.folder && fresh.recovery.folder != isolated.recovery.folder)
    #expect(fresh.settings == CaptureSettings() && !fresh.firstRunDone)

    let reopened = AppModel(options: ordinary, defaults: preferences, folder: folder, pairingStore: pairing)
    try #require(await wait { reopened.capture.pending != nil })
    #expect(reopened.capture.pending?.id == pending.id)
    #expect(reopened.entries.map(\.id) == saved.map(\.id))
    #expect(try Data(contentsOf: markerURL) == marker)
    #expect(reopened.settings == owner.settings && reopened.firstRunDone)
    #expect(reopened.link.macs.map(\.name) == ["Owner Mac"])
}

#if targetEnvironment(simulator)
@MainActor @Test func replaySessionRestoresOnlyItsOwnTemporaryState() throws {
    let id = UUID().uuidString
    let launch = LaunchOptions(arguments: ["-replay-session", id])
    let suite = "motion-replay-" + id
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
    defer {
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
    let preferences = try defaults(), folder = scratch()
    let first = AppModel(options: launch, defaults: preferences, folder: folder, pairingStore: MemorySecretStore())
    #expect(first.store.folder.deletingLastPathComponent() == root && first.recovery.folder.deletingLastPathComponent() == root)
    first.settings.performer = "Simulated"
    first.firstRunDone = true
    let next = AppModel(options: launch, defaults: preferences, folder: folder, pairingStore: MemorySecretStore())
    #expect(next.store.folder == first.store.folder && next.recovery.folder == first.recovery.folder)
    #expect(next.settings.performer == "Simulated" && next.firstRunDone)
    #expect(!preferences.bool(forKey: "firstRunDone") && CaptureSettings.load(preferences) == CaptureSettings())
    #expect(LaunchOptions(arguments: ["-replay-session", "../captures"]).reset)
    #expect(LaunchOptions(arguments: ["-reset", "-replay-session", id]).replaySession == nil)
}
#endif

@MainActor @Test func aReplayedTakeIsRecordedReviewedAndDeleted() async throws {
    let folder = scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = AppModel(options: LaunchOptions(arguments: ["-replay", "-countdown", "0"]), defaults: try defaults(), folder: folder)
    model.settings.performer = "Replay, walk 1"
    let capture = model.capture
    capture.start()
    #expect(await wait { capture.status.wholeBody })
    #expect(capture.replaying && capture.sourceName == "ARKit body tracking · Replay" && capture.bodyNote == "Whole body in view")
    #expect(capture.status.message == nil && !capture.status.switched && capture.failure == nil)
    capture.toggle()
    #expect(await wait { capture.phase == .recording })
    #expect(await wait { capture.status.frames >= 20 })
    capture.mark()
    #expect(await wait { capture.status.markers == 1 && capture.status.frames >= 60 })
    capture.toggle()
    #expect(await wait { capture.saved != nil && capture.phase == .idle })
    let entry = try #require(capture.saved)
    #expect(model.entries.map(\.id) == [entry.id] && model.storageBytes == entry.bytes)
    #expect(entry.manifest.studio.source == "arkit" && entry.manifest.studio.frameCount >= 55 && entry.manifest.studio.markers?.count == 1)
    #expect(entry.manifest.studio.performer == "Replay, walk 1" && entry.manifest.device.capabilities.contains("replay"))
    #expect(entry.manifest.app.name == "Motion Capture" && !entry.hasVideo)
    _ = try CaptureBundle.open(entry.url)
    let loaded = try model.store.load(entry)
    let builder = ReviewBuilder()
    let preview = try await builder.make(loaded.raw, skeleton: loaded.skeleton, options: .init(range: 12...41))
    #expect(preview.frames.count == 30 && preview.parents.count == entry.manifest.studio.jointCount)
    #expect(abs((preview.movieStart ?? -1) - 0.2) < 1e-6)
    let later = try await builder.make(loaded.raw, skeleton: loaded.skeleton, options: .init(range: 12...41, part: 2))
    #expect(later.movieStart == nil && later.frames == preview.frames)
    #if !targetEnvironment(simulator)
    let protection = try entry.url.appendingPathComponent("raw.bin").resourceValues(forKeys: [.fileProtectionKey]).fileProtection
    #expect(protection == .complete)
    #endif
    capture.stop()
    await model.delete(model.entries)
    #expect(model.entries.isEmpty && model.storageBytes == 0 && capture.saved == nil)
}

@MainActor @Test func deletionUsesTheConfirmedLibraryAndPreservesTheNewReview() async throws {
    let folder = scratch(), fm = FileManager.default
    defer { try? fm.removeItem(at: folder) }
    let fixture = try #require(Bundle.main.url(forResource: "walk", withExtension: CaptureFormat.motionExtension))
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let approved = folder.appendingPathComponent("approved.motioncapture")
    let incoming = folder.appendingPathComponent("incoming.motioncapture")
    try fm.copyItem(at: fixture, to: approved)
    let model = AppModel(options: LaunchOptions(arguments: ["-replay"]), defaults: try defaults(), folder: folder)
    let confirmed = model.entries
    #expect(confirmed.count == 1 && confirmed.first?.id == approved.lastPathComponent)
    try fm.copyItem(at: fixture, to: incoming)
    model.refresh()
    let latest = try #require(model.entries.first(where: { $0.id == incoming.lastPathComponent }))
    model.capture.saved = latest
    await model.delete(confirmed)
    #expect(model.failure == nil && !model.deleting)
    #expect(model.entries == [latest] && model.storageBytes == latest.bytes && model.capture.saved == latest)
    #expect(!fm.fileExists(atPath: approved.path))

    // A replacement with the same capture ID is still a different revision.
    var changed = latest.manifest
    changed.studio.performer = "Edited in Files"
    try changed.encoded().write(to: incoming.appendingPathComponent(CaptureFormat.manifestName), options: .atomic)
    await model.delete([latest])
    #expect(model.failure != nil && model.canDelete)
    #expect(model.entries.first?.manifest.studio.performer == "Edited in Files")
    #expect(try CaptureBundle.open(incoming).manifest == changed)
}

@MainActor @Test func emptyBodyAnchorsSwitchTheAppToCameraPose() async throws {
    let folder = scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = AppModel(options: LaunchOptions(arguments: ["-replay-empty", "-countdown", "0"]), defaults: try defaults(), folder: folder)
    let capture = model.capture
    capture.start()
    #expect(await wait { capture.status.switched && capture.status.wholeBody })
    #expect(capture.status.message == "Body tracking returns no joints on this iOS build; switching to camera pose")
    #expect(capture.sourceName == "Camera pose (Vision) · Replay" && capture.status.overlay.count == 17)
    capture.toggle()
    #expect(await wait { capture.status.frames >= 30 })
    capture.toggle()
    #expect(await wait { capture.saved != nil })
    let entry = try #require(capture.saved)
    #expect(entry.manifest.studio.source == "vision" && entry.manifest.studio.twist == "unknown")
    #expect(entry.manifest.file(role: "rig")?.path == "vision-rig.json")
    capture.stop()
}

@MainActor @Test func interruptedJointTrackingKeepsTheMovieAndRecordedMotion() async throws {
    let folder = scratch()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let fixture = try #require(Bundle.main.url(forResource: "walk", withExtension: CaptureFormat.motionExtension))
    let bundle = try CaptureBundle.open(fixture)
    let skeleton = try JSONDecoder().decode(MotionSkeleton.self, from: bundle.data(role: "skeleton"))
    var raw = try RawTake(data: bundle.data(role: "raw"))
    for i in 20..<60 { raw.frames[i].local = skeleton.neutralTransforms }
    let replay = ReplaySource(raw, skeleton: skeleton, loop: false, clock: false)
    let options = LaunchOptions(arguments: ["-replay", "-countdown", "0"])
    let model = AppModel(options: options, defaults: try defaults(), folder: folder.appendingPathComponent("captures"))
    model.settings.referenceVideo = true
    // The writer's hardware-independent lifetime is the assertion here.
    // Other tests cover encoding. No camera or actual movie is required.
    let bytes = Data("reference for the original ARKit take".utf8)
    let movie = folder.appendingPathComponent("reference.mov")
    try bytes.write(to: movie)
    let originalWriter = ReferenceVideo()
    let capture = CaptureController(options: options, makeVideo: { _ in originalWriter }, finishVideo: { writer in
        guard let writer, writer === originalWriter else { return nil }
        writer.discard()
        return movie
    })
    capture.model = model
    capture.start(replaySource: replay)
    defer { capture.stop() }
    capture.toggle()
    try #require(await wait { capture.phase == .recording })
    for frame in 0..<60 {
        if frame == 10 || frame == 32 { capture.mark() }
        try #require(replay.step())
    }
    try #require(await wait { capture.status.frames == 60 })
    #expect(!capture.status.switched && capture.status.message != nil && !capture.status.bodyTracked)
    #expect(capture.status.markers == 2)
    for _ in 60..<80 { try #require(replay.step()) }
    try #require(await wait { capture.status.frames == 80 })
    #expect(capture.status.message == nil && capture.status.bodyTracked)
    capture.stop()
    try #require(await wait { capture.phase == .idle && capture.saved != nil })
    let saved = try #require(capture.saved)
    #expect(saved.hasVideo && saved.manifest.studio.source == "arkit")
    #expect(saved.manifest.studio.markers == [10, 32] && saved.manifest.studio.untrackedFrames == 40)
    #expect(try model.store.open(saved).data(role: "video") == bytes)
    let loaded = try model.store.load(saved)
    #expect(loaded.raw.frames.map(\.timestamp) == raw.frames.prefix(80).map(\.timestamp))
    let view = try await ReviewBuilder().make(loaded.raw, skeleton: loaded.skeleton, options: .init())
    try #require(view.frames.count == 80)
    #expect(view.frames[19] == view.frames[59] && view.frames[60] != view.frames[59])
}

@MainActor @Test func interruptingRecordingSavesOnceAndStopsPreview() async throws {
    let folder = scratch()
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = AppModel(options: LaunchOptions(arguments: ["-replay", "-countdown", "0"]), defaults: try defaults(), folder: folder)
    let capture = model.capture
    capture.start()
    defer { capture.stop() }
    try #require(await wait { capture.status.wholeBody })
    capture.toggle()
    try #require(await wait { capture.status.frames >= 20 })
    capture.mark()
    try #require(await wait { capture.status.markers == 1 })
    let preview = model.link.sender.begin()
    var finished = false
    let consumer = Task {
        for await _ in preview {}
        finished = true
    }
    defer { consumer.cancel() }
    capture.stop()
    #expect(capture.phase == .saving)
    capture.stop()
    capture.start()
    capture.toggle()
    #expect(capture.phase == .saving)
    try #require(await wait { capture.phase == .idle && capture.saved != nil })
    let entry = try #require(capture.saved)
    #expect(model.entries.map(\.id) == [entry.id])
    let raw = try model.store.load(entry).raw
    #expect(raw.frames.count >= 20)
    #expect(entry.manifest.studio.markers?.count == 1)
    #expect(await wait(1) { finished })
    await model.delete([entry])
    #expect(capture.saved == nil)
}

@MainActor @Test func failedInterruptionWriteCanBeRetriedWithOriginalMetadata() async throws {
    // An ordinary file blocks creation of the capture directory.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data([1]).write(to: folder)
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = AppModel(options: LaunchOptions(arguments: ["-replay", "-countdown", "0"]), defaults: try defaults(), folder: folder)
    let capture = model.capture
    model.settings.performer = "Original"
    capture.start()
    defer { capture.stop() }
    capture.toggle()
    try #require(await wait { capture.status.frames >= 20 })
    capture.stop()
    model.settings.performer = "Another performer"
    try #require(await wait { capture.phase == .saveFailed })
    #expect(!capture.canSaveWithoutVideo)
    capture.retrySave(withoutVideo: true)
    #expect(capture.phase == .saveFailed)
    capture.stop()
    capture.start()
    capture.toggle()
    #expect(capture.phase == .saveFailed && capture.failure != nil && model.entries.isEmpty)
    try FileManager.default.removeItem(at: folder)
    capture.retrySave()
    capture.retrySave()
    capture.stop()
    #expect(capture.phase == .saving)
    try #require(await wait { capture.phase == .idle && capture.saved != nil })
    #expect(model.entries.count == 1 && capture.failure == nil)
    #expect(capture.saved?.manifest.studio.performer == "Original")
}

@MainActor @Test func invalidDefaultBlocksRecordingAndLegacyLabelsCanBeRepaired() async throws {
    let fm = FileManager.default, directory = scratch()
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: directory) }
    let folder = directory.appendingPathComponent("captures")
    try Data([1]).write(to: folder) // Keep the first publication from succeeding.
    let launch = LaunchOptions(arguments: ["-replay", "-countdown", "0"])
    let model = AppModel(options: launch, defaults: try defaults(), folder: folder)
    let invalid = String(repeating: "歩", count: 86), exact = String(repeating: "歩", count: 85) + "A"
    let capture = model.capture
    model.settings.performer = invalid
    capture.start()
    defer { capture.stop() }
    capture.toggle()
    try #require(capture.phase == .idle && capture.pending == nil)
    model.settings.performer = exact
    capture.toggle()
    try #require(await wait { capture.status.frames >= 20 })
    model.settings.performer = invalid
    capture.stop()
    try #require(await wait { capture.phase == .saveFailed })
    let source = try model.recovery.restore()
    #expect(source.options.performer == exact)

    // Simulate a protected take from a build that accepted oversized defaults.
    let movie = directory.appendingPathComponent("reference.mov")
    let bytes = Data("archived video".utf8)
    try bytes.write(to: movie)
    var options = source.options
    options.performer = invalid
    let legacy = PendingTake(id: source.id, recording: source.recording, options: options, movie: movie, date: source.date)
    try model.recovery.clear()
    try #require(try model.recovery.preserve(legacy) == .complete)
    try fm.removeItem(at: movie)
    let reopened = AppModel(options: launch, defaults: try defaults(), folder: folder)
    let next = reopened.capture
    try #require(await wait { next.phase == .saveFailed })
    try #require(next.needsLabelRepair && next.recoveryPerformer == invalid)
    next.retrySave(withoutVideo: true)
    next.retrySave()
    #expect(next.phase == .saveFailed && next.pending?.id == source.id)
    next.recoveryPerformer = exact
    next.retrySave()
    try #require(await wait { next.phase == .saveFailed })
    #expect(next.pending?.options.performer == exact)
    #expect(try reopened.recovery.restore().options == legacy.options)
    try fm.removeItem(at: folder)

    // One write made it to the library before cleanup. A different repair
    // must leave the protected copy and its movie available for another try.
    let repaired = try #require(next.pending)
    let published = try #require(reopened.store.save(repaired, app: AppModel.app, device: reopened.device()).first)
    next.recoveryPerformer = "different"
    next.retrySave()
    try #require(await wait { next.phase == .saveFailed })
    #expect(next.needsLabelRepair && next.recoveryPerformer == "different")
    #expect(next.failure?.contains("different performer label") == true)
    #expect(try reopened.recovery.restore().options == legacy.options)
    #expect(try reopened.store.open(published).data(role: "video") == bytes)
    next.recoveryPerformer = exact
    next.retrySave()
    try #require(await wait { next.phase == .idle && next.saved != nil })
    let entry = try #require(next.saved)
    #expect(reopened.entries.count == 1 && entry.manifest.studio.performer == exact)
    #expect(UUID(uuidString: entry.manifest.captureId) == legacy.id)
    #expect(try reopened.store.load(entry).raw == legacy.recording.raw)
    #expect(try reopened.store.open(entry).data(role: "video") == bytes)
    #expect(try !reopened.recovery.hasPendingTake())
}

enum VideoRecovery: CaseIterable, Sendable {
    case motionOnly, withVideo, discard
}

@MainActor @Test(arguments: VideoRecovery.allCases)
func failedVideoWritePreservesTheOriginalUntilResolved(_ recovery: VideoRecovery) async throws {
    let directory = scratch()
    let folder = directory.appendingPathComponent("captures")
    let movie = directory.appendingPathComponent("reference.mov")
    let manager = FileManager.default
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: directory) }
    // The bundle treats a finished movie as opaque bytes. Exercise its lifetime
    // without invoking a camera or a hardware encoder in the simulator.
    let videoBytes = Data("synthetic reference payload".utf8)
    try videoBytes.write(to: movie)
    try Data([1]).write(to: folder)
    let model = AppModel(options: LaunchOptions(arguments: ["-replay", "-countdown", "0"]), defaults: try defaults(), folder: folder)
    model.settings.performer = "Interrupted"
    model.settings.referenceVideo = true
    let capture = CaptureController(options: model.options, finishVideo: { _ in movie })
    capture.model = model
    capture.start()
    defer { capture.stop() }
    capture.toggle()
    try #require(await wait { capture.status.frames >= 20 })
    capture.stop()
    try #require(await wait { capture.phase == .saveFailed })
    #expect(capture.canSaveWithoutVideo)
    model.settings.performer = "Changed after recording"
    capture.retrySave(withoutVideo: true)
    #expect(capture.phase == .saving)
    capture.discardPending()
    try #require(await wait { capture.phase == .saveFailed })
    #expect(capture.canSaveWithoutVideo && model.entries.isEmpty)
    #expect(try Data(contentsOf: movie) == videoBytes)
    #expect(try Data(contentsOf: folder) == Data([1]))

    if recovery == .discard {
        capture.discardPending()
        #expect(capture.phase == .idle && capture.saved == nil && model.entries.isEmpty)
    } else {
        try manager.removeItem(at: folder)
        capture.retrySave(withoutVideo: recovery == .motionOnly)
        try #require(await wait { capture.phase == .idle && capture.saved != nil })
        let entry = try #require(capture.saved)
        #expect(entry.manifest.studio.performer == "Interrupted")
        #expect(try model.store.load(entry).raw.frames.count >= 20)
        #expect(model.entries.count == 1)
        let bundle = try CaptureBundle.open(entry.url)
        if recovery == .withVideo {
            #expect(entry.hasVideo)
            #expect(try bundle.data(role: "video") == videoBytes)
        } else {
            #expect(!entry.hasVideo && bundle.manifest.file(role: "video") == nil)
            #expect(!manager.fileExists(atPath: entry.url.appendingPathComponent("reference.mov").path))
        }
    }
    #expect(!capture.canSaveWithoutVideo && !manager.fileExists(atPath: movie.path))
}

@MainActor @Test func explicitDiscardReleasesAnUnsavedTake() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data([1]).write(to: folder)
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = AppModel(options: LaunchOptions(arguments: ["-replay", "-countdown", "0"]), defaults: try defaults(), folder: folder)
    let capture = model.capture
    capture.start()
    defer { capture.stop() }
    capture.toggle()
    try #require(await wait { capture.status.frames >= 20 })
    capture.toggle()
    capture.stop()
    capture.discardPending()
    #expect(capture.phase == .saving)
    try #require(await wait { capture.phase == .saveFailed })
    capture.discardPending()
    capture.retrySave()
    #expect(capture.phase == .idle && capture.failure == nil && model.entries.isEmpty)
    #expect(try Data(contentsOf: folder) == Data([1]))
}

@MainActor @Test func cancellingBeforeTheFirstCountdownTickCannotStartAnotherTake() async throws {
    for seconds in [0, 3] {
        let folder = scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = AppModel(options: LaunchOptions(arguments: ["-replay", "-countdown", String(seconds)]),
                             defaults: try defaults(), folder: folder)
        let capture = model.capture
        capture.start()
        defer { capture.stop() }
        capture.toggle()
        #expect(capture.phase == .countdown(seconds))
        capture.stop()
        capture.start()
        try #require(await wait { capture.status.wholeBody })
        #expect(capture.phase == .idle && !capture.status.recording && model.entries.isEmpty)
    }
}

@MainActor @Test func pairingCodesAreCheckedBeforeAMacIsTrusted() throws {
    let link = LinkModel(store: MemorySecretStore(), discoveryEnabled: false)
    #expect(link.macs.isEmpty && !link.canSend)
    #expect(!link.accept(scanned: "not a code") && link.failure != nil && link.macs.isEmpty)
    let code = PairingCode(leafSHA256: String(repeating: "ab", count: 32), token: CompanionLink.randomToken(),
                           expires: Date().addingTimeInterval(200), instance: UUID().uuidString, name: "Test Mac", studio: "neural-motion")
    let text = String(decoding: try code.encoded(), as: UTF8.self)
    #expect(link.accept(scanned: "  \(text)\n") && link.canSend && link.macs.map(\.name) == ["Test Mac"] && link.failure == nil)
    let old = PairingCode(leafSHA256: String(repeating: "cd", count: 32), token: CompanionLink.randomToken(), expires: Date().addingTimeInterval(-5))
    #expect(!link.accept(scanned: String(decoding: try old.encoded(), as: UTF8.self)) && link.macs.count == 1)
    link.stopBrowsing()
    link.revoke(link.macs[0])
    #expect(link.macs.isEmpty && !link.canSend)
}

@MainActor @Test(arguments: VideoRecovery.allCases)
func coldLaunchRestoresTheTakeWithItsOriginalMovieAndSettings(_ recovery: VideoRecovery) async throws {
    let fm = FileManager.default, directory = scratch()
    let folder = directory.appendingPathComponent("captures")
    let movie = directory.appendingPathComponent("reference.mov")
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: directory) }
    let bytes = Data("synthetic reference saved before termination".utf8)
    try bytes.write(to: movie)
    try Data([1]).write(to: folder)
    let options = LaunchOptions(arguments: ["-replay", "-countdown", "0"])
    let model = AppModel(options: options, defaults: try defaults(), folder: folder)
    model.settings.performer = "Recovered"
    model.settings.filterEnabled = true
    model.settings.frameRate = 30
    let capture = CaptureController(options: options, finishVideo: { _ in movie })
    capture.model = model
    capture.start()
    capture.toggle()
    try #require(await wait { capture.status.frames >= 20 })
    capture.mark()
    try #require(await wait { capture.status.markers > 0 })
    capture.stop()
    try #require(await wait { capture.phase == .saveFailed })
    try #require(capture.recoveryCoverage == .complete)
    let original = try model.recovery.restore()
    let archivedMovie = try #require(original.movie)
    #expect(archivedMovie.path != movie.path)
    #expect(try Data(contentsOf: archivedMovie) == bytes)
    #expect(try model.recovery.folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    #if !targetEnvironment(simulator)
    for file in [archivedMovie, archivedMovie.deletingLastPathComponent().appendingPathComponent("raw.bin")] {
        #expect(try file.resourceValues(forKeys: [.fileProtectionKey]).fileProtection == .complete)
    }
    #endif
    try fm.removeItem(at: movie)
    try fm.removeItem(at: folder)
    if recovery == .motionOnly { try fm.removeItem(at: archivedMovie) }
    let relaunched = AppModel(options: options, defaults: try defaults(), folder: folder)
    let next = relaunched.capture
    next.start()
    next.toggle()
    try #require(await wait { next.phase == .saveFailed })
    #expect(next.canSaveWithoutVideo && !next.needsRestore)
    if recovery == .discard {
        next.discardPending()
        #expect(next.phase == .idle && relaunched.entries.isEmpty)
    } else {
        if recovery == .motionOnly {
            #expect(next.movieMissing && next.recoveryCoverage == .motion)
            next.retrySave()
            #expect(next.phase == .saveFailed)
        }
        next.retrySave(withoutVideo: recovery == .motionOnly)
        try #require(await wait { next.phase == .idle && next.saved != nil })
        let saved = try #require(next.saved)
        #expect(saved.manifest.studio.performer == "Recovered" && saved.manifest.studio.filter.enabled)
        #expect(saved.manifest.studio.frameRate == 30 && saved.hasVideo == (recovery == .withVideo))
        #expect(try relaunched.store.load(saved).raw == original.recording.raw)
        #expect(relaunched.entries.count == 1)
        if recovery == .withVideo { #expect(try CaptureBundle.open(saved.url).data(role: "video") == bytes) }
    }
    #expect(try !model.recovery.hasPendingTake())
    #expect(!fm.fileExists(atPath: archivedMovie.path))
}

@MainActor @Test func recoveryUnavailableStillAllowsAnInMemoryRetry() async throws {
    let fm = FileManager.default, directory = scratch()
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: directory) }
    let folder = directory.appendingPathComponent("captures")
    try Data([7]).write(to: folder)
    let model = AppModel(options: LaunchOptions(arguments: ["-replay", "-countdown", "0"]), defaults: try defaults(), folder: folder)
    try Data([8]).write(to: model.recovery.folder)
    let capture = model.capture
    capture.start()
    capture.toggle()
    try #require(await wait { capture.status.frames >= 15 })
    capture.stop()
    try #require(await wait { capture.phase == .saveFailed })
    #expect(capture.recoveryCoverage == .none && capture.recoveryMessage.contains("only in memory"))
    try fm.removeItem(at: folder)
    capture.retrySave()
    try #require(await wait { capture.phase == .idle && capture.saved != nil })
    #expect(try Data(contentsOf: model.recovery.folder) == Data([8]))
}

@MainActor @Test func unreadableRecoveryBlocksRecordingUntilExplicitDiscard() async throws {
    let fm = FileManager.default, directory = scratch()
    let folder = directory.appendingPathComponent("captures")
    defer { try? fm.removeItem(at: directory) }
    let options = LaunchOptions(arguments: ["-replay", "-countdown", "0"])
    let first = AppModel(options: options, defaults: try defaults(), folder: folder)
    let pending = first.recovery.folder.appendingPathComponent("pending")
    try fm.createDirectory(at: pending, withIntermediateDirectories: true)
    let model = AppModel(options: options, defaults: try defaults(), folder: folder)
    let capture = model.capture
    try #require(await wait { capture.needsRestore })
    capture.restoreIfNeeded()
    try #require(await wait { capture.needsRestore })
    capture.start()
    capture.toggle()
    #expect(capture.phase == .saveFailed && fm.fileExists(atPath: pending.path))
    capture.discardPending()
    #expect(capture.phase == .idle && !fm.fileExists(atPath: pending.path))
}

// Synthetic frames exercise the production HEVC writer without a camera.
private func swatch(_ channel: UInt8, time: Double) throws -> CameraImage {
    var buffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA,
                                     [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
    try #require(status == kCVReturnSuccess)
    let pixels = try #require(buffer)
    try #require(CVPixelBufferLockBaseAddress(pixels, []) == kCVReturnSuccess)
    defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
    let base = try #require(CVPixelBufferGetBaseAddress(pixels))
    let rowSize = CVPixelBufferGetBytesPerRow(pixels)
    let value = 0xff00_0000 | (UInt32(channel) * 0x010101)
    for row in 0..<240 {
        base.advanced(by: row * rowSize).assumingMemoryBound(to: UInt32.self).initialize(repeating: value, count: 320)
    }
    return CameraImage(buffer: pixels, time: time)
}

private func submit(_ image: CameraImage, to video: ReferenceVideo) async -> Bool {
    await withCheckedContinuation { continuation in
        video.append(image) { accepted in continuation.resume(returning: accepted) }
    }
}

private func writeSwatch(_ image: CameraImage, to video: ReferenceVideo) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    while !(await submit(image, to: video)) {
        try #require(ContinuousClock.now < deadline, "The encoder did not accept a synthetic frame.")
        try await Task.sleep(for: .milliseconds(10))
    }
}

private func gray(_ image: CGImage) throws -> UInt8 {
    var value: UInt8 = 0
    try withUnsafeMutableBytes(of: &value) { pixel in
        let context = try #require(CGContext(data: pixel.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                             bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(),
                                             bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    }
    return value
}

@Test func moviePreservesPortraitTransformPixelsAndCaptureClock() async throws {
    let video = ReferenceVideo()
    defer { try? FileManager.default.removeItem(at: video.url) }
    let first = try swatch(18, time: 42)
    try await writeSwatch(first, to: video)
    #expect(await submit(first, to: video) == false)
    #expect(await submit(try swatch(80, time: 41.5), to: video) == false)
    #expect(await submit(try swatch(80, time: .nan), to: video) == false)
    try await writeSwatch(try swatch(235, time: 42.5), to: video)
    try await writeSwatch(try swatch(112, time: 42.625), to: video)
    let url = try #require(await video.finish())
    #expect(await submit(first, to: video) == false)
    #expect(await video.finish() == nil)
    video.discard()
    let asset = AVURLAsset(url: url)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    let track = try #require(tracks.first)
    let formats = try await track.load(.formatDescriptions)
    #expect(formats.first?.mediaSubType == .hevc)
    let audio = try await asset.loadTracks(withMediaType: .audio)
    #expect(audio.isEmpty)
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    let dark = try await generator.image(at: .zero)
    let light = try await generator.image(at: CMTime(value: 1, timescale: 2))
    #expect(dark.image.width == 240 && dark.image.height == 320)
    #expect(light.image.width == 240 && light.image.height == 320)
    let delta = light.actualTime.seconds - dark.actualTime.seconds
    let a = try gray(dark.image), b = try gray(light.image)
    #expect(abs(delta - 0.5) < 0.001 && a < 50 && b > 200)
    print("Reference HEVC: portrait \(dark.image.width)x\(dark.image.height), luminance \(a) to \(b), delta \(delta) s.")
}

@Test func switchingToVisionRestartsTheMovieAtTheNewMotionOrigin() async throws {
    let tap = VideoTap()
    let first = ReferenceVideo()
    tap.set(first)
    try await writeSwatch(try swatch(16, time: 42), to: first)
    tap.switchToVision()
    let late = try swatch(32, time: 42.8)
    #expect(!tap.append(late, from: .arkit))
    #expect(!first.append(late))
    let bright = try swatch(230, time: 42.7)
    let deadline = ContinuousClock.now + .seconds(4)
    while true {
        let written = await withCheckedContinuation { (reply: CheckedContinuation<Bool,Never>) in
            tap.append(bright, from: .vision) { reply.resume(returning: $0) }
        }
        if written { break }
        try #require(ContinuousClock.now < deadline)
        try await Task.sleep(for: .milliseconds(10))
    }
    tap.switchToVision()
    let snapshot = tap.take()
    #expect(snapshot.source == .vision)
    let writer = try #require(snapshot.writer)
    defer { try? FileManager.default.removeItem(at: writer.url) }
    #expect(writer !== first)
    #expect(!tap.append(late, from: .vision))
    try await writeSwatch(try swatch(19, time: 43.2), to: writer)
    try await writeSwatch(try swatch(99, time: 43.4), to: writer)
    let movie = try #require(await writer.finish())
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: movie))
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    let start = try await generator.image(at: .zero)
    let later = try await generator.image(at: CMTime(value: 1, timescale: 2))
    #expect(try gray(start.image) > 200)
    #expect(try gray(later.image) < 50)
    let cleanupDeadline = ContinuousClock.now + .seconds(2)
    while FileManager.default.fileExists(atPath: first.url.path) {
        try #require(ContinuousClock.now < cleanupDeadline)
        try await Task.sleep(for: .milliseconds(10))
    }
}

@Test func referenceMovieBoundsItsQueueAndRejectsLateFrames() async throws {
    let image = try swatch(30, time: 8)
    let blocked = DispatchQueue(label: "test.video.capacity")
    let video = ReferenceVideo(target: blocked)
    blocked.suspend()
    #expect(video.append(image))
    #expect(video.append(image))
    for _ in 0..<100 { #expect(!video.append(image)) }
    video.discard()
    #expect(!video.append(image))
    blocked.resume()
    // Queue a marker on the serial target after the writer's discard.
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        blocked.async { done.resume() }
    }
    #expect(await video.finish() == nil)
    #expect(!FileManager.default.fileExists(atPath: video.url.path))

    let empty = ReferenceVideo()
    #expect(await empty.finish() == nil)
    #expect(await submit(image, to: empty) == false)
    #expect(!FileManager.default.fileExists(atPath: empty.url.path))
}

@MainActor @Test func unfinishedReferenceMovieNeedsAnExplicitMotionOnlySave() async throws {
    let folder = scratch(), store = folder.appendingPathComponent("captures")
    defer { try? FileManager.default.removeItem(at: folder) }
    let options = LaunchOptions(arguments: ["-replay", "-countdown", "0"])
    let settings = try defaults()
    let model = AppModel(options: options, defaults: settings, folder: store)
    model.settings.referenceVideo = true
    // A video session that receives no camera buffers cannot produce a movie.
    let capture = CaptureController(options: options, makeVideo: { _ in ReferenceVideo() })
    capture.model = model
    capture.start()
    capture.toggle()
    try #require(await wait { capture.status.frames >= 20 })
    capture.stop()
    try #require(await wait { capture.phase == .saveFailed })
    #expect(capture.movieMissing && capture.recoveryCoverage == .motion && model.entries.isEmpty)
    capture.retrySave()
    #expect(capture.phase == .saveFailed)
    let restored = AppModel(options: options, defaults: settings, folder: store)
    try #require(await wait { restored.capture.movieMissing })
    #expect(restored.entries.isEmpty)
    restored.capture.retrySave(withoutVideo: true)
    try #require(await wait { restored.capture.phase == .idle && restored.entries.count == 1 })
    let saved = try #require(restored.entries.first)
    #expect(!saved.hasVideo && saved.manifest.studio.frameCount >= 20)
    #expect(try !restored.recovery.hasPendingTake())
}
