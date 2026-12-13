import CMotion
import Foundation
import Testing
import simd
@testable import StudioKit

private func rows(_ count: Int, width: Int, seed initial: UInt64, scale: [Float]? = nil) -> [[Float]] {
    var state = initial
    func next() -> Float {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Float(state >> 40)/8_388_608-1
    }
    return (0..<count).map { _ in (0..<width).map { j in next()*(scale?[j] ?? 1) } }
}

@Test func conditionedRegressorCentersOutputsAndScalesFeatures() throws {
    let x = rows(240,width:6,seed:9)
    let y = x.map { [sin(2*$0[0])+0.5*$0[1],0.37,-$0[2]*$0[3]] }
    let net = try Regressor.conditioned(x,y,observedCount:180,seed:441)
    #expect(net.widths == [6,96,3] && net.layers.map(\.count) == [7*96,97*3])
    #expect(try Regressor.conditioned(x,y,observedCount:180,seed:441).layers == net.layers)
    #expect(try Regressor.conditioned(x,y,observedCount:180,seed:442).layers != net.layers)
    // In-sample fit of the nonlinear column, against predicting its mean.
    let average = y.reduce(Float(0)) { $0+$1[0] }/Float(y.count)
    var residual: Float = 0, spread: Float = 0
    for (input,expected) in zip(x,y) {
        residual += (net(input)[0]-expected[0])*(net(input)[0]-expected[0])
        spread += (expected[0]-average)*(expected[0]-average)
    }
    print("Conditioned fit explains \(1-residual/spread) of the variance of a nonlinear column")
    #expect(residual < 0.25*spread)

    // A constant target column has no regularized weight, so it survives requests far outside the data.
    var constant: Float = 0
    for input in rows(40,width:6,seed:10,scale:[Float](repeating:60,count:6)) { constant = max(constant,abs(net(input)[1]-0.37)) }
    // The original fit regularizes its intercept and drifts on the same requests.
    let plain = Regressor(x:x,y:y,hidden:[96],seed:441,ridge:0.02)
    var drift: Float = 0
    for input in rows(40,width:6,seed:10,scale:[Float](repeating:60,count:6)) { drift = max(drift,abs(plain(input)[1]-0.37)) }
    print("Constant output on far requests: conditioned \(constant), original \(drift)")
    #expect(constant < 1e-5)

    // Feature units do not matter: the spread of each column is folded into the first layer.
    let gain: [Float] = [1,400,1,0.5,1,25]
    let scaled = x.map { row in zip(row,gain).map { $0*$1 } }
    let other = try Regressor.conditioned(scaled,y,observedCount:180,seed:441)
    var units: Float = 0
    for (a,b) in zip(x,scaled) { for (u,v) in zip(net(a),other(b)) { units = max(units,abs(u-v)) } }
    print("Largest output change after rescaling feature columns: \(units)")
    #expect(units < 2e-3)

    // A column that never varies in the source rows is ignored, including later.
    var still = x
    for i in still.indices { still[i][4] = 3 }
    let ignoring = try Regressor.conditioned(still,y,observedCount:180,seed:441)
    var probe = still[5]
    let before = ignoring(probe)
    probe[4] = -50
    #expect(ignoring(probe) == before)

    #expect(throws:StudioError.self) { try Regressor.conditioned(x,y,observedCount:0,seed:1) }
    #expect(throws:StudioError.self) { try Regressor.conditioned(x,y,observedCount:241,seed:1) }
    #expect(throws:StudioError.self) { try Regressor.conditioned(x,Array(y.dropLast()),observedCount:10,seed:1) }
    var broken = x
    broken[3][1] = .nan
    #expect(throws:StudioError.self) { try Regressor.conditioned(broken,y,observedCount:180,seed:1) }
}

