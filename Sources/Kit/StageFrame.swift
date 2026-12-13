import Foundation

public struct StageFrame: Sendable {
    public let panes: [Mesh]
    public let titles: [String]
    public var captions: [String] = []
    public var ratios: [[String:Double]] = []
    public var curves: [[Float]] = []
    public var labels: [String] = []
    public var duration: Double = 4
    public var count: Int = 240
    public var current: Int = 0
    public var clip: String = ""
    public var joints: [String] = []
    public var feet: [Int] = []
    public var cuts: [Int] = []
    public var metrics: [(String,String)] = []
}

/// Background jobs check this gate at computation boundaries. UI controls never wait for the worker.
public final class TrainingGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var paused = false
    private var cancelled = false
    public init() {}
    public func pause(_ paused: Bool) {
        condition.lock(); self.paused = paused; condition.broadcast(); condition.unlock()
    }
    public func cancel() {
        condition.lock(); cancelled = true; condition.broadcast(); condition.unlock()
    }
    public func check() throws {
        condition.lock()
        while paused && !cancelled { condition.wait() }
        let stop = cancelled
        condition.unlock()
        if stop { throw CancellationError() }
        try Task.checkCancellation()
    }
}

public struct Measurement: Identifiable, Sendable, Codable {
    public var id: String { "\(name)-\(step)" }
    public let name: String
    public let step: Int
    public let value: Double
}
public typealias TrainingProgress = @Sendable (Double,String,Measurement?) throws -> Void
