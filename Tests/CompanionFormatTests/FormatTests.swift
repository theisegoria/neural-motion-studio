@testable import CompanionFormat
import Foundation
import Testing
import simd

/// A seeded generator, so noise in these tests is the same on every run.
struct SeededRandom {
    var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func unit() -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
    }

    /// A standard normal sample by the Box–Muller transform.
    mutating func gaussian() -> Float {
        let u = max(unit(), 1e-12), v = unit()
        return Float((-2 * log(u)).squareRoot() * cos(2 * Double.pi * v))
    }

    mutating func rotation(_ limit: Float = .pi) -> simd_quatf {
        let axis = SIMD3<Float>(Float(unit()) * 2 - 1, Float(unit()) * 2 - 1, Float(unit()) * 2 - 1) + SIMD3(0.001, 0, 0)
        return simd_quatf(angle: (Float(unit()) * 2 - 1) * limit, axis: simd_normalize(axis))
    }
}

func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("capture-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func rotationAngle(_ a: simd_quatf, _ b: simd_quatf) -> Float {
    2 * acos(min(1, abs(simd_dot(a.vector, b.vector))))
}

@Test func manifestAndBundleRoundTrip() throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("walk.motioncapture")
    let written = try SyntheticWalk.write(StandInBody.skeleton(), to: url)
    let bundle = try CaptureBundle.open(url)
    #expect(bundle.manifest == written.manifest)
    #expect(bundle.manifest.format == "io.github.theisegoria.motioncapture")
    #expect(bundle.manifest.formatVersion == 1)
    #expect(bundle.manifest.captureId == SyntheticWalk.captureId.uuidString)
    #expect(bundle.manifest.createdAt.hasSuffix("Z") && bundle.manifest.created == SyntheticWalk.createdAt)
    #expect(bundle.manifest.files.map(\.path) == ["take.bvh", "arkit-rig.json", "raw.bin", "skeleton.json"])
    #expect(bundle.manifest.files.map(\.role) == ["motion", "rig", "raw", "skeleton"])
    #expect(bundle.manifest.clock == .init(source: "ARFrame.timestamp", unit: "s"))
    let studio = bundle.manifest.studio
    #expect(studio.source == "arkit" && studio.frameRate == 60 && studio.frameCount == 120 && studio.jointCount == 90)
    #expect(studio.filter.enabled == false && studio.twist == nil && studio.restAxes == "world")
    #expect(studio.markers == [SyntheticWalk.markerFrame] && studio.rawRange == [0, 119] && studio.untrackedFrames == 0)
    for file in bundle.manifest.files {
        let data = try Data(contentsOf: url.appendingPathComponent(file.path))
        #expect(data.count == file.bytes && CaptureBundle.sha256(data) == file.sha256)
    }
    #expect(bundle.totalBytes < 2 << 20)
    // A second write of the same inputs gives the same bytes.
    let again = try SyntheticWalk.write(StandInBody.skeleton(), to: folder.appendingPathComponent("again.motioncapture"))
    #expect(again.manifestData == written.manifestData)
    #expect(throws: CaptureError.self) { try SyntheticWalk.write(StandInBody.skeleton(), to: url) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["again.motioncapture", "walk.motioncapture"])
}

@Test func bundleRejectsTamperingAndNewerVersions() throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("walk.motioncapture")
    try SyntheticWalk.write(StandInBody.skeleton(), to: url)
    let manifestURL = url.appendingPathComponent("manifest.json")
    let original = try Data(contentsOf: manifestURL)

    // Unknown fields are ignored.
    var object = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
    object["futureField"] = ["kept": true]
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: manifestURL)
    let extended = try CaptureBundle.open(url)
    #expect(String(decoding: extended.manifestData, as: UTF8.self).contains("futureField"))
    let copy = try extended.copy(to: folder.appendingPathComponent("copy.motioncapture"))
    #expect(try Data(contentsOf: copy.url.appendingPathComponent("manifest.json")) == extended.manifestData)

    // A newer format version is refused with both versions in the message.
    object["formatVersion"] = 2
    try JSONSerialization.data(withJSONObject: object).write(to: manifestURL)
    do {
        _ = try CaptureBundle.open(url)
        Issue.record("A version 2 bundle was accepted.")
    } catch {
        #expect(error.localizedDescription.contains("version 2") && error.localizedDescription.contains("up to version 1"))
    }
    try original.write(to: manifestURL)

    // One changed byte in a payload fails the whole bundle.
    let take = url.appendingPathComponent("take.bvh")
    var bytes = try Data(contentsOf: take)
    bytes[bytes.count / 2] = bytes[bytes.count / 2] == 48 ? 49 : 48
    try bytes.write(to: take)
    do {
        _ = try CaptureBundle.open(url)
        Issue.record("A tampered bundle was accepted.")
    } catch {
        #expect(error.localizedDescription.contains("Hash mismatch for take.bvh"))
    }
    try FileManager.default.removeItem(at: take)
    #expect(throws: CaptureError.self) { try CaptureBundle.open(url) }
}

