import CompanionFormat
import Foundation
import MotionCaptureCore
import Observation

/// Runs the capture screen: the source, the countdown, the take and its saving.
@MainActor @Observable final class CaptureController {
    enum Phase: Equatable {
        case idle
        case countdown(Int)
        case recording
        case saving
    }

    private(set) var phase = Phase.idle
    private(set) var status = CapturePipeline.Status(source: .arkit)
    private(set) var failure: String?
    /// The take that was just saved, for the review screen.
    var saved: TakeStore.Entry?
    /// True when frames come from the fixture and not from a camera.
    private(set) var replaying = false
    let feed = CameraFeed()

    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored private let options: LaunchOptions
    @ObservationIgnored private var pipeline: CapturePipeline?
    @ObservationIgnored private var live = [LiveSource]()
    @ObservationIgnored private var video: ReferenceVideo? { didSet { tap.set(video) } }
    @ObservationIgnored private let tap = VideoTap()
    @ObservationIgnored private var countdown: Task<Void, Never>?
    @ObservationIgnored private var viewport = CGSize(width: 390, height: 844)

    init(options: LaunchOptions) {
        self.options = options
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
    func start() {
        guard pipeline == nil, let model else { return }
        failure = nil
        do {
            let (source, fallback) = try makeSources(forceVision: model.settings.forceVision)
            let pipeline = CapturePipeline(source: source, fallback: fallback) { [weak self] status in
                DispatchQueue.main.async { self?.status = status }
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

    /// Stops the source. A take that is running is discarded.
    func stop() {
        countdown?.cancel()
        countdown = nil
        pipeline?.stop()
        pipeline = nil
        for source in live { source.onImage(nil) }
        live = []
        video?.discard()
        video = nil
        phase = .idle
    }

    private func bundledTake() throws -> (RawTake, MotionSkeleton) {
        guard let url = Bundle.main.url(forResource: "walk", withExtension: CaptureFormat.motionExtension) else {
            throw CaptureError("The replay fixture is missing from the app.")
        }
        let bundle = try CaptureBundle.open(url)
        return (try RawTake(data: bundle.data(role: "raw")),
                try JSONDecoder().decode(MotionSkeleton.self, from: bundle.data(role: "skeleton")))
    }

    private func makeSources(forceVision: Bool) throws -> (any CaptureSource, (@Sendable () -> (any CaptureSource)?)?) {
        if options.replay {
            replaying = true
            let (raw, skeleton) = try bundledTake()
            let camera = ReplaySource(try ReplaySource.visionTake(from: raw, skeleton: skeleton), skeleton: nil)
            if forceVision { return (camera, nil) }
            return (ReplaySource(raw, skeleton: skeleton, emptyJoints: options.replayEmpty), { camera })
        }
        replaying = false
        let vision = VisionPoseSource()
        prepare(vision)
        if forceVision || !ARKitBodySource.supported { return (vision, nil) }
        let body = ARKitBodySource()
        guard body.skeleton != nil else { return (vision, nil) }
        prepare(body)
        return (body, { vision })
    }

    private func prepare(_ source: LiveSource) {
        source.viewport = viewport
        let feed = feed, tap = tap
        source.onImage { image in
            feed.show(image)
            tap.append(image)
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
        case .recording: Task { await finish() }
        case .saving: break
        }
    }

    private func begin() {
        guard pipeline != nil else { return }
        failure = nil
        saved = nil
        let seconds = options.countdown
        countdown = Task { [weak self] in
            for remaining in stride(from: seconds, to: 0, by: -1) {
                self?.phase = .countdown(remaining)
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
            guard let self, let pipeline = self.pipeline else { return }
            if self.model?.settings.referenceVideo == true, !self.replaying { self.video = ReferenceVideo() }
            if self.model?.settings.livePreview == true { self.model?.link.startLive() }
            pipeline.record()
            self.phase = .recording
        }
    }

    func mark() {
        guard phase == .recording else { return }
        pipeline?.mark()
    }

    private func finish() async {
        guard phase == .recording, let pipeline, let model else { return }
        phase = .saving
        model.link.stopLive()
        let recording = pipeline.finish()
        let movie = await video?.finish()
        video = nil
        guard let recording else {
            if let movie { try? FileManager.default.removeItem(at: movie) }
            failure = "No body was tracked during the take, so nothing was saved."
            phase = .idle
            return
        }
        let settings = model.settings
        let options = MotionCapture.Options(frameRate: settings.frameRate, filter: settings.filter, performer: settings.performer,
                                            dropUntracked: settings.dropUntracked)
        let store = model.store, app = AppModel.app, device = model.device()
        do {
            let entries = try await Task.detached {
                defer { if let movie { try? FileManager.default.removeItem(at: movie) } }
                return try store.save(recording, options: options, app: app, device: device, video: movie)
            }.value
            model.refresh()
            saved = entries.first
        } catch {
            failure = error.localizedDescription
        }
        phase = .idle
    }
}

/// The movie being written, reachable from the capture thread.
private final class VideoTap: @unchecked Sendable {
    private let lock = NSLock()
    private var video: ReferenceVideo?

    func set(_ next: ReferenceVideo?) {
        lock.lock(); video = next; lock.unlock()
    }

    func append(_ image: CameraImage) {
        lock.lock(); let video = video; lock.unlock()
        video?.append(image)
    }
}
