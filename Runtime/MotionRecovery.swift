import CMotion
import Foundation

/// One actor per object. Compile with Runtime/MotionHandoff.swift and -I Runtime.
/// Calls to this object must be serialised by its owner.
public final class MotionRecovery {
    public enum Failure: LocalizedError {
        case invalidModel, missingSet, invalidState, invalidStep
        public var errorDescription: String? {
            switch self {
            case .invalidModel: return "Invalid NMOT model."
            case .missingSet: return String(cString:nmotion_recovery_status(nil))
            case .invalidState: return "Use the model's rig ID and a valid NHOF pose with velocity."
            case .invalidStep: return "Start recovery and supply valid steering and contact values."
            }
        }
    }

    // The C view borrows stable pointers from these immutable bytes.
    private let storage: NSData
    private var model = nmotion()
    private var plan = nmotion_recovery()

    public init(data: Data) throws {
        storage = NSData(data:data)
        guard nmotion_open(&model,storage.bytes,storage.length) != 0 else { throw Failure.invalidModel }
    }
    public var rigID: UInt64? { model.recovery.frames > 0 ? model.recovery.rig_id:nil }
    public var recoveryFrames: Int { Int(model.recovery.frames) }
    public var matchedRow: Int? { plan.records == nil ? nil:Int(plan.match) }
    public var matchedRange: Int? { plan.records == nil ? nil:Int(plan.range) }
    public var normalControl: Bool { plan.normal_ticks != 0 }
    public var world: [Float]? {
        guard plan.records != nil, plan.row == plan.end else { return nil }
        return withUnsafeBytes(of:plan.world) { Array($0.bindMemory(to:Float.self)) }
    }
    public var secondsUntilNormal: Double {
        plan.records == nil || normalControl ? 0:Double(plan.end-plan.row+1)/60
    }
    public var visible: MotionHandoff { get throws { try MotionHandoff(native:plan.visible) } }

    /// Start or restart from the last visible world-root state.
    public func recover(from input: MotionHandoff, floorY: Float = 0, blendFrames: UInt32 = 18) throws {
        guard rigID != nil else { throw Failure.missingSet }
        var native = try input.native()
        guard nmotion_controller_recover(&model,&native,floorY,blendFrames,&plan) != 0 else { throw Failure.invalidState }
    }

    /// Continue after the tag to drive the ordinary controller. The optional
    /// host origin (XYZ XYZW) applies from the first normal tick onwards.
    @discardableResult
    public func step(query: [Float], emphasis: Float = 0.9, interval: UInt32 = 10,
                     halfLife: Float = 2.5, contacts: UInt32 = 0,
                     world: [Float]? = nil) throws -> MotionHandoff {
        guard plan.records != nil, query.count == 27, query.allSatisfy(\.isFinite), contacts <= 3,
              (1...120).contains(interval), emphasis >= 0, emphasis.isFinite, halfLife >= 0, halfLife.isFinite
        else { throw Failure.invalidStep }
        if let world {
            guard plan.row == plan.end, world.count == 7, nmh_transform_valid(world) != 0 else { throw Failure.invalidStep }
            withUnsafeMutableBytes(of:&plan.world) { world.withUnsafeBytes($0.copyMemory) }
        }
        guard nmotion_recovery_tick(&model,&plan,query,emphasis,interval,halfLife,contacts) != 0 else {
            throw Failure.invalidStep
        }
        return try visible
    }
}
