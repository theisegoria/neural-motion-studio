import CompanionFormat
import Foundation
import MotionCaptureCore
import Observation
import UIKit

/// Runs the capture screen: the source, the countdown, the take and its saving.
@MainActor @Observable final class CaptureController {
    enum Phase: Equatable {
        case idle
        case countdown(Int)
        case recording
        case saving
        case saveFailed
    }

    private(set) var phase = Phase.idle
    private(set) var status = CapturePipeline.Status(source: .arkit)
    private(set) var failure: String?
    private(set) var recoveryCoverage = CaptureRecovery.Coverage.none
    var canSaveWithoutVideo: Bool { phase == .saveFailed && pending?.expectedMovie == true }
    var movieMissing: Bool { canSaveWithoutVideo && pending?.movie == nil }
    var needsRestore: Bool { phase == .saveFailed && pending == nil }
    var recoveryMessage: String {
        if needsRestore { return "Unlock the phone and try opening the recovery copy again." }
        if movieMissing {
            return recoveryCoverage == .none
                ? "The movie is unavailable. The motion is only in memory. Save it before closing the app."
                : "The movie is unavailable. You can still save the recovered motion."
        }
        switch recoveryCoverage {
        case .none: return "This take is only in memory. Save it before closing the app."
        case .motion: return "Motion can be recovered after reopening. Keep the app open to save the movie too."
        case .complete: return "A protected copy is on this phone. You can retry after reopening the app."
        }
    }
    /// The take that was just saved, for the review screen.
    var saved: TakeStore.Entry?
    /// True when frames come from the fixture and not from a camera.
    private(set) var replaying = false
    let feed = CameraFeed()

    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored private let options: LaunchOptions
    @ObservationIgnored private let makeVideo: @MainActor (_ replay: Bool) -> ReferenceVideo?
    @ObservationIgnored private let finishVideo: @MainActor (ReferenceVideo?) async -> URL?
    @ObservationIgnored private var pipeline: CapturePipeline?
    @ObservationIgnored private var sourceID = UUID()
    @ObservationIgnored private var recordingPerformer = ""
    private(set) var pending: PendingTake? {
        didSet { recoveryPerformer = pending?.options.performer ?? "" }
    }
    var recoveryPerformer = ""
    var needsLabelRepair: Bool { pending?.allowsLabelRepair == true }
    @ObservationIgnored private var live = [LiveSource]()
    @ObservationIgnored private var tap = VideoTap()
    @ObservationIgnored private var countdown: Task<Void, Never>?
    @ObservationIgnored private var viewport = CGSize(width: 390, height: 844)

    init(options: LaunchOptions,
         makeVideo: @escaping @MainActor (_ replay: Bool) -> ReferenceVideo? = { $0 ? nil : ReferenceVideo() },
         finishVideo: @escaping @MainActor (ReferenceVideo?) async -> URL? = { await $0?.finish() }) {
        self.options = options
        self.makeVideo = makeVideo
        self.finishVideo = finishVideo
    }

    var sourceName: String {
        let name = status.source == .arkit ? "ARKit body tracking" : "Camera pose (Vision)"
        return replaying ? "\(name) · Replay" : name
    }

    var bodyNote: String {
        if !status.bodyTracked { return "No body found" }
        return status.wholeBody ? "Whole body in view" : "Step back until your whole body is in view"
    }

    func setViewport(_ size: CGSize) {
        viewport = size
        for source in live { source.viewport = size }
    }

    /// Starts the source. Called when the capture screen appears.
    func start(replaySource: ReplaySource? = nil) {
        guard pipeline == nil, phase == .idle, saved == nil, let model else { return }
        do {
            tap = VideoTap()
            let (source, fallback) = try makeSources(forceVision: model.settings.forceVision, replaySource: replaySource)
            if source.kind == .vision { tap.switchToVision() }
            let id = UUID()
            sourceID = id
            let pipeline = CapturePipeline(source: source, fallback: fallback) { [weak self] status in
                DispatchQueue.main.async {
                    guard self?.sourceID == id else { return }
                    self?.status = status
                }
            }
            let sender = model.link.sender
            pipeline.onFrame { frame, skeleton in sender.push(frame, skeleton: skeleton) }
            try pipeline.start()
            self.pipeline = pipeline
            status = pipeline.current
        } catch {
            failure = error.localizedDescription
        }
    }