@Test func conditionedModelKeepsTheLayoutAndThePortableReader() throws {
    let project = Project()
    let db = try Database(project:project)
    let original = try MotionModel(db), conditioned = try MotionModel(db,conditioned:true)
    for (a,b) in [(original.projector,conditioned.projector),(original.stepper,conditioned.stepper),
                  (original.decompressor,conditioned.decompressor)] {
        #expect(a.widths == b.widths && a.layers.map(\.count) == b.layers.map(\.count) && a.layers != b.layers)
    }
    let packed = db.pack(model:conditioned)
    #expect(packed.count == db.pack(model:original).count)
    #expect(db.pack(model:try MotionModel(db,conditioned:true)) == packed)

    // The C99 reader evaluates the conditioned networks without knowing how they were fit.
    var peak: Float = 0
    packed.withUnsafeBytes { bytes in
        var net = nmotion()
        #expect(nmotion_open(&net,bytes.baseAddress,bytes.count) == 1)
        var out = [Float](repeating:0,count:7*db.clip.names.count)
        for f in stride(from:0,to:db.features.count,by:9) {
            #expect(nmotion_predict(&net,db.standardized[f],0,&out) == 1)
            for (a,b) in zip(conditioned.predict(db.standardized[f],steps:0).vector,out) { peak = max(peak,abs(a-b)) }
        }
    }
    #expect(peak < 1e-5)

    // Fixed bind offsets are constant targets. They stay rigid on a request outside the clip.
    var request = project
    request["speed"] = 3; request["turn"] = 100
    let far = db.query(frame:40,project:request).map { $0*3 }
    func stretch(_ model: MotionModel) -> Float {
        let pose = model.predict(far,steps:0)
        return (1..<pose.t.count).map { simd_distance(pose.t[$0],db.clip.poses[0].t[$0]) }.max()!
    }
    print("Bind offset error on a far request: conditioned \(stretch(conditioned)) m, original \(stretch(original)) m, C difference \(peak)")
    #expect(stretch(conditioned) < 1e-4)

    func scores(_ p: Project,_ model: MotionModel) throws -> [String:Double] {
        try JSONDecoder().decode([String:Double].self,from:Data(db.compare(p,model).utf8))
    }
    var chosen = project
    chosen.conditionedFit = true
    let a = try scores(project,original), b = try scores(chosen,conditioned)
    #expect(a["conditionedFit"] == nil && b["conditionedFit"] == 1)
    #expect(a["learnedBytes"] == b["learnedBytes"])
    for key in a.keys.sorted() where key.hasPrefix("learned") || key.hasPrefix("heldOut") {
        print("Sample \(key): original \(a[key]!), conditioned \(b[key] ?? .nan)")
    }
    #expect(try #require(b["heldOutPoseMeanMeters"]).isFinite)
}

