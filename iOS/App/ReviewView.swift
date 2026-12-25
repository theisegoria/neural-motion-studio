import AVKit
import CompanionFormat
import MotionCaptureCore
import SwiftUI
import simd

/// Both slider endpoints are raw sample indices. A two-sample recording
/// already uses the only valid range, so neither handle should move.
struct ReviewTrim: Equatable, Sendable {
    let count: Int
    private(set) var range: ClosedRange<Int>

    init(count: Int, saved: [Int]? = nil) {
        self.count = max(2, count)
        if let saved, saved.count == 2, saved[0] >= 0, saved[0] < saved[1], saved[1] < count {
            range = saved[0]...saved[1]
        } else {
            range = 0...(self.count - 1)
        }
    }

    mutating func start(at index: Int) {
        let first = min(count - 2, max(0, index))
        range = first...max(first + 1, range.upperBound)
    }

    mutating func end(at index: Int) {
        let last = min(count - 1, max(1, index))
        range = min(last - 1, range.lowerBound)...last
    }
}

/// A long resample must finish or observe cancellation before another one
/// can allocate poses. Each review owns one worker, separate from the UI.
actor ReviewBuilder {
    struct Preview: Sendable {
        var frames: [[SIMD3<Float>]]
        var parents: [Int]
        var rate: Double
        var low: SIMD3<Float>
        var high: SIMD3<Float>
        var movieStart: Double?
    }

    func make(_ raw: RawTake, skeleton: MotionSkeleton?, options: MotionCapture.Options) throws -> Preview {
        try Task.checkCancellation()
        let take = try MotionCapture.preview(raw, skeleton: skeleton, options: options)
        var poses = [[SIMD3<Float>]]()
        poses.reserveCapacity(take.frameCount)
        var low = SIMD3<Float>(repeating: .greatestFiniteMagnitude), high = -low
        for i in 0..<take.frameCount {
            try Task.checkCancellation()
            let pose = take.worldPositions(i)
            poses.append(pose)
            for point in pose { low = simd_min(low, point); high = simd_max(high, point) }
        }
        // The first saved part may start after an untracked part was skipped.
        // Such bundles have the entire movie but no timestamp for its origin.
        let start = raw.frames[take.rawRange.lowerBound].timestamp - raw.frames[0].timestamp
        return Preview(frames: poses, parents: take.parents, rate: take.frameRate, low: low, high: high,
                       movieStart: (options.part ?? 1) == 1 ? start : nil)
    }
}