    /// Lock in any recorded frames before disconnecting the camera. Multiple
    /// lifecycle callbacks must never reset an in-flight or failed save.
    func stop() {
        countdown?.cancel()
        countdown = nil
        if case .countdown = phase { phase = .idle }
        if phase == .recording { finish() }
        model?.link.stopLive()
        sourceID = UUID()
        pipeline?.stop()
        pipeline = nil
        for source in live { source.onImage(nil) }
        live = []
    }

    private func bundledTake() throws -> (RawTake, MotionSkeleton) {
        guard let url = Bundle.main.url(forResource: "walk", withExtension: CaptureFormat.motionExtension) else {
            throw CaptureError("The replay fixture is missing from the app.")
        }
        let bundle = try CaptureBundle.open(url)
        return (try RawTake(data: bundle.data(role: "raw")),
                try JSONDecoder().decode(MotionSkeleton.self, from: bundle.data(role: "skeleton")))
    }

    private func makeSources(forceVision: Bool, replaySource: ReplaySource?) throws -> (any CaptureSource, (@Sendable () -> (any CaptureSource)?)?) {
        let tap = tap
        if options.replay {
            replaying = true
            let (raw, skeleton) = try bundledTake()
            let camera = ReplaySource(try ReplaySource.visionTake(from: raw, skeleton: skeleton), skeleton: nil)
            if forceVision { return (camera, nil) }
            let body = replaySource ?? ReplaySource(raw, skeleton: skeleton, emptyJoints: options.replayEmpty)
            return (body, {
                tap.switchToVision()
                return camera
            })
        }
        replaying = false
        let vision = VisionPoseSource()
        prepare(vision)
        if forceVision || !ARKitBodySource.supported { return (vision, nil) }
        let body = ARKitBodySource()
        guard body.skeleton != nil else { return (vision, nil) }
        prepare(body)
        return (body, {
            // CapturePipeline discards the empty ARKit samples before it
            // starts Vision. Restart the movie on that same boundary.
            tap.switchToVision()
            return vision
        })
    }

    private func prepare<T: LiveSource & CaptureSource>(_ source: T) {
        source.viewport = viewport
        let feed = feed, tap = tap, kind = source.kind
        source.onImage { image in
            feed.show(image)
            tap.append(image, from: kind)
        }
        live.append(source)
    }

    /// The record button: start the countdown, or end the take.
    func toggle() {
        switch phase {
        case .idle: begin()
        case .countdown:
            countdown?.cancel()
            countdown = nil
            phase = .idle
        case .recording: finish()
        case .saving, .saveFailed: break
        }
    }

