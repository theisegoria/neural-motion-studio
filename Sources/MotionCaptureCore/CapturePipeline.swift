import CompanionFormat
import Foundation
import simd

/// Runs a body source, watches for body tracking that delivers no joints, and records takes.
///
/// Frames arrive on the source's thread. Every method may be called from any thread.
public final class CapturePipeline: @unchecked Sendable {
    public struct Status: Equatable, Sendable {
        public var source: RawTake.Source
        /// A message for the performer, such as the notice that the source changed.
        public var message: String?
        /// True once the pipeline changed from body tracking to the camera pose path.
        public var switched = false
        public var bodyTracked = false
        public var wholeBody = false
        public var overlay: [SIMD2<Float>] = []
        public var parents: [Int] = []
        public var recording = false
        public var frames = 0
        public var seconds = 0.0
        public var markers = 0
        /// True when the take reached the length limit and no more frames are kept.
        public var full = false

        public init(source: RawTake.Source) { self.source = source }
    }

    /// A finished recording, before it is written as a bundle.
    public struct Recording: Sendable {
        public var raw: RawTake
        public var skeleton: MotionSkeleton?
        public var estimatedScale: Double?
        /// Frames per second as delivered, from the timestamps.
        public var captureRate: Double
    }

    private let lock = NSLock()
    private var source: any CaptureSource
    private let fallback: (@Sendable () -> (any CaptureSource)?)?
    private let update: @Sendable (Status) -> Void
    private let limitSeconds: Double
    private var generation = 0
    private var running = false
    // Only a successfully started source can be claimed by stop() or a
    // handoff. While start() is in flight its caller owns the cleanup.
    private var activeSource: (any CaptureSource)?
    private var status: Status
    private var check: BodyTrackingCheck?
    private var extent = [Int]()
    private var recorded = [RawTake.Frame]()
    private var hasRecordedBody = false
    private var pendingMarker = false
    private var scale: Double?
    /// Called with every frame while a recording runs, for the live preview.
    private var tap: (@Sendable (CaptureFrame, MotionSkeleton?) -> Void)?

    /// - Parameters:
    ///   - fallback: makes the camera pose source when body tracking delivers no joints.
    ///   - limitSeconds: the longest take kept in memory.
    public init(source: any CaptureSource, fallback: (@Sendable () -> (any CaptureSource)?)? = nil,
                limitSeconds: Double = 600, update: @escaping @Sendable (Status) -> Void) {
        self.source = source
        self.fallback = fallback
        self.limitSeconds = limitSeconds
        self.update = update
        status = Status(source: source.kind)
    }

    public var current: Status { lock.lock(); defer { lock.unlock() }; return status }
    public var skeleton: MotionSkeleton? { lock.lock(); let source = source; lock.unlock(); return source.skeleton }

    public func onFrame(_ handler: (@Sendable (CaptureFrame, MotionSkeleton?) -> Void)?) {
        lock.lock(); tap = handler; lock.unlock()
    }

    public func start() throws {
        lock.lock()
        guard !running else { lock.unlock(); return }
        running = true
        generation += 1
        let id = generation, source = source
        lock.unlock()
        do { try startSource(source, generation: id) } catch {
            lock.lock()
            if generation == id { running = false }
            lock.unlock()
            throw error
        }
    }

    private func startSource(_ next: any CaptureSource, generation id: Int) throws {
        lock.lock()
        let current = running && generation == id
        lock.unlock()
        guard current else { return }
        var started = false
        defer {
            lock.lock()
            if started, running, generation == id {
                activeSource = next
                lock.unlock()
            } else {
                // A stop during start invalidates this generation. Never
                // pause a newer generation that reuses the same source.
                let shouldStop = !running || generation == id || source !== next
                lock.unlock()
                if shouldStop { next.stop() }
            }
        }
        try next.start { [weak self] in self?.handle($0, generation: id) }
        started = true
    }

    public func stop() {
        lock.lock()
        running = false
        generation += 1
        let active = activeSource
        activeSource = nil
        lock.unlock()
        active?.stop()
    }

    /// Starts a take. Frames from now on are kept.
    public func record() {
        lock.lock()
        recorded = []
        hasRecordedBody = false
        pendingMarker = false
        status.recording = true
        status.frames = 0
        status.seconds = 0
        status.markers = 0
        status.full = false
        let snapshot = status
        lock.unlock()
        update(snapshot)
    }

    /// Flags the next frame, for a clap that lines takes up.
    public func mark() {
        lock.lock()
        if status.recording, !status.full { pendingMarker = true }
        lock.unlock()
    }

