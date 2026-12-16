import Foundation

/// A native view and reproducible CSV over the same per-interval JSON.
/// Weight pose error by frame, drift by contact pair and steering by
/// complete horizon. A stopped trial cannot disappear from a mean.
public struct StanceSummary: Sendable {
    public enum Selection: String, CaseIterable, Sendable, Encodable { case mixed, turns, otherRig }
    public enum Timing: String, CaseIterable, Sendable, Encodable { case scheduled, threeTicksAhead, restart24 }

    public struct Measurements: Sendable {
        public let frames, pairs, forecasts, limitedTicks: Int
        public let rawPoseMM, plannedPoseMM, rawAnkleCMPerS, plannedAnkleCMPerS: Double
        public let rmsCM, facingDegrees, correctionMM, rootDropMM, rawStepMM, plannedStepMM: Double

        fileprivate init(_ rows: [MotionHoldout.Tracking]) throws {
            var duration = 0, contacts = 0, complete = 0, directions = 0, limited = 0
            var raw = 0.0, locked = 0.0, slip = 0.0, residual = 0.0, square = 0.0, heading = 0.0
            var correction: Float = 0, drop: Float = 0, step: Float = 0, plannedStep: Float = 0
            for row in rows {
                guard let plan = row.support, plan.stopped == nil, let pose = plan.error,
                      pose.samples == row.error.samples, plan.completedTicks == row.error.samples,
                      plan.contact?.pairs == row.contact.pairs, let speed = row.contact.horizontalMPS,
                      let plannedSpeed = plan.contact?.horizontalMPS,
                      let forecast = row.steering.first(where:{ $0.ticks == 60 }),
                      let rms = forecast.rmsPositionMeters, let angle = forecast.meanFacingDegrees else {
                    throw StudioError("A trial was incomplete. Check holdout --stance-study for individual results.")
                }
                duration += row.error.samples
                contacts += row.contact.pairs
                complete += forecast.samples
                directions += forecast.samples-forecast.undefinedFacings
                limited += plan.limitedTicks
                raw += Double(row.error.samples)*row.error.meanJointMeters
                locked += Double(pose.samples)*pose.meanJointMeters
                slip += Double(row.contact.pairs)*speed
                residual += Double(row.contact.pairs)*plannedSpeed
                square += Double(forecast.samples)*rms*rms
                heading += Double(forecast.samples-forecast.undefinedFacings)*angle
                correction = max(correction,plan.maxJointCorrectionM)
                drop = max(drop,plan.maxRootDropM)
                step = max(step,plan.rawMaxJointStepM)
                plannedStep = max(plannedStep,plan.lockedMaxJointStepM)
            }
            guard duration > 0, contacts > 0, complete > 0, directions > 0 else {
                throw StudioError("Insufficient contact pairs or complete one-second forecasts.")
            }
            frames = duration
            pairs = contacts
            forecasts = complete
            limitedTicks = limited
            rawPoseMM = 1000*raw/Double(duration)
            plannedPoseMM = 1000*locked/Double(duration)
            rawAnkleCMPerS = 100*slip/Double(contacts)
            plannedAnkleCMPerS = 100*residual/Double(contacts)
            rmsCM = 100*sqrt(square/Double(complete))
            facingDegrees = heading/Double(directions)
            correctionMM = 1000*Double(correction)
            rootDropMM = 1000*Double(drop)
            rawStepMM = 1000*Double(step)
            plannedStepMM = 1000*Double(plannedStep)
        }

        fileprivate var fields: [String] {
            let numbers = [rawPoseMM,plannedPoseMM,rawAnkleCMPerS,plannedAnkleCMPerS,
                           rmsCM,facingDegrees,correctionMM,rootDropMM,rawStepMM,plannedStepMM]
            return [String(frames),String(pairs),String(forecasts)] + numbers.map { String($0) } + [String(limitedTicks)]
        }
    }

    public struct Comparison: Sendable {
        public let selection: Selection
        public let timing: Timing
        public let learned: Bool
        public let baseline, guided: Measurements
    }

    public let comparisons: [Comparison]
    public let json: Data
    public let conditioned: Bool

    public init(conditioned: Bool) throws {
        let study = try MotionHoldout.stanceStudy(conditioned:conditioned)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
        json = try encoder.encode(study)
        self.conditioned = conditioned
        var results = [Comparison]()
        for run in study.runs {
            for learned in [false,true] {
                let controller = learned ? "learned":"database"
                for timing in Timing.allCases {
                    let pairs = run.pairs.filter { $0.controller == controller && $0.clock.timing == timing }
                    let base = try Measurements(pairs.map(\.baseline))
                    let guide = try Measurements(pairs.map(\.guided))
                    results.append(.init(selection:run.selection,timing:timing,learned:learned,
                                         baseline:base,guided:guide))
                }
            }
        }
        comparisons = results
    }

    static func csv() throws -> String {
        var lines = ["fit,selection,timing,guide,frames,pairs,forecasts,rawPoseMM,plannedPoseMM,rawAnkleCMPerS,plannedAnkleCMPerS,rmsCM,facingDegrees,correctionMM,rootDropMM,rawStepMM,plannedStepMM,limitedTicks"]
        for conditioned in [false,true] {
            let study = try Self(conditioned:conditioned)
            // The database has no learned parameters. Emit its rows once.
            for row in study.comparisons where row.learned || !conditioned {
                let fit = row.learned ? (conditioned ? "conditioned":"original"):"database"
                for (label,scores) in [("baseline",row.baseline),("guided",row.guided)] {
                    let keys = [fit,row.selection.rawValue,row.timing.rawValue,label]
                    lines.append((keys + scores.fields).joined(separator:","))
                }
            }
        }
        return lines.joined(separator:"\n")
    }
}