/// Plays a take as a stick figure from three angles, and changes its trim, filter and label.
struct ReviewView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var entry: TakeStore.Entry

    @State private var raw: RawTake?
    @State private var skeleton: MotionSkeleton?
    @State private var frames = [[SIMD3<Float>]]()
    @State private var parents = [Int]()
    @State private var bounds = (low: SIMD3<Float>(repeating: -1), high: SIMD3<Float>(repeating: 1))
    @State private var frameRate = 60.0
    @State private var frame = 0.0
    @State private var playing = false
    @State private var builder = ReviewBuilder()
    @State private var trim = ReviewTrim(count: 2)
    @State private var movieStart: Double?
    @State private var displayed: Selection?
    @State private var previewError: String?

    private struct Selection: Equatable {
        let range: ClosedRange<Int>
        let filtered: Bool
    }

    private var selection: Selection? {
        raw == nil ? nil : Selection(range: trim.range, filtered: filter)
    }

    private var ready: Bool { displayed != nil && displayed == selection }
    @State private var filter = false
    @State private var performer = ""
    @State private var action = ""
    @State private var failure: String?
    @State private var working = false
    @State private var player: AVPlayer?

    private var index: Int { min(max(0, Int(frame.rounded())), max(0, frames.count - 1)) }

    var body: some View {
        Form {
            Section {
                if let previewError {
                    Text(previewError).foregroundStyle(.red).accessibilityIdentifier("preview-error")
                } else if frames.isEmpty {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 160)
                } else {
                    HStack(spacing: 8) {
                        ForEach(StickFigure.Angle.allCases) { angle in
                            StickFigure(points: frames[index], parents: parents, angle: angle, bounds: bounds)
                                .frame(height: 170)
                        }
                    }
                    .overlay {
                        if !ready { ProgressView() }
                    }
                    if let player {
                        if movieStart == nil {
                            Text("This movie includes earlier parts. Use the video controls to review it separately.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        VideoPlayer(player: player).frame(height: 200).accessibilityIdentifier("reference-video")
                    }
                    HStack {
                        Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") { playing.toggle() }
                            .labelStyle(.iconOnly)
                            .accessibilityIdentifier("play")
                        Slider(value: $frame, in: 0...Double(max(1, frames.count - 1)), step: 1) {
                            Text("Frame")
                        } onEditingChanged: { editing in
                            if editing { playing = false }
                            else { seekMovie() }
                        }
                        .accessibilityIdentifier("scrub")
                        Text("\(index + 1)/\(frames.count)").font(.caption.monospacedDigit()).accessibilityIdentifier("frame-number")
                    }
                }
            }
            .disabled(!ready)
            .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
            Section("Trim") {
                LabeledContent("Start") {
                    Slider(value: Binding(get: { Double(trim.range.lowerBound) },
                                          set: { trim.start(at: Int($0)) }),
                           in: 0...Double(max(1, trim.count - 2)), step: 1)
                        .accessibilityIdentifier("trim-start")
                }
                LabeledContent("End") {
                    Slider(value: Binding(get: { Double(trim.range.upperBound) },
                                          set: { trim.end(at: Int($0)) }),
                           in: 1...Double(max(2, trim.count - 1)), step: 1)
                        .accessibilityIdentifier("trim-end")
                }
                Text("Frames \(trim.range.lowerBound + 1) to \(trim.range.upperBound + 1) of \(trim.count) captured")
                    .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("trim-note")
            }
            .disabled(trim.count <= 2 || working)
            Section("Label") {
                TextField("Performer and take, such as walk 1", text: $performer).accessibilityIdentifier("performer")
                PerformerWarning(label: performer)
                TextField("Action", text: $action).accessibilityIdentifier("action")
            }
            .disabled(raw == nil || working)
            Section {
                Toggle("Smooth with One Euro filter", isOn: $filter).accessibilityIdentifier("filter")
            } footer: {
                Text("The raw frames are kept either way, so this can be changed again later.")
            }
            .disabled(raw == nil || working)
            Section {
                LabeledContent("Source", value: entry.manifest.studio.source == "arkit" ? "ARKit body tracking" : "Camera pose (Vision)")
                LabeledContent("Joints", value: "\(entry.manifest.studio.jointCount)")
                LabeledContent("Length", value: AppModel.length(ready ? Double(frames.count - 1) / frameRate : entry.seconds))
                LabeledContent("Size", value: AppModel.size(entry.bytes))
                if entry.manifest.studio.twist == "unknown" {
                    Text("Vision reports joint positions only, so twist along each bone is unknown.").font(.caption).foregroundStyle(.secondary)
                }
                if let failure { Text(failure).foregroundStyle(.red).accessibilityIdentifier("review-failure") }
            }
            Section {
                Button("Save changes") { save() }
                    .disabled(working || !ready || model.deleting || model.link.sending || !CaptureFormat.acceptsPerformer(performer))
                    .accessibilityIdentifier("save-take")
                ShareLink(item: SharedTake(entry: entry, store: model.store), preview: SharePreview(entry.id)) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .disabled(working || raw == nil || model.deleting)
                if model.link.canSend {
                    Button("Send to Mac", systemImage: "desktopcomputer") { Task { await model.link.send(entry, from: model.store) } }
                        .disabled(working || raw == nil || model.deleting || model.link.sending)
                }
            }
        }
        .navigationTitle(entry.manifest.studio.performer.isEmpty ? "Take" : entry.manifest.studio.performer)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .task(id: playing) { await play() }
        .task(id: selection) { await rebuild() }
        .onDisappear {
            playing = false
            player?.pause()
        }
    }

    private func load() async {
        let store = model.store, entry = entry
        do {
            let loaded = try await Task.detached { try store.load(entry) }.value
            try Task.checkCancellation()
            let studio = entry.manifest.studio
            if let last = studio.rawRange?.last, last >= loaded.raw.frames.count {
                throw CaptureError("The saved trim extends beyond the recorded frames.")
            }
            trim = ReviewTrim(count: loaded.raw.frames.count, saved: studio.rawRange)
            skeleton = loaded.skeleton
            filter = studio.filter.enabled
            performer = studio.performer
            action = studio.action ?? ""
            if let video = entry.manifest.file(role: "video") {
                player = AVPlayer(url: entry.url.appendingPathComponent(video.path))
            }
            raw = loaded.raw
        } catch {
            guard !Task.isCancelled else { return }
            raw = nil
            previewError = error.localizedDescription
            model.refresh()
        }
    }

    private func options(range: ClosedRange<Int>?) -> MotionCapture.Options {
        let studio = entry.manifest.studio
        var settings = studio.filter
        settings.enabled = filter
        return MotionCapture.Options(frameRate: studio.frameRate, filter: settings, performer: performer,
                                     action: action.isEmpty ? nil : action, notes: entry.manifest.notes,
                                     dropUntracked: studio.untrackedJoints == "dropped", range: range, part: studio.part)
    }

    /// Use the export pose pipeline, deferring expensive work until the handles settle.
    private func rebuild() async {
        guard let raw, let requested = selection else { return }
        playing = false
        player?.pause()
        previewError = nil
        let previous = displayed
        displayed = nil
        let skeleton = skeleton, options = options(range: requested.range)
        do {
            try await Task.sleep(for: .milliseconds(130))
            let built = try await builder.make(raw, skeleton: skeleton, options: options)
            guard !Task.isCancelled, requested == selection else { return }
            frames = built.frames
            parents = built.parents
            frameRate = built.rate
            bounds = (built.low, built.high)
            frame = previous?.range == requested.range ? min(frame, Double(frames.count - 1)) : 0
            movieStart = built.movieStart
            if let movieStart {
                player?.currentItem?.forwardPlaybackEndTime = movieTime(Double(frames.count - 1), from: movieStart)
                seekMovie()
            }
            displayed = requested
        } catch {
            guard !Task.isCancelled, requested == selection else { return }
            previewError = error.localizedDescription
        }
    }

    private func movieTime(_ pose: Double, from movieStart: Double) -> CMTime {
        CMTime(seconds: movieStart + pose / frameRate, preferredTimescale: 60_000)
    }

    private func seekMovie() {
        guard let movieStart else { return }
        player?.seek(to: movieTime(frame, from: movieStart), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func play() async {
        guard playing, ready, frames.count > 1 else {
            if movieStart != nil { player?.pause() }
            return
        }
        if index >= frames.count - 1 { frame = 0 }
        if let player, let movieStart {
            _ = await player.seek(to: movieTime(frame, from: movieStart), toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled, playing, ready else { return }
            player.play()
        }
        let clock = ContinuousClock(), start = clock.now, from = frame
        while playing, !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            guard playing, ready else { return }
            let elapsed = clock.now - start
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
            let next = from + seconds * frameRate
            if next >= Double(frames.count - 1) {
                frame = Double(frames.count - 1)
                playing = false
            } else {
                frame = next
            }
        }
    }

    private func save() {
        working = true
        let store = model.store, entry = entry
        let options = options(range: trim.range)
        Task {
            do {
                self.entry = try await Task.detached { try store.rewrite(entry, options: options) }.value
                if model.capture.saved == entry { model.capture.saved = self.entry }
                failure = nil
            } catch { failure = error.localizedDescription }
            model.refresh()
            working = false
        }
    }
}