    /// Ends the take. Returns nil when no frame with a body was recorded.
    public func finish() -> Recording? {
        lock.lock()
        let frames = recorded, source = source, scale = scale
        recorded = []
        hasRecordedBody = false
        if source.kind == .arkit && !status.switched { status.message = nil }
        status.recording = false
        status.full = false
        let snapshot = status
        lock.unlock()
        update(snapshot)
        guard frames.count >= 2, frames.contains(where: { $0.flags.contains(.bodyTracked) }),
              let first = frames.first, let last = frames.last else { return nil }
        let span = last.timestamp - first.timestamp
        return Recording(raw: RawTake(source: source.kind, jointCount: first.local.count, frames: frames),
                         skeleton: source.skeleton, estimatedScale: scale,
                         captureRate: span > 0 ? Double(frames.count - 1) / span : 60)
    }

    private func handle(_ frame: CaptureFrame, generation id: Int) {
        lock.lock()
        guard running, id == generation else { lock.unlock(); return }
        var frame = frame
        let skeleton = source.skeleton
        if source.kind == .arkit, let skeleton, skeleton.parents.count == frame.raw.local.count {
            if check == nil {
                check = BodyTrackingCheck(neutralModel: MotionSkeleton.model(skeleton.neutralTransforms, parents: skeleton.parents))
            }
            if frame.raw.flags.contains(.bodyTracked) {
                let stalled = check?.add(model: MotionSkeleton.model(frame.raw.local, parents: skeleton.parents)) == true
                if stalled && !hasRecordedBody {
                    changeLocked()
                    return
                }
                if (check?.run ?? 0) > 0 {
                    // An anchor alone is not a pose. Keep the sample clock,
                    // raw transforms and marker, but make the exporter hold
                    // the last good pose rather than jumping to neutral.
                    frame.raw.flags.remove(.bodyTracked)
                    frame.estimatedScale = nil
                    frame.overlay = []
                    if stalled {
                        // Switching rigs would erase the earlier take and
                        // restart the reference movie. Let ARKit recover.
                        status.message = "Joint tracking paused. Wait for it to resume or stop to save the motion so far."
                    }
                } else {
                    status.message = nil
                }
            } else {
                check?.addMissing()
            }
        }
        let tracked = frame.raw.flags.contains(.bodyTracked)
        if let skeleton, status.parents != skeleton.parents {
            status.parents = skeleton.parents
            extent = BodyExtent.names(source.kind).compactMap(skeleton.names.firstIndex(of:))
            if extent.count != BodyExtent.names(source.kind).count { extent = [] }
        }
        if let value = frame.estimatedScale, value.isFinite, value > 0 { scale = value }
        status.source = source.kind
        status.bodyTracked = tracked
        status.overlay = tracked ? frame.overlay : []
        status.wholeBody = tracked && BodyExtent.inView(frame.overlay, joints: extent)
        if status.recording, !status.full {
            var raw = frame.raw
            if pendingMarker {
                raw.flags.insert(.marker)
                pendingMarker = false
                status.markers += 1
            }
            recorded.append(raw)
            hasRecordedBody = hasRecordedBody || tracked
            status.frames = recorded.count
            status.seconds = raw.timestamp - (recorded.first?.timestamp ?? raw.timestamp)
            if status.seconds >= limitSeconds { status.full = true }
        }
        let snapshot = status, tap = status.recording ? tap : nil
        lock.unlock()
        tap?(frame, skeleton)
        update(snapshot)
    }

    /// Called holding the lock. Keep the decision and the reset atomic with
    /// respect to record/finish, then release the lock before source callbacks.
    private func changeLocked() {
        let old = activeSource
        activeSource = nil
        generation += 1
        let id = generation
        check = nil
        status.message = BodyTrackingCheck.message
        status.switched = true
        status.bodyTracked = false
        status.wholeBody = false
        status.overlay = []
        // Frames recorded so far hold no joints, so the take starts again with the new source.
        recorded = []
        hasRecordedBody = false
        pendingMarker = false
        status.frames = 0
        status.seconds = 0
        status.markers = 0
        status.full = false
        lock.unlock()
        old?.stop()
        lock.lock()
        let current = running && generation == id
        lock.unlock()
        guard current else { return }
        let replacement = fallback?()
        lock.lock()
        guard running, generation == id else { lock.unlock(); return }
        guard let next = replacement else {
            running = false
            let snapshot = status
            lock.unlock()
            update(snapshot)
            return
        }
        source = next
        status.source = next.kind
        status.parents = []
        extent = []
        scale = nil
        let snapshot = status
        lock.unlock()
        update(snapshot)
        do { try startSource(next, generation: id) } catch {
            lock.lock()
            guard running, generation == id else { lock.unlock(); return }
            running = false
            status.message = "\(BodyTrackingCheck.message). \(error.localizedDescription)"
            let failed = status
            lock.unlock()
            update(failed)
        }
    }
}
