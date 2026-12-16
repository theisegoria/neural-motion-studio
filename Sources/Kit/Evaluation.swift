import Foundation
import simd

extension Database {
    /// Replays the same frame-indexed steering request on both paths. Contact windows come
    /// from the source timeline to prevent a controller from hiding errors by lifting a foot.
    func compare(_ p: Project, _ model: MotionModel) throws -> String {
        let withheld = Array(stride(from:6,to:features.count,by:7))
        guard !withheld.isEmpty else { throw StudioError("Evaluation requires at least seven frames.") }
        var error: Double = 0
        for f in withheld {
            let pose = model.predict(standardized[f],steps:0).world(clip.parents)
            let target = Pose.from(vector(f)).world(clip.parents)
            for j in pose.t.indices { error += Double(simd_distance(pose.t[j],target.t[j])) }
        }
        let count = min(features.count,600)
        var result: [String:Double] = [
            "heldOutPoseMeanMeters":error/Double(withheld.count*clip.names.count),
            "heldOutFrames":Double(withheld.count), "comparisonFrames":Double(count),
            "databaseBytes":Double(pack(model:nil).count), "learnedBytes":Double(pack(model:model).count)
        ]
        if p.conditionedFit { result["conditionedFit"] = 1 }
        if p.guideStance {
            result["guideStance"] = 1
            result["guideLeftIntervals"] = Double(stanceGuide.spans[0])
            result["guideRightIntervals"] = Double(stanceGuide.spans[1])
            var eligible = 0
            for f in 0..<count {
                var x = features[f]
                if guide(&x,at:f) { eligible += 1 }
            }
            result["guideEligibleFrames"] = Double(eligible)
        }
        if let cleanup {
            result["sourceContactPairs"] = Double(cleanup.contactPairs)
            result["sourceUnreachableFrames"] = Double(cleanup.unreachableFrames.count)
            result["sourceBeforeMetersPerSecond"] = cleanup.beforeMetersPerSecond
            result["sourceAfterMetersPerSecond"] = cleanup.afterMetersPerSecond
            result["sourceRootDropMeters"] = cleanup.maximumRootDropMeters
            result["sourceSupportAdjustmentMeters"] = cleanup.maximumSupportAdjustmentMeters
            result["sourceSpatialSlipMetersPerSecond"] = cleanup.afterSpatialMetersPerSecond
        }
        if let retarget {
            result["targetLegScale"] = Double(retarget.legScale)
            result["targetPlantSlipMetersPerSecond"] = retarget.plants?.afterMetersPerSecond
            result["targetSpatialSlipMetersPerSecond"] = retarget.plants?.afterSpatialMetersPerSecond
            result["targetSupportAdjustmentMeters"] = retarget.plants?.maximumSupportAdjustmentMeters
            result["targetHandP95Meters"] = retarget.handP95Meters.map(Double.init)
            result["targetUnreachableHands"] = Double(retarget.unreachableHands)
        }
        var unguided = p
        unguided.guideStance = false
        for path in ["database","learned"] {
            var slip = 0.0, windows = 0, position = 0.0, heading = 0.0, jump = 0.0
            var previous: Pose?
            var baselineSlip = 0.0, baselinePrevious: Pose?
            var seconds = 0.0
            let clock = ContinuousClock()
            for f in 0..<count {
                try Task.checkCancellation()
                let start = clock.now
                let output = sample(frame:f,project:p,model:path == "learned" ? model : nil)
                let elapsed = (clock.now-start).components
                seconds += Double(elapsed.seconds) + Double(elapsed.attoseconds) * 1e-18
                let measured = output.features
                let requested = query(frame:f,project:p)
                for i in [15,17,19] {
                    let x = (measured[i]-requested[i])/invSD[i]
                    let z = (measured[i+1]-requested[i+1])/invSD[i+1]
                    position += Double(x*x+z*z)
                    let j = i+6
                    let a = atan2(measured[j]/invSD[j]+mean[j],measured[j+1]/invSD[j+1]+mean[j+1])
                    let b = atan2(requested[j]/invSD[j]+mean[j],requested[j+1]/invSD[j+1]+mean[j+1])
                    heading += Double(abs(atan2(sin(a-b),cos(a-b))))
                }
                let now = output.pose.world(clip.parents)
                // Same controller, route and labelled contacts. Exclude this
                // second pass from the timing of the selected sampler.
                let baseline = p.guideStance
                    ? sample(frame:f,project:unguided,model:path == "learned" ? model:nil).pose.world(clip.parents)
                    : nil
                if let old = previous, f > clip.starts[f] {
                    // Integrate the requested horizontal root transform for one 60 Hz step.
                    let turn = Q(angle:Float(p["turn"])*Float.pi/(180*60),axis:V3(0,1,0))
                    let displacement = V3(0,0,Float(p["speed"])/60)
                    for (side,j) in clip.feet.enumerated() where contacts[side][f] == 1 && contacts[side][f-1] == 1 {
                        let delta = turn.act(now.t[j]) + displacement - old.t[j]
                        slip += Double(hypot(delta.x,delta.z))*60
                        if let baseline, let baselinePrevious {
                            let movement = turn.act(baseline.t[j]) + displacement - baselinePrevious.t[j]
                            baselineSlip += Double(hypot(movement.x,movement.z))*60
                        }
                        windows += 1
                    }
                    if f.isMultiple(of:max(1,Int(p["interval"]))) {
                        for j in now.t.indices { jump = max(jump,Double(simd_distance(now.t[j],old.t[j]))) }
                    }
                }
                previous = now
                baselinePrevious = baseline
            }
            result[path+"MicrosecondsPerFrame"] = seconds*1e6/Double(count)
            result[path+"TrajectoryRMSEMeters"] = sqrt(position/Double(3*count))
            result[path+"FacingMeanDegrees"] = heading * 180 / (Double.pi * Double(3*count))
            result[path+"MaxSearchBoundaryDisplacementMeters"] = jump
            if p.lockControllerFeet {
                try comparePlants(p,path == "learned" ? model:nil,key:path,count:count,into:&result)
            }
            result["contactPairs"] = Double(windows)
            if windows > 0 {
                result[path+"PlantSlipMetersPerSecond"] = slip / Double(windows)
                if p.guideStance {
                    result[path+"UnguidedSlipMetersPerSecond"] = baselineSlip / Double(windows)
                }
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted]
        return String(decoding:try encoder.encode(result),as:UTF8.self)
    }
}
