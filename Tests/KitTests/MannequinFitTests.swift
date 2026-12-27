import Foundation
import Testing
import simd
@testable import StudioKit

@Suite struct MannequinFitTests {
    private static let model: MannequinAsset? = {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App/Mannequin")
        guard let shape = try? Data(contentsOf: folder.appendingPathComponent("mannequin.nbsbody")),
              let paint = try? Data(contentsOf: folder.appendingPathComponent("mannequin.nbsshade"))
        else { return nil }
        return MannequinAsset(body: shape, coatings: paint)
    }()

    @Test func comparisonPanesFollowTheSameCommandArcAcrossSeeks() throws {
        let asset = try #require(Self.model)
        var project = Project()
        project["speed"] = 1.2
        project["turn"] = 28
        let session = MotionCache()
        for tick in [0, 59, 359, 120, 1] {
            let frame = try Engine.stage(project, page: 2, mode: 2,
                                         time: ClipTimeline.time(for: tick, count: 360), session: session, asset: asset)
            #expect(frame.count == 360)
            #expect(frame.titles == ["Classical controller", "Learned controller"])
            let bodies = frame.panes.compactMap(\.mannequin)
            try #require(bodies.count == 2)
            let a = bodies[0], b = bodies[1]
            #expect(a.groundTransform == b.groundTransform)
            #expect(a.floor == b.floor)
            #expect(a.metresPerUnit == b.metresPerUnit)
            // Integrate independently using the heading at the start of each step.
            var position = SIMD2<Double>.zero, heading = 0.0
            for _ in 0..<tick {
                position += SIMD2(sin(heading), cos(heading)) * (1.2 / 60)
                heading += 28 * Double.pi / (180 * 60)
            }
            let g = a.groundTransform
            #expect(simd_distance(SIMD2<Double>(SIMD2(g.x, g.y) * a.metresPerUnit), position) < 0.00001)
            #expect(abs(Double(g.z) - sin(heading)) < 0.00001)
            #expect(abs(Double(g.w) - cos(heading)) < 0.00001)
        }
    }

    private func apply(_ matrix: simd_float4x4, _ v: V3, w: Float = 1) -> V3 {
        let p = matrix * SIMD4(v, w)
        return V3(p.x, p.y, p.z)
    }

