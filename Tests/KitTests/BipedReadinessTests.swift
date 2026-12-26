import Foundation
import Testing
import simd
@testable import StudioKit

@Suite struct BipedReadinessTests {
    @Test func switchbackAndManualContacts() throws {
        var project = Project()
        let original = try Engine.bipedReadiness(project)
        #expect(original.status == .ready)
        #expect(original.frames == 360 && original.clips == 1)
        #expect(original.leftContactFrames == 79 && original.rightContactFrames == 74)
        #expect(original.leftLandings == 6)
        let cycle = try #require(original.cycle)
        #expect(cycle.clip == 1 && cycle.first == 24 && cycle.next == 78)
        project.steadyFeet = true
        let steady = try Engine.bipedReadiness(project)
        #expect(steady.status == .noContacts && steady.cycle == nil)
        #expect(steady.leftContactFrames == 0 && steady.rightContactFrames == 0)
        #expect(steady.guidance?.contains("Prefer steady feet") == true)
        project.marks = [
            Annotation(first:24,last:28,tag:"",left:true,right:nil),
            Annotation(first:52,last:56,tag:"",left:nil,right:true),
            Annotation(first:78,last:82,tag:"",left:true,right:nil)
        ]
        let marked = try Engine.bipedReadiness(project)
        #expect(marked.status == .ready)
        #expect(marked.cycle == cycle)
        #expect(marked.leftContactFrames == 10 && marked.rightContactFrames == 5)
        #expect(project.steadyFeet)
    }

    @Test func taggedIntervalsDoNotInventLandingsAtCuts() throws {
        var project = Project()
        project.matchTag = "walk"
        project.marks = [Annotation(first:20,last:100,tag:"walk",left:nil,right:nil)]
        let filtered = try Engine.bipedReadiness(project)
        let cycle = try #require(filtered.cycle)
        #expect(cycle.first == 4 && cycle.next == 58)
        #expect(cycle.sourceFirst == 24 && cycle.sourceNext == 78)
        let readyPreview = try Engine.bipedPreview(project)
        #expect(Int(readyPreview.time * 360) == 24)
        project.marks = [
            Annotation(first:20,last:60,tag:"walk",left:nil,right:nil),
            Annotation(first:70,last:100,tag:"walk",left:nil,right:nil)
        ]
        let split = try Engine.bipedReadiness(project)
        #expect(split.leftLandings == 2 && split.clips == 2)
        #expect(split.status == .missingLeftPair)
        let splitPreview = try Engine.bipedPreview(project)
        #expect(Int(splitPreview.time * 360) == 20)
        project.marks = [Annotation(first:24,last:100,tag:"walk",left:nil,right:nil)]
        let partial = try Engine.bipedReadiness(project)
        #expect(partial.leftLandings == 1 && partial.cycle == nil)
    }

    private func take() throws -> BipedReference {
        try Database(project:Project()).bipedReference(Project())
    }

    @Test func sameLandingRulesAsBiped() throws {
        var ref = try take()
        for n in [17,18,150,151] {
            ref.contacts = Array(repeating:0,count:360)
            ref.contacts[24] = 1
            ref.contacts[24+n] = 3 // Right support here is already outside the cycle.
            let expected: BipedReadiness.Status = (18...150).contains(n) ? .missingRightSupport : .outsideDuration
            #expect(try ref.readiness().status == expected)
            ref.contacts[24] = 3 // Simultaneous contact at either endpoint is not between the landings.
            #expect(try ref.readiness().status == expected)
            ref.contacts[24+n/2] = 2
            let result = try ref.readiness()
            #expect(result.status == ((18...150).contains(n) ? .ready : .outsideDuration))
        }
        ref.contacts = Array(repeating:0,count:360)
        ref.contacts[4] = 1
        ref.contacts[18] = 1
        ref.contacts[25] = 2
        ref.contacts[44] = 1
        #expect(try ref.readiness().cycle?.first == 18)
    }

    @Test func plantedRightFootMustLiftAndLandBetweenLeftLandings() throws {
        var ref = try take()
        ref.contacts = Array(repeating:2,count:360)
        ref.contacts[24] = 3
        ref.contacts[78] = 3
        let held = try ref.readiness()
        #expect(held.status == .missingRightSupport && held.cycle == nil)
        ref.contacts[40] = 0
        // Right lands at 41 while left remains planted.
        for i in 24...41 { ref.contacts[i] |= 1 }
        let shared = try ref.readiness()
        #expect(shared.status == .ready && shared.cycle?.first == 24)
    }