@Test func rawTakeRoundTrip() throws {
    let walk = try SyntheticWalk.make(StandInBody.skeleton())
    let data = try walk.raw.encoded()
    #expect(data.count == RawTake.headerBytes + 120 * RawTake.recordBytes(jointCount: 91))
    #expect(Array(data.prefix(4)) == Array("MCAP".utf8) && data[16] == 0)
    #expect(try RawTake(data: data) == walk.raw)
    let index = try RawTake.index(data)
    #expect(index.jointCount == 91 && index.timestamps.count == 120 && index.timestamps[1] == walk.raw.frames[1].timestamp)
    #expect(index.flags[SyntheticWalk.markerFrame].contains(.marker) && !index.flags[0].contains(.marker))
    #expect(throws: CaptureError.self) { try RawTake(data: data.dropLast()) }
    var wrong = data
    wrong[4] = 2
    #expect(throws: CaptureError.self) { try RawTake(data: wrong) }
}

@Test func eulerAnglesFollowTheChannelOrder() {
    var random = SeededRandom(seed: 11)
    var samples = (0..<400).map { _ in random.rotation() }
    // Both gimbal poles, where X is a quarter turn.
    for sign: Float in [1, -1] {
        samples.append(simd_quatf(angle: 0.7, axis: SIMD3(0, 0, 1)) * simd_quatf(angle: sign * .pi / 2, axis: SIMD3(1, 0, 0))
                       * simd_quatf(angle: -0.4, axis: SIMD3(0, 1, 0)))
    }
    for q in samples {
        let e = MotionTake.eulerZXY(q)
        // The importer multiplies one axis rotation per channel in the listed order: Z, X, Y.
        let rebuilt = simd_quatf(angle: e.z, axis: SIMD3(0, 0, 1)) * simd_quatf(angle: e.x, axis: SIMD3(1, 0, 0))
            * simd_quatf(angle: e.y, axis: SIMD3(0, 1, 0))
        #expect(rotationAngle(q, rebuilt) < 2e-3)
    }
}

@Test func numbersAreWrittenAsPlainDecimals() {
    func text(_ value: Double, _ decimals: Int) -> String {
        var out = [UInt8]()
        MotionTake.append(value, decimals: decimals, to: &out)
        return String(decoding: out, as: UTF8.self)
    }
    #expect(text(0, 4) == "0" && text(-0.00001, 4) == "0" && text(1, 4) == "1")
    #expect(text(-12.5, 4) == "-12.5" && text(0.016666667, 9) == "0.016666667")
    #expect(text(179.99996, 4) == "180" && text(-0.0499, 2) == "-0.05" && text(123456.78901, 5) == "123456.78901")
}