    private func begin() {
        guard pipeline != nil, let performer = model?.settings.performer,
              CaptureFormat.acceptsPerformer(performer) else { return }
        recordingPerformer = performer
        failure = nil
        saved = nil
        let seconds = options.countdown
        phase = .countdown(seconds)
        countdown = Task { [weak self] in
            guard !Task.isCancelled else { return }
            for remaining in stride(from: seconds, to: 0, by: -1) {
                self?.phase = .countdown(remaining)
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
            guard !Task.isCancelled, let self, let pipeline = self.pipeline else { return }
            if self.model?.settings.referenceVideo == true { self.tap.set(self.makeVideo(self.replaying)) }
            if self.model?.settings.livePreview == true { self.model?.link.startLive() }
            pipeline.record()
            self.phase = .recording
        }
    }

    func mark() {
        guard phase == .recording else { return }
        pipeline?.mark()
    }

    private func finish() {
        guard phase == .recording, let pipeline, let model else { return }
        phase = .saving
        model.link.stopLive()
        let (writer, cameraSource) = tap.take()
        guard let recording = pipeline.finish() else {
            writer?.discard()
            failure = "Too few frames or no tracked body. Nothing was saved."
            phase = .idle
            return
        }
        // A source reset can race with Stop between the two snapshots.
        // Never pair a take with a movie from a different tracking session.
        if cameraSource != recording.raw.source { writer?.discard() }
        let settings = model.settings
        let options = MotionCapture.Options(frameRate: settings.frameRate, filter: settings.filter, performer: recordingPerformer,
                                            dropUntracked: settings.dropUntracked)
        let date = Date()
        let time = SaveTime()
        Task {
            defer { time.end() }
            let movie = await finishVideo(writer)
            let take = PendingTake(recording: recording, options: options, movie: movie, date: date,
                                   expectedMovie: writer != nil)
            await save(take, to: model)
        }
    }

    /// Block new recordings until the user resolves this private copy. The
    /// potentially large payload and video verification stay off the UI thread.
    func restoreIfNeeded() {
        guard let model, phase == .idle || needsRestore else { return }
        let recovery = model.recovery
        do {
            guard try recovery.hasPendingTake() else {
                phase = .idle
                failure = nil
                return
            }
        } catch {
            failure = error.localizedDescription
            phase = .saveFailed
            return
        }
        phase = .saving
        Task {
            do {
                let take = try await Task.detached { try recovery.restore() }.value
                pending = take
                recoveryCoverage = take.expectedMovie && take.movie == nil ? .motion : .complete
                failure = "An earlier recording was not saved to the library."
            } catch {
                failure = "Could not open the recovery copy. " + error.localizedDescription
            }
            phase = .saveFailed
        }
    }

    private func save(_ request: PendingTake, to model: AppModel, withoutVideo: Bool = false) async {
        let store = model.store, app = AppModel.app, device = model.device(), recovery = model.recovery
        do {
            #if targetEnvironment(simulator)
            if options.simulateWriteFailure { throw CocoaError(.fileWriteOutOfSpace) }
            #endif
            let entries = try await Task.detached {
                try store.save(request, app: app, device: device, withoutVideo: withoutVideo)
            }.value
            model.refresh()
            if recoveryCoverage != .none {
                do { try recovery.clear() }
                catch {
                    // Retrying with this take's ID reopens already published parts.
                    pending = request
                    failure = "The library copy was saved. To remove the recovery copy, unlock the phone and retry."
                    phase = .saveFailed
                    return
                }
            }
            if let movie = request.movie { try? FileManager.default.removeItem(at: movie) }
            pending = nil
            recoveryCoverage = .none
            saved = entries.first
            phase = .idle
        } catch {
            // Only pay the extra write cost if a normal save fails. A failed
            // motion-only retry must never supersede the original movie.
            if recoveryCoverage == .none {
                recoveryCoverage = await Task.detached {
                    (try? recovery.preserve(request)) ?? .none
                }.value
            }
            pending = request
            failure = error.localizedDescription
            phase = .saveFailed
        }
    }

    func retrySave(withoutVideo: Bool = false) {
        guard phase == .saveFailed, let pending, let model else { return }
        guard withoutVideo ? canSaveWithoutVideo : !movieMissing else { return }
        let request: PendingTake
        do { request = try pending.repairingLabel(recoveryPerformer) }
        catch {
            failure = error.localizedDescription
            return
        }
        phase = .saving
        failure = nil
        let time = SaveTime()
        Task {
            defer { time.end() }
            await save(request, to: model, withoutVideo: withoutVideo)
        }
    }

    func discardPending() {
        guard phase == .saveFailed, let model else { return }
        if needsRestore || recoveryCoverage != .none {
            do { try model.recovery.clear() }
            catch {
                failure = "Could not discard the recovery copy. " + error.localizedDescription
                return
            }
        }
        recoveryCoverage = .none
        if let movie = pending?.movie { try? FileManager.default.removeItem(at: movie) }
        pending = nil
        failure = nil
        phase = .idle
    }
}

/// Ask for time to finish a write if the app leaves the foreground.
@MainActor private final class SaveTime {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init() {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "Save motion take") { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

/// Each pipeline owns a separate tap, so late camera callbacks cannot
/// reach another session. Switching sources and ending a take are atomic.
final class VideoTap: @unchecked Sendable {
    private let lock = NSLock()
    private var video: ReferenceVideo?
    private var source: RawTake.Source = .arkit

    func set(_ next: ReferenceVideo?) {
        lock.withLock { video = next }
    }

    func take() -> (writer: ReferenceVideo?, source: RawTake.Source) {
        lock.withLock {
            defer { video = nil }
            return (video, source)
        }
    }

    func switchToVision() {
        lock.withLock {
            guard source != .vision else { return }
            source = .vision
            if let old = video {
                old.discard()
                video = ReferenceVideo()
            }
        }
    }

    @discardableResult
    func append(_ image: CameraImage, from kind: RawTake.Source, completion: (@Sendable (Bool) -> Void)? = nil) -> Bool {
        let writer = lock.withLock { source == kind ? video : nil }
        guard let writer else { completion?(false); return false }
        return writer.append(image, completion: completion)
    }
}
