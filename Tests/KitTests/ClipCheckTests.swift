import Foundation
import simd
import Testing
@testable import StudioKit

/// A standing figure that swings its arms, hops once and can carry one fault.
private struct Figure {
    var rate = 60
    var seconds = 2.0
    var jump: (frame: Int, degrees: Double)?
    /// Travel in cm/s after the hop, with both feet planted.
    var slide = 0.0
    var pop: (frame: Int, cm: Double)?
    /// Extra height reached smoothly at the last frame.
    var rise = 0.0
    var stillArm = false
    /// The frame time as written, when a tool rounds it.
    var header: String?

    var frames: Int { Int(seconds*Double(rate))+1 }

    func bvh() -> Data {
        var lines = ["HIERARCHY","ROOT Hips { OFFSET 0 0 0 CHANNELS 6 Xposition Yposition Zposition Zrotation Xrotation Yrotation",
            "JOINT Spine { OFFSET 0 20 0 CHANNELS 0",
            "JOINT LeftArm { OFFSET 20 20 0 CHANNELS 3 Zrotation Xrotation Yrotation JOINT LeftHand { OFFSET 0 -50 0 CHANNELS 0 } }",
            "JOINT RightArm { OFFSET -20 20 0 CHANNELS 3 Zrotation Xrotation Yrotation JOINT RightHand { OFFSET 0 -50 0 CHANNELS 0 } } }"]
        for (side,x) in [("Left",10),("Right",-10)] {
            lines.append("JOINT \(side)Thigh { OFFSET \(x) 0 0 CHANNELS 0 JOINT \(side)Shin { OFFSET 0 -45 0 CHANNELS 0 JOINT \(side)Foot { OFFSET 0 -45 0 CHANNELS 0 } } }")
        }
        lines += ["}","MOTION","Frames: \(frames)","Frame Time: \(header ?? String(1/Double(rate)))"]
        for f in 0..<frames {
            let t = Double(f)/Double(rate), u = t/seconds
            // In the air from 0.8 s to 1.2 s.
            let air = t > 0.8 && t < 1.2 ? sin((t-0.8)/0.4 * .pi)*25 : 0
            var y = 90+air+rise*max(0,(u-0.75)*4)
            if let pop, pop.frame == f { y += pop.cm }
            let z = max(0,t-1)*slide
            var arm = stillArm ? 0 : 25*sin(2 * .pi*u)
            if let jump, f >= jump.frame { arm += jump.degrees }
            lines.append("0 \(y) \(z) 0 0 0 0 \(arm) 0 0 \(-25*sin(2 * .pi*u)) 0")
        }
        return Data(lines.joined(separator:"\n").utf8)
    }
}

private final class Folder {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("check-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false)
    }
    deinit { try? FileManager.default.removeItem(at:url) }
    func add(_ name: String,_ data: Data) throws {
        let file = url.appendingPathComponent(name)
        try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
        try data.write(to:file)
    }
}

private func check(_ figure: Figure, limits: ClipCheck.Limits = .init()) throws -> ClipCheck.Row {
    let folder = try Folder()
    try folder.add("Clip.bvh",figure.bvh())
    let report = try ClipCheck.run(folder.url,limits:limits)
    #expect(report.rows.count == 1)
    return report.rows[0]
}

@Test func cleanClipsAreNotFlagged() throws {
    var loops = ClipCheck.Limits()
    loops.loops = ["Clip"]
    for rate in [30,60,120] {
        let row = try check(Figure(rate:rate),limits:loops)
        #expect(row.findings == [] && row.error == nil && row.isLoop)
        #expect(row.frames == 121 && row.feet.count == 2)
        for foot in row.feet {
            #expect(foot.plantedPercent > 60)
            #expect(try #require(foot.slideCmPerSecond) < 0.01)
        }
        #expect(try #require(row.loopGapCm).value < 0.01)
    }
}

@Test(arguments: [30,60]) func jointJumpIsReadFromTheFilesOwnKeys(rate: Int) throws {
    let row = try check(Figure(rate:rate,jump:(rate/2,175)))
    let finding = try #require(row.findings.first)
    #expect(row.findings.count == 1)
    #expect(finding.check == .jointJump && finding.joint == "LeftArm" && finding.frame == 30)
    // The arm also swings by up to 3° between keys.
    #expect(abs(try #require(finding.value)-175) < 3)
}

@Test(arguments: [(24,"0.041666",25,63),(120,"0.0083333",67,34),(120,"0.008333",68,34),(120,"0.00833333",7,4),(60,"0.016667",90,90)])
func jumpIsNamedAtTheFirstFrameThatShowsIt(rate: Int, header: String, key: Int, frame: Int) throws {
    let row = try check(Figure(rate:rate,jump:(key,175),header:header))
    #expect(row.findings.map(\.check) == [.jointJump] && row.findings[0].frame == frame)
}

@Test func plantedSlideIsFoundInItsOwnInterval() throws {
    let row = try check(Figure(slide:5))
    #expect(row.findings.map(\.check) == [.footSlide,.footSlide])
    #expect(row.findings.map(\.joint) == ["LeftFoot","RightFoot"])
    for finding in row.findings {
        #expect(abs(try #require(finding.value)-5) < 0.05)
        // Landing is at frame 72.
        #expect((66...74).contains(finding.frame))
    }
    // A foot that slides faster than the detector's limit is not planted. The share shows it.
    let fast = try check(Figure(slide:120))
    #expect(fast.feet[0].plantedPercent < row.feet[0].plantedPercent-20)
}