@Test func takeLimitsFollowTheImporter() {
    // Under two million joint samples, before and after resampling to 60 Hz.
    let arkit = MotionTake.maximumFrames(jointCount: 90, frameRate: 60)
    #expect(arkit * 90 < 2_000_000 && Double(arkit - 1) / 60 * 60 * 90 < 1_999_000 && arkit > 20_000)
    let slow = MotionTake.maximumFrames(jointCount: 17, frameRate: 30)
    #expect(Double(slow - 1) / 30 <= 1200 && Double(slow - 1) / 30 * 60 * 17 < 1_999_000)
    #expect(MotionTake.maximumFrames(jointCount: 17, frameRate: 60) <= 72_000)
    let parts = MotionCapture.parts(frameCount: 50_000, jointCount: 90, frameRate: 60, captureRate: 60)
    #expect(parts.count == 3 && parts.first?.lowerBound == 0 && parts.last?.upperBound == 49_999)
    #expect(zip(parts, parts.dropFirst()).allSatisfy { $0.upperBound + 1 == $1.lowerBound })
    #expect(parts.allSatisfy { $0.count <= arkit && $0.count >= 2 })
    #expect(MotionCapture.parts(frameCount: 600, jointCount: 90, frameRate: 60, captureRate: 60) == [0...599])
}

@Test func recordingSplitsByElapsedTimeWhenTheCameraSlows() throws {
    let uniform = (0...12_000).map { 1_000 + Double($0) / 30 }
    let changing = (0...18_000).map { frame -> Double in
        frame <= 12_000 ? Double(frame) / 60 : 200 + Double(frame - 12_000) / 30
    }
    for times in [uniform, changing] {
        let parts = try MotionCapture.parts(timestamps: times, jointCount: 90, frameRate: 60)
        #expect(parts.count == 2)
        #expect(parts.flatMap { Array($0) } == Array(times.indices))
        for part in parts {
            let span = times[part.upperBound] - times[part.lowerBound]
            let count = Int((span * 60 + 1e-3).rounded(.down)) + 1
            #expect(count >= 2 && count <= MotionTake.maximumFrames(jointCount: 90, frameRate: 60))
        }
    }
    #expect(MotionCapture.parts(frameCount: 12_001, jointCount: 90, frameRate: 60, captureRate: 30).count == 2)
    #expect(throws: CaptureError.self) {
        try MotionCapture.parts(timestamps: [0, 1, 1, 2], jointCount: 90, frameRate: 60)
    }
    #expect(throws: CaptureError.self) {
        try MotionCapture.parts(timestamps: [0, .infinity], jointCount: 90, frameRate: 60)
    }
}

@Test func splitReservesEnoughRawSamplesForTheLastTwoPoses() throws {
    let limit = MotionTake.maximumFrames(jointCount: 90, frameRate: 30)
    let times = (0...limit*2).map { Double($0) / 60 }
    let parts = try MotionCapture.parts(timestamps: times, jointCount: 90, frameRate: 30)
    try #require(parts.count == 2)
    #expect(parts.flatMap { Array($0) } == Array(times.indices))
    #expect(parts.last?.count == 3)
    #expect(parts.allSatisfy { $0.count >= 3 && ($0.count - 1) / 2 + 1 <= limit })
}

@Test func untrackedJointsRestOrAreDropped() throws {
    let skeleton = StandInBody.skeleton()
    var walk = try SyntheticWalk.make(skeleton)
    // Garbage in joints the source does not track must not reach the take.
    var random = SeededRandom(seed: 5)
    for f in walk.raw.frames.indices {
        for j in skeleton.names.indices where SyntheticWalk.untracked(skeleton.names[j]) {
            walk.raw.frames[f].local[j] = simd_float4x4(rotation: random.rotation(), position: SIMD3(1, 2, 3))
        }
    }
    let clean = try MotionCapture.build(try SyntheticWalk.make(skeleton).raw, skeleton: skeleton, options: SyntheticWalk.options())
    let kept = try MotionCapture.build(walk.raw, skeleton: skeleton, options: SyntheticWalk.options())
    #expect(kept.take.names.count == 90 && kept.bvh == clean.bvh)
    #expect(kept.take.everTracked.filter { !$0 }.count == 50)

    var options = SyntheticWalk.options()
    options.dropUntracked = true
    let dropped = try MotionCapture.build(walk.raw, skeleton: skeleton, options: options)
    #expect(dropped.take.names.count == 40 && dropped.studio.jointCount == 40 && dropped.studio.untrackedJoints == "dropped")
    #expect(!dropped.take.names.contains { SyntheticWalk.untracked($0) })
    #expect(dropped.take.names.contains("left_toes_joint") && dropped.take.names.contains("left_hand_joint"))
    for f in [0, 37, 119] {
        let a = kept.take.worldPositions(f), b = dropped.take.worldPositions(f)
        for (j, name) in dropped.take.names.enumerated() {
            #expect(simd_distance(b[j], a[try #require(kept.take.names.firstIndex(of: name))]) < 1e-5)
        }
    }
    let rig = try #require(JSONSerialization.jsonObject(with: dropped.rig) as? [String: Any])
    #expect((rig["joints"] as? [Any])?.count == 40 && rig["version"] as? Int == 2)
}