@Test func conditionedFitIsAnOptionalReversibleSetting() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:dir) }
    func path(_ name: String) -> String { dir.appendingPathComponent(name).path }
    let original = try Project().encoded()
    #expect(!String(decoding:original,as:UTF8.self).contains("conditionedFit"))
    try original.write(to:URL(fileURLWithPath:path("Plain.nmotionproject")))
    _ = try Engine.run(["fit-mode",path("Plain.nmotionproject"),"--conditioned","--out",path("Fit.nmotionproject")])
    let chosen = try Project.read(Data(contentsOf:URL(fileURLWithPath:path("Fit.nmotionproject"))))
    #expect(chosen.conditionedFit && chosen.values["conditionedFit"] == 1)
    #expect(throws:(any Error).self) {
        try Engine.run(["fit-mode",path("Plain.nmotionproject"),"--conditioned","--out",path("Fit.nmotionproject")])
    }
    _ = try Engine.run(["fit-mode",path("Fit.nmotionproject"),"--original","--out",path("Back.nmotionproject")])
    #expect(try Data(contentsOf:URL(fileURLWithPath:path("Back.nmotionproject"))) == original)
    var invalid = chosen
    invalid.values["conditionedFit"] = 0.5
    #expect(throws:StudioError.self) { try Project.read(invalid.encoded()) }

    // The stored setting and the command-line switch select the same networks.
    _ = try Engine.run(["train",path("Plain.nmotionproject"),"--out",path("Plain.nmotion")])
    _ = try Engine.run(["train",path("Plain.nmotionproject"),"--out",path("Switch.nmotion"),"--conditioned"])
    _ = try Engine.run(["train",path("Fit.nmotionproject"),"--out",path("Stored.nmotion")])
    let plain = try Data(contentsOf:URL(fileURLWithPath:path("Plain.nmotion")))
    let stored = try Data(contentsOf:URL(fileURLWithPath:path("Stored.nmotion")))
    #expect(try Data(contentsOf:URL(fileURLWithPath:path("Switch.nmotion"))) == stored)
    #expect(stored != plain && stored.count == plain.count)
    // The database export does not depend on the training method.
    _ = try Engine.run(["features",path("Plain.nmotionproject"),"--out",path("Plain.nmotiondb")])
    _ = try Engine.run(["features",path("Fit.nmotionproject"),"--out",path("Fit.nmotiondb")])
    #expect(try Data(contentsOf:URL(fileURLWithPath:path("Plain.nmotiondb"))) == Data(contentsOf:URL(fileURLWithPath:path("Fit.nmotiondb"))))
    _ = try Engine.run(["networks",path("Fit.nmotionproject"),"--out",path("Networks")])
    for name in ["projector","stepper","decompressor"] {
        for ext in ["json","onnx","mlmodel"] {
            #expect(try !Data(contentsOf:URL(fileURLWithPath:path("Networks/\(name).\(ext)"))).isEmpty)
        }
    }
    #expect(throws:StudioError.self) { try Engine.run(["holdout","--confirmation","extra"]) }
    #expect(throws:StudioError.self) { try Engine.run(["holdout","--conditioned"]) }
}

private let fullStudy = ProcessInfo.processInfo.environment["MOTION_HOLDOUT_FULL"] == "1"

/// Unseen straight, cadence and turning takes on both synthetic rigs.
@Test(.enabled(if:fullStudy))
func conditionedFitConfirmationStudy() throws {
    for target in [false,true] {
        let original = try MotionHoldout.generatedRun(target:target,confirmation:true)
        let conditioned = try MotionHoldout.generatedRun(target:target,conditioned:true,confirmation:true)
        #expect(original.audit.fitMethod == nil && conditioned.audit.fitMethod == "conditioned")
        // The method changes the networks only. Rows, normalization and the database stay fixed.
        #expect(original.audit.databaseSHA256 == conditioned.audit.databaseSHA256)
        #expect(original.audit.trainingRowsSHA256 == conditioned.audit.trainingRowsSHA256)
        #expect(original.audit.normalizationSHA256 == conditioned.audit.normalizationSHA256)
        #expect(original.audit.learnedSHA256 != conditioned.audit.learnedSHA256)
        #expect(conditioned.takes.count == 8 && conditioned.playback.allSatisfy { $0.completedTicks == 360 })
        var before = 0.0, after = 0.0
        for (a,b) in zip(original.takes,conditioned.takes) {
            #expect(a.take.posesSHA256 == b.take.posesSHA256)
            #expect(b.predictions.cNearestRowDisagreements == 0 && b.predictions.cMaxLearnedComponentDifference < 1e-5)
            #expect(a.predictions.nearest.meanJointMeters == b.predictions.nearest.meanJointMeters)
            // Zero-step reconstruction improved on every take when measured.
            #expect(b.predictions.learned.meanJointMeters < a.predictions.learned.meanJointMeters)
            before += a.predictions.learned.meanJointMeters; after += b.predictions.learned.meanJointMeters
        }
        print("Confirmation \(conditioned.rig): mean learned joint error \(before/8*1000) mm original, \(after/8*1000) mm conditioned")
        // The measured sums were 9% of the original on both rigs.
        #expect(after < 0.3*before)
    }
}