@Test(arguments: [30,60]) func oneFrameRootPopIsFound(rate: Int) throws {
    let row = try check(Figure(rate:rate,pop:(rate*3/2,10)))
    #expect(row.findings.map(\.check) == [.rootPop])
    #expect(row.findings[0].joint == "Hips" && row.findings[0].frame == 90)
    #expect(abs(try #require(row.findings[0].value)-10) < 0.01)
}

@Test func loopGapIsFlaggedOnlyForLoops() throws {
    let figure = Figure(rise:10)
    let plain = try check(figure)
    #expect(!plain.findings.contains { $0.check == .loopGap })
    #expect(abs(try #require(plain.loopGapCm).value-10) < 0.01)
    var limits = ClipCheck.Limits()
    limits.loops = ["Cl*"]
    let loop = try check(figure,limits:limits)
    let gap = try #require(loop.findings.first { $0.check == .loopGap })
    #expect(gap.joint == "Hips" && gap.frame == 120)
    #expect(!loop.findings.contains { $0.check == .loopAngle })
}

@Test func frozenJointNeedsClipsToCompareWith() throws {
    let folder = try Folder()
    for i in 1...3 { try folder.add("Move\(i).bvh",Figure(seconds:1+Double(i)*0.5).bvh()) }
    #expect(try ClipCheck.run(folder.url).passed)
    try folder.add("Still.bvh",Figure(stillArm:true).bvh())
    let report = try ClipCheck.run(folder.url)
    #expect(report.flagged == 1)
    let row = try #require(report.rows.first { $0.file == "Still.bvh" })
    #expect(row.findings == [ClipCheck.Finding(check:.frozenJoint,joint:"LeftArm",frame:0,value:nil,limit:nil)])
    #expect(try check(Figure(stillArm:true)).findings.isEmpty)
}

@Test func unreadableFilesAreRowsAndReportsAreIdentical() throws {
    let folder = try Folder()
    try folder.add("b/Good.bvh",Figure().bvh())
    try folder.add("Broken.glb",Data("glTF but not really".utf8))
    try folder.add("Cut.bvh",Figure().bvh().dropLast(200))
    try folder.add("Notes.txt",Data("not a clip".utf8))
    try folder.add(".hidden.bvh",Data())
    let first = ClipCheck.command([folder.url.path,"--json"]), second = ClipCheck.command([folder.url.path,"--json"])
    #expect(first.code == 1 && first.error == nil)
    #expect(first.output == second.output)
    #expect(!first.output.contains(folder.url.lastPathComponent) && !first.output.contains(NSTemporaryDirectory()))
    let report = try JSONDecoder().decode(ClipCheck.Report.self,from:Data(first.output.utf8))
    #expect(report.rows.map(\.file) == ["Broken.glb","Cut.bvh","b/Good.bvh"])
    #expect(report.failed == 2 && report.flagged == 0)
    #expect(report.rows.map { $0.error == nil } == [false,false,true])
    #expect(ClipCheck.command([folder.url.path]).output == ClipCheck.command([folder.url.path]).output)
}

@Test func unreadableSubfolderIsARow() throws {
    let folder = try Folder(), manager = FileManager.default
    try folder.add("Good.bvh",Figure().bvh())
    try folder.add("Private/Hidden.bvh",Figure().bvh())
    let closed = folder.url.appendingPathComponent("Private").path
    try manager.setAttributes([.posixPermissions:0],ofItemAtPath:closed)
    defer { try? manager.setAttributes([.posixPermissions:0o755],ofItemAtPath:closed) }
    let result = ClipCheck.command([folder.url.path,"--json"])
    #expect(result.code == 1)
    let report = try JSONDecoder().decode(ClipCheck.Report.self,from:Data(result.output.utf8))
    #expect(report.failed == 1 && report.rows.count == 2)
    #expect(report.rows.contains { $0.file == "Private" && $0.error != nil })
}

@Test func reportLimitsWorkAsALimitsFile() throws {
    var limits = ClipCheck.Limits()
    limits.jointJumpDegrees = nil; limits.loops = ["Walk*"]
    #expect(try ClipCheck.Limits(data:JSONEncoder().encode(limits)) == limits)
}

@Test func checkCommandUsesItsExitCodes() throws {
    let folder = try Folder(), work = try Folder()
    try folder.add("Clip.bvh",Figure(slide:5).bvh())
    let out = work.url.appendingPathComponent("report"), limits = work.url.appendingPathComponent("limits.json")
    #expect(ClipCheck.command([folder.url.path,"--out",out.path]).code == 1)
    #expect(try FileManager.default.contentsOfDirectory(atPath:out.path).sorted() == ["report.json","report.txt"])
    // Refused before the work, without touching the first report.
    #expect(ClipCheck.command([folder.url.path,"--out",out.path]).code == 64)
    try Data(#"{"footSlideCmPerSecond":6,"loops":["Other"]}"#.utf8).write(to:limits)
    #expect(ClipCheck.command([folder.url.path,"--limits",limits.path]).code == 0)
    try Data(#"{"footSlideCmPerSecond":null}"#.utf8).write(to:limits)
    #expect(ClipCheck.command([folder.url.path,"--limits",limits.path]).code == 0)
    for bad in [#"{"footSlide":6}"#,#"{"frozenJoints":1}"#,#"{"rootPopCm":-1}"#,"[]"] {
        try Data(bad.utf8).write(to:limits)
        #expect(ClipCheck.command([folder.url.path,"--limits",limits.path]).code == 64)
    }
    for bad in [[],["--json"],[work.url.appendingPathComponent("missing").path],[folder.url.path,"--fast"],
                [folder.url.path,"--limits"],[folder.url.path,folder.url.path]] {
        #expect(ClipCheck.command(bad).code == 64)
    }
}