@Test func untrackedFramesHoldTheLastPose() throws {
    let skeleton = StandInBody.skeleton()
    var walk = try SyntheticWalk.make(skeleton)
    for f in 40..<52 { walk.raw.frames[f].flags.remove(.bodyTracked) }
    let output = try MotionCapture.build(walk.raw, skeleton: skeleton, options: SyntheticWalk.options())
    #expect(output.studio.untrackedFrames == 12 && output.studio.frameCount == 120)
    #expect(output.take.bodyTracked[39] && !output.take.bodyTracked[40] && output.take.bodyTracked[52])
    #expect(output.take.positions[45] == output.take.positions[39] && output.take.rotations[51] == output.take.rotations[39])
    for f in walk.raw.frames.indices { walk.raw.frames[f].flags.remove(.bodyTracked) }
    #expect(throws: CaptureError.self) { try MotionCapture.build(walk.raw, skeleton: skeleton, options: SyntheticWalk.options()) }
}

@Test(arguments: [false, true])
func previewMatchesTrimmedExportWithAnIrregularClock(filtered: Bool) throws {
    let skeleton = StandInBody.skeleton()
    var raw = try SyntheticWalk.make(skeleton).raw
    raw.frames.remove(at: 44)
    var options = SyntheticWalk.options(filter: FilterSettings(enabled: filtered))
    options.range = 30...88
    options.dropUntracked = true
    options.estimatedScale = 1.05
    let preview = try MotionCapture.preview(raw, skeleton: skeleton, options: options)
    let export = try MotionCapture.build(raw, skeleton: skeleton, options: options)
    #expect(preview == export.take)
    #expect(preview.markers == [0])
    #expect(preview.rawRange == 30...88)
    #expect(preview.frameCount == 60 && preview.estimatedScale == 1.05)
    #expect(export.studio.rawRange == [30, 88])
    #expect(export.studio.frameCount == preview.frameCount)
}

@Test func irregularTimestampsAreResampled() throws {
    let skeleton = StandInBody.skeleton()
    let walk = try SyntheticWalk.make(skeleton)
    // Drop every fifth frame, as a busy capture session does.
    var sparse = walk.raw
    sparse.frames = walk.raw.frames.enumerated().filter { $0.offset % 5 != 2 }.map(\.element)
    let full = try MotionCapture.take(walk.raw, skeleton: skeleton, frameRate: 60)
    let filled = try MotionCapture.take(sparse, skeleton: skeleton, frameRate: 60)
    #expect(filled.frameCount == 120)
    var worst: Float = 0
    for f in 0..<120 {
        worst = max(worst, zip(full.worldPositions(f), filled.worldPositions(f)).map { simd_distance($0, $1) }.max() ?? 0)
    }
    // A dropped frame is rebuilt from its neighbours. The worst case on this walk measured
    // 1.9 cm, at the frame where a swing starts and the foot's speed jumps.
    #expect(worst < 0.025)
    let half = try MotionCapture.take(walk.raw, skeleton: skeleton, frameRate: 30)
    #expect(half.frameCount == 60 && half.positions[10] == full.positions[20])
    let trimmed = try MotionCapture.take(walk.raw, skeleton: skeleton, frameRate: 60, range: 30...89)
    #expect(trimmed.frameCount == 60 && trimmed.positions[0] == full.positions[30] && trimmed.rawRange == 30...89)
    #expect(trimmed.markers == [0])
}

// MARK: P0-3 · body tracking that returns no joints