    @Test func firstViableStrideSurvivesStaticLeadInAndCuts() throws {
        let walk = try take()
        var ref = walk
        ref.contacts = Array(repeating:0,count:360)
        for i in [24,78,132,186] { ref.contacts[i] = 1 }
        for i in [51,105,159] { ref.contacts[i] = 2 }
        for i in 24..<78 { ref.poses[i] = ref.rest }
        for offset in [78,132] {
            for i in 0...54 { ref.poses[offset+i] = walk.poses[24+i] }
        }
        let source = Array(400..<760)
        for (cuts,first) in [([360],78),([100,360],132)] {
            ref.clipEndExclusive = cuts
            let result = try ref.readiness(sourceRows:source)
            #expect(result.status == .ready && result.leftLandings == 4)
            let cycle = try #require(result.cycle)
            #expect(cycle.first == first && cycle.next == first+54 && cycle.clip == cuts.count)
            #expect(cycle.sourceFirst == first+400 && cycle.sourceNext == first+454)
        }
    }

    @Test func motionMustSurviveBothBundledJointRanges() throws {
        var ref = try take()
        ref.contacts = Array(repeating:0,count:360)
        ref.contacts[24] = 1
        ref.contacts[51] = 2
        ref.contacts[78] = 1
        func set(_ row: inout [Float], _ joint: Int, _ angle: Float) {
            let q = simd_quatf(angle:angle,axis:[1,0,0])
            for k in 0..<4 { row[7 * joint + 3 + k] = q.vector[k] }
        }
        // The final transition lands on frame 78. Keep that pose on the
        // same synthetic curve so this tests clipping without a speed spike.
        for i in 24...78 {
            ref.poses[i] = ref.rest
            // Hip flexion is negated by the axis mapping. This entire swing
            // clips to the same -30 degree lower limit.
            set(&ref.poses[i],5,0.7 + Float(i-24) * 0.003)
        }
        let clipped = try ref.readiness()
        #expect(clipped.status == .limitedMotion)
        #expect((clipped.cycle?.peakHipDifferenceRadians ?? 0) > 0.6)
        for i in 24...78 {
            set(&ref.poses[i],5,0.35)
            // This knee moves in the standard range but stays at zero on the realistic body.
            set(&ref.poses[i],6,-0.01 - Float(i-24) * 0.0005)
        }
        #expect(try ref.readiness().status == .limitedMotion)
        for i in 24...78 { set(&ref.poses[i],6,Float(i-24) * 0.0005) }
        #expect(try ref.readiness().status == .ready)
    }

    @Test func firstCandidateMotionAndMappedRestAxes() throws {
        var ref = try take()
        ref.contacts = Array(repeating:0,count:360)
        ref.contacts[24] = 1
        ref.contacts[51] = 2
        ref.contacts[78] = 1
        for i in 24...78 { ref.poses[i] = ref.rest }
        let still = try ref.readiness()
        #expect(still.status == .limitedMotion)
        #expect(still.cycle?.first == 24)
        #expect(still.cycle?.peakHipDifferenceRadians == 0)
        // Start with a constant parent rotation about Z. The child delta is
        // locally about -Y, which maps to X in the rest frame.
        func set(_ row: inout [Float], _ joint: Int, _ q: simd_quatf) {
            for k in 0..<4 { row[7 * joint + 3 + k] = q.vector[k] }
        }
        set(&ref.rest,0,simd_quatf(angle:.pi/2,axis:[0,0,1]))
        for i in 24...78 {
            set(&ref.poses[i],5,simd_quatf(angle:0.4,axis:[0,-1,0]))
        }
        #expect(try ref.readiness().status == .limitedMotion) // A frozen split stance.
        for i in 24...78 {
            set(&ref.poses[i],5,simd_quatf(angle:0.4 - Float(i-24) * 0.005,axis:[0,-1,0]))
        }
        let turned = try ref.readiness()
        #expect(turned.status == .ready)
        let chosen = try #require(turned.cycle)
        #expect(abs(chosen.peakHipDifferenceRadians - 0.4) < 1e-6)
        set(&ref.poses[25],6,simd_quatf(angle:1.3,axis:[0,-1,0]))
        let jump = try ref.readiness()
        #expect(jump.status == .rapidMotion)
        #expect((jump.cycle?.peakJointRadiansPerSecond ?? 0) > 60)
    }

