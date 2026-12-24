import Foundation

/// What the derived store beside a project file did for the motion now in memory.
public enum DerivedUse: String, Sendable {
    /// Cleaned or retargeted poses were read from a current store.
    case restored
    /// The poses were computed and the store now holds them.
    case written
    /// The poses were computed. The store could not be written.
    case unavailable
}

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
    public var clips: [ClipSpan] = []
    public var sourceFrame: Int?
    public var timelineTags: [Annotation] = []
    public var cleanup: FootCleanupReport?
    public var retarget: RetargetReport?
    public var derived: DerivedUse?
    public var metrics: [(String,String)] = []
}

/// A single stage renderer per window. Scrubbing can replace the pending
/// request, but never queues work for every intermediate slider position.
@MainActor public final class StagePreviewQueue {
    private struct Request {
        let render: @Sendable () throws -> StageFrame
        let publish: @MainActor (Result<StageFrame, Error>) -> Void
    }
    private var pending: Request?
    private var current: Task<StageFrame, Error>?
    private var consumer: Task<Void, Never>?
    private var cancelled = false

    public init() {}

    public func submit(_ render: @escaping @Sendable () throws -> StageFrame,
                       publish: @escaping @MainActor (Result<StageFrame, Error>) -> Void) {
        pending = Request(render: render, publish: publish)
        current?.cancel()
        guard consumer == nil else { return }
        consumer = Task {
            defer { consumer = nil }
            while let request = pending {
                pending = nil
                cancelled = false
                let work = Task.detached(priority: .userInitiated, operation: request.render)
                current = work
                let result = await work.result
                current = nil
                // A superseded error is as stale as a superseded frame.
                if !cancelled && pending == nil { request.publish(result) }
            }
        }
    }

    public func cancel() {
        pending = nil
        cancelled = true
        current?.cancel()
    }

    func waitUntilIdle() async { await consumer?.value }
}

/// Background jobs check this gate at computation boundaries. UI controls never wait for the worker.
public final class TrainingGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var paused = false
    private var cancelled = false
    private var log: [Measurement] = []
    public func append(_ measurement: Measurement) {
        condition.lock(); log.append(measurement); condition.unlock()
    }
    public var samples: [Measurement] {
        condition.lock(); defer { condition.unlock() }
        return log
    }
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

public struct Measurement: Identifiable, Sendable, Codable, Equatable {
    public var id: String { "\(name)-\(step)" }
    public let name: String
    public let step: Int
    public let value: Double
}
public typealias TrainingProgress = @Sendable (Double,String,Measurement?) throws -> Void