@Test func emptyBodyAnchorsAreDetected() throws {
    let skeleton = StandInBody.skeleton()
    let neutral = MotionSkeleton.model(skeleton.neutralTransforms, parents: skeleton.parents)
    let walk = try SyntheticWalk.make(skeleton)
    func confirmed(_ frames: [[simd_float4x4]]) -> Int? {
        var check = BodyTrackingCheck(neutralModel: neutral)
        return frames.firstIndex { check.add(model: $0) }
    }
    let good = walk.raw.frames.map { MotionSkeleton.model($0.local, parents: skeleton.parents) }
    #expect(confirmed(good) == nil)

    let identity = [simd_float4x4](repeating: matrix_identity_float4x4, count: 91)
    #expect(confirmed([[simd_float4x4]](repeating: identity, count: 60)) == 29)
    #expect(confirmed([[simd_float4x4]](repeating: neutral, count: 60)) == 29)
    var broken = identity
    broken[40].columns.3.x = .nan
    #expect(confirmed([[simd_float4x4]](repeating: broken, count: 60)) == 29)
    // Twenty-nine empty frames are not enough, and one good frame starts the count again.
    #expect(confirmed([[simd_float4x4]](repeating: identity, count: 29) + good) == nil)
    #expect(confirmed([[simd_float4x4]](repeating: identity, count: 29) + [good[7]]
                      + [[simd_float4x4]](repeating: neutral, count: 30)) == 59)
    // Standing still in a real pose is not the bug.
    #expect(confirmed([[simd_float4x4]](repeating: good[45], count: 90)) == nil)
    var check = BodyTrackingCheck(neutralModel: neutral)
    for _ in 0..<29 { _ = check.add(model: identity) }
    check.addMissing()
    #expect(check.add(model: identity) == false && check.run == 1)
}

// MARK: P1-1 · Vision path

/// A posed 17-joint body: rigid pelvis and shoulder girdle, swing on every other bone.
private func visionPose(_ random: inout SeededRandom, lengths: [Float]) -> (world: [SIMD3<Float>], root: simd_float4x4, model: [SIMD3<Float>]) {
    let parents = VisionBody.parents
    var global = [simd_quatf](), points = [SIMD3<Float>]()
    for j in parents.indices {
        let turn = random.rotation(j == 0 ? .pi : 0.9)
        let parent = parents[j] < 0 ? simd_quatf(real: 1, imag: .zero) : global[parents[j]]
        global.append((parent * turn).normalized)
        points.append(parents[j] < 0 ? .zero : points[parents[j]] + parent.act(VisionBody.restDirections[j] * lengths[j]))
    }
    let root = simd_float4x4(rotation: random.rotation(), position: SIMD3(Float(random.unit()), 1, -3))
    return (points.map { (root * simd_float4x4(rotation: simd_quatf(real: 1, imag: .zero), position: $0)).position }, root, points)
}

@Test func visionSolveRecoversBoneDirections() throws {
    var random = SeededRandom(seed: 23)
    let lengths: [Float] = [0, 0.25, 0.27, 0.12, 0.13, 0.19, 0.29, 0.26, 0.19, 0.29, 0.26, 0.1, 0.43, 0.42, 0.1, 0.43, 0.42]
    var frames = [RawTake.Frame](), expected = [[SIMD3<Float>]]()
    for f in 0..<90 {
        let pose = visionPose(&random, lengths: lengths)
        expected.append(pose.world)
        frames.append(VisionBody.frame(timestamp: 5 + Double(f) / 30, flags: [.bodyTracked, .cameraTracking],
                                       root: pose.root, model: pose.model))
    }
    let raw = RawTake(source: .vision, jointCount: 17, frames: frames)
    #expect(try RawTake(data: raw.encoded()) == raw)
    let take = try MotionCapture.take(raw, skeleton: nil, frameRate: 30)
    #expect(take.frameCount == 90 && take.names == VisionBody.names)
    var worstAngle: Float = 0, worstPoint: Float = 0
    for f in 0..<90 {
        let solved = take.worldPositions(f)
        for j in VisionBody.parents.indices.dropFirst() {
            let p = VisionBody.parents[j]
            let a = simd_normalize(solved[j] - solved[p]), b = simd_normalize(expected[f][j] - expected[f][p])
            worstAngle = max(worstAngle, acos(min(1, simd_dot(a, b))))
            worstPoint = max(worstPoint, simd_distance(solved[j], expected[f][j]))
        }
    }
    // Every bone direction comes back within one degree. Here they are far closer.
    #expect(worstAngle < 1 * .pi / 180)
    #expect(worstAngle < 0.002 && worstPoint < 0.002)

    let output = try MotionCapture.build(raw, skeleton: nil, options: MotionCapture.Options(frameRate: 30, performer: "test"))
    #expect(output.studio.twist == "unknown" && output.studio.source == "vision" && output.studio.jointCount == 17)
    #expect(output.rigName == "vision-rig.json" && output.skeleton.names == VisionBody.names)
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let bundle = try MotionCapture.write(raw: raw, rawData: raw.encoded(), skeleton: nil,
                                         options: .init(frameRate: 30), captureId: UUID(), createdAt: Date(),
                                         app: SyntheticWalk.app, device: SyntheticWalk.device,
                                         to: folder.appendingPathComponent("vision.motioncapture"))
    let manifest = try #require(JSONSerialization.jsonObject(with: bundle.manifestData) as? [String: Any])
    #expect((manifest["studio"] as? [String: Any])?["twist"] as? String == "unknown")
}