    @Test func switchbackTracksEveryJointAndKeepsPanelsTogether() throws {
        let rest = try #require(Self.model).rest
        let clip = try Clip.demo()
        var worstError: Float = 0, smallestDot: Float = 1
        var previous: [V3] = []
        for local in clip.poses {
            var pose = local.world(clip.parents)
            pose.t = pose.t.map { $0 * 0.8 + V3(-0.4, -0.7, 0.3) }
            let maps = try #require(MannequinFit.transforms(names: clip.names, parents: clip.parents,
                                                           pose: pose, rest: rest))
            try #require(maps.count == 18)
            func start(_ i: Int) -> V3 { apply(maps[i], rest[i].0) }
            func end(_ i: Int) -> V3 { apply(maps[i], rest[i].1) }
            for (link, joint) in [(4,13), (5,14), (6,15), (7,16), (8,17), (9,18),
                                  (10,5), (11,6), (12,7), (14,9), (15,10), (16,11)] {
                worstError = max(worstError, simd_distance(start(link), pose.t[joint]))
            }
            for link in [0,1,2,4,5,7,8,10,11,12,14,15,16] {
                worstError = max(worstError, simd_distance(end(link), start(link+1)))
            }
            let directions = maps.map { simd_normalize(apply($0, V3(1,0,0), w: 0)) }
            for (a,b) in zip(previous, directions) { smallestDot = min(smallestDot, simd_dot(a,b)) }
            previous = directions
            worstError = max(worstError, simd_distance(directions[3], pose.q[4].act(V3(0,0,1))))
            for (boot, ankle) in [(12,7), (16,11)] {
                var heading = end(boot) - start(boot)
                heading.y = 0
                worstError = max(worstError, simd_distance(simd_normalize(heading), pose.q[ankle].act(V3(0,0,1))))
            }
        }
        #expect(worstError < 0.00002)
        #expect(smallestDot > 0.95)
    }

    @Test func wholeBodyTurnsKeepTheSameJointFrames() throws {
        let rest = try #require(Self.model).rest
        let clip = try Clip.demo()
        var local = clip.poses[33]
        local.q[4] = Q(angle: 0.45, axis: V3(0,1,0))
        local.q[8] = Q(angle: 0.32, axis: V3(1,0,0))
        let pose = local.world(clip.parents)
        let maps = try #require(MannequinFit.transforms(names: clip.names, parents: clip.parents, pose: pose, rest: rest))
        let turn = Q(angle: 2.8, axis: simd_normalize(V3(0.3,1,-0.2)))
        let moved = Pose(t: pose.t.map { turn.act($0) }, q: pose.q.map { turn * $0 })
        let rotated = try #require(MannequinFit.transforms(names: clip.names, parents: clip.parents, pose: moved, rest: rest))
        for i in maps.indices {
            let point = rest[i].1 + V3(0.02, 0.01, -0.04)
            #expect(simd_distance(turn.act(apply(maps[i], point)), apply(rotated[i], point)) < 0.00002)
        }
        #expect(simd_distance(apply(maps[13], V3(0,1,0), w: 0), apply(maps[12], V3(0,1,0), w: 0)) > 0.1)
    }

    @Test func importedLabelsAndOppositeLeftAxisKeepTheNamedSides() throws {
        let rest = try #require(Self.model).rest
        let clip = try Clip.demo()
        var local = clip.poses[0]
        local.q = Array(repeating: identityQ, count: clip.names.count)
        local.t = local.t.map { $0 * V3(-1,1,1) }
        let pose = local.world(clip.parents)
        let names = ["Hips","Spine","Chest","Neck","Head","LeftUpLeg","LeftLeg","LeftFoot","LeftToeBase",
                     "RightUpLeg","RightLeg","RightFoot","RightToeBase","LeftArm","LeftForeArm","LeftHand",
                     "RightArm","RightForeArm","RightHand"]
        for rig in [names.map { "mixamorig:" + $0 }, names.map { $0 + "_joint" },
                    ["root","spine","centerShoulder","centerHead","topHead","hip.L","knee.L","ankle.L","toe.L",
                     "hip.R","knee.R","ankle.R","toe.R","shoulder.L","elbow.L","wrist.L","shoulder.R","elbow.R","wrist.R"]] {
            let maps = try #require(MannequinFit.transforms(names: rig, parents: clip.parents, pose: pose, rest: rest))
            #expect(apply(maps[4], rest[4].0).x > apply(maps[7], rest[7].0).x)
            #expect(apply(maps[3], V3(1,0,0), w: 0).z > 0)
            #expect(apply(maps[2], V3(0,0,1), w: 0).x < 0)
        }
    }

    @Test func missingToesAndHeadUseAnkleAndChestFrames() throws {
        let rest = try #require(Self.model).rest
        let (clip, _) = try referenceStride(spine: 5, legs: 1.2, arms: 0.8, fingers: true)
        let pose = clip.poses[30].world(clip.parents)
        let maps = try #require(MannequinFit.transforms(names: clip.names, parents: clip.parents, pose: pose, rest: rest))
        for boot in [12,16] {
            let nose = apply(maps[boot+1], rest[boot+1].1)
            let heel = apply(maps[boot], rest[boot].0)
            #expect(nose.z > heel.z)
            #expect(abs(nose.x - heel.x) < 0.001)
        }
        #expect(apply(maps[3], V3(1,0,0), w: 0).z > 0)
    }

    @Test func unsupportedAndDegenerateInputsFallBackToSkeleton() throws {
        let asset = try #require(Self.model)
        let clip = try Clip.demo()
        let pose = clip.poses[0].world(clip.parents)
        func rejected(_ input: Pose, names: [String]? = nil, parents: [Int]? = nil, rest: [(V3,V3)]? = nil) -> Bool {
            MannequinFit.transforms(names: names ?? clip.names, parents: parents ?? clip.parents,
                                    pose: input, rest: rest ?? asset.rest) == nil
        }
        var parents = clip.parents
        parents[14] = 14
        #expect(rejected(pose, parents: parents))
        parents[14] = 12
        #expect(rejected(pose, parents: parents))
        #expect(rejected(pose, names: clip.names.indices.map { "joint" + String($0) }))
        #expect(rejected(pose, rest: Array(asset.rest.dropLast())))
        var collapsed = pose
        collapsed.t[7] = collapsed.t[6]
        #expect(rejected(collapsed))
        var corrupt = pose
        corrupt.q[4] = Q(real: .nan, imag: .zero)
        #expect(rejected(corrupt))
        #expect(rejected(Pose(t: pose.t, q: [])))
    }
}