    @Test func malformedDataNeverClaimsReplay() throws {
        let ref = try take()
        var invalid = ref
        invalid.clipEndExclusive = [80,79,360]
        #expect(throws:StudioError.self) { try invalid.readiness() }
        invalid = ref
        invalid.chains["rightLeg"] = ref.chains["leftLeg"]
        #expect(throws:StudioError.self) { try invalid.readiness() }
        invalid = ref
        invalid.parents[6] = 6
        #expect(throws:StudioError.self) { try invalid.readiness() }
        invalid = ref
        invalid.poses[359][3] = .nan
        #expect(throws:StudioError.self) { try invalid.readiness() }
        invalid = ref
        invalid.contacts[359] = 4
        #expect(throws:StudioError.self) { try invalid.readiness() }
        #expect(throws:StudioError.self) { try BipedReference.checkSize(256 * 1024 * 1024 + 1) }
    }

    @Test func readinessChecksBetweenGuidePhasesAndIntoTheNextLanding() throws {
        // Match the 60-tick reference in Biped's MotionReferenceTests. The guide
        // samples frames 1 and 4, but a 32-pose reset also reads the step at 2.
        let joint: [Float] = [0,0,0,0,0,0,1]
        let rest = Array(repeating: joint, count: 7).flatMap { $0 }
        var ref = BipedReference(names:["root","a","b","c","d","e","f"],parents:[-1,0,1,2,0,4,5],
            chains:["leftLeg":[1,2,3],"rightLeg":[4,5,6]],rest:rest,
            clipEndExclusive:[62],poses:[],contacts:[])
        for i in 0..<62 {
            var row = rest
            let hip = 0.35 * sin(Double(i-1) * .pi / 30)
            row[2] = Float(i) * 0.02
            row[10] = Float(sin(hip/2))
            row[13] = Float(cos(hip/2))
            ref.poses.append(row)
            let left = (1...34).contains(i) || i == 61
            ref.contacts.append((left ? 1 : 0) | ((31...47).contains(i) ? 2 : 0))
        }
        let clean = ref
        #expect(try clean.readiness().status == .ready)
        for spike in [3,61] {
            ref = clean
            ref.poses[spike][17] = Float(sin(0.65))
            ref.poses[spike][20] = Float(cos(0.65))
            let report = try ref.readiness()
            #expect(report.status == .rapidMotion)
            let rejected = try #require(report.cycle)
            #expect(abs(rejected.peakJointRadiansPerSecond - 78) < 1e-5)
            ref.poses += clean.poses
            ref.contacts += clean.contacts
            ref.clipEndExclusive = [62,124]
            let later = try ref.readiness()
            #expect(later.status == .ready)
            #expect(later.cycle?.clip == 2 && later.cycle?.first == 63 && later.cycle?.next == 123)
        }
        ref = clean
        for i in 0..<62 {
            let angle: Double = i < 3 ? 3.13 : -3.13
            ref.poses[i][17] = Float(sin(angle/2))
            ref.poses[i][20] = Float(cos(angle/2))
        }
        let wrapped = try ref.readiness()
        #expect(wrapped.status == .rapidMotion)
        let mapped = try #require(wrapped.cycle)
        #expect(abs(mapped.peakJointRadiansPerSecond - 148 * Double.pi / 3) < 1e-5)
    }

    @Test func cliChecksProjectAndExportAndStrictModePreservesInputs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:dir) }
        let input = dir.appendingPathComponent("take.nmotionproject")
        let output = dir.appendingPathComponent("take.nbref")
        var project = Project()
        for steady in [false,true] {
            project.steadyFeet = steady
            let bytes = try project.encoded()
            try bytes.write(to:input)
            let message = try Engine.run(["biped",input.path,"--out",output.path])
            #expect(message.contains(steady ? "Replay only" : "Stride available"))
            let saved = try Data(contentsOf:output)
            let expected = try Engine.bipedReadiness(project)
            for url in [input,output] {
                let args = ["biped-check",url.path]
                let info = try Engine.run(args)
                #expect(try JSONDecoder().decode(BipedReadiness.self,from:Data(info.utf8)) == expected)
                if steady {
                    #expect(throws:StudioError.self) { try Engine.run(args+["--require-stride"]) }
                } else {
                    #expect(try Engine.run(args+["--require-stride"]) == info)
                }
                #expect(throws:StudioError.self) { try Engine.run(args+["--out",url.path]) }
            }
            #expect(try Data(contentsOf:input) == bytes)
            #expect(try Data(contentsOf:output) == saved)
        }
    }
}