@Test func visionSolveSurvivesDegenerateInput() {
    // All joints on one point gives no direction to solve. The result must stay finite.
    let solved = VisionBody.solve([SIMD3<Float>](repeating: SIMD3(1, 1, 1), count: 17))
    #expect(solved.allSatisfy { $0.vector.x.isFinite && abs(simd_length($0.vector) - 1) < 1e-3 })
    // A bone seen exactly opposite its rest direction turns half a circle.
    let turned = VisionBody.arc(from: SIMD3(0, 1, 0), to: SIMD3(0, -1, 0))
    #expect(simd_distance(turned.act(SIMD3(0, 1, 0)), SIMD3(0, -1, 0)) < 1e-5)
}

// MARK: P1-2 · One Euro filter

@Test func filterReducesNoiseOnTheFixture() throws {
    let skeleton = StandInBody.skeleton()
    let clean = try MotionCapture.take(try SyntheticWalk.make(skeleton).raw, skeleton: skeleton, frameRate: 60)
    // Gaussian noise with a standard deviation of 1 cm: on the root position directly, and on
    // each joint as a small turn that moves a point 10 cm away by 1 cm.
    var random = SeededRandom(seed: 2026)
    var noisy = clean
    for f in 0..<clean.frameCount {
        noisy.positions[f] += SIMD3(random.gaussian(), random.gaussian(), random.gaussian()) * 0.01
        for j in clean.names.indices {
            let turn = SIMD3(random.gaussian(), random.gaussian(), random.gaussian()) * 0.1
            let size = simd_length(turn)
            if size > 1e-9 { noisy.rotations[f][j] = (clean.rotations[f][j] * simd_quatf(angle: size, axis: turn / size)).normalized }
        }
    }
    func error(_ take: MotionTake) -> Float {
        var sum: Float = 0
        for f in 0..<clean.frameCount {
            sum += zip(take.worldPositions(f), clean.worldPositions(f)).map { simd_distance($0, $1) }.reduce(0, +)
        }
        return sum / Float(clean.frameCount * clean.names.count)
    }
    let settings = FilterSettings(enabled: true)
    let raw = error(noisy), filtered = error(noisy.filtered(settings))
    #expect(filtered < raw)
    // The saving on this walk is large, and the filter costs the clean take little.
    #expect(filtered < raw * 0.75)
    #expect(error(clean.filtered(settings)) < raw * 0.5)
    #expect(noisy.filtered(settings).positions[0] == noisy.positions[0])
    #expect(clean.filtered(FilterSettings(enabled: true, minCutoff: 0)) == clean)

    var options = SyntheticWalk.options(filter: settings)
    options.notes = nil
    let output = try MotionCapture.build(try SyntheticWalk.make(skeleton).raw, skeleton: skeleton, options: options)
    #expect(output.studio.filter == settings)
    let plain = try MotionCapture.build(try SyntheticWalk.make(skeleton).raw, skeleton: skeleton, options: SyntheticWalk.options())
    #expect(output.bvh != plain.bvh)
}
