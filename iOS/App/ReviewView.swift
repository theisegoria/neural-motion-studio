import AVKit
import CompanionFormat
import MotionCaptureCore
import SwiftUI
import simd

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
    @State private var first = 0.0
    @State private var last = 1.0
    @State private var rawCount = 2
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
                if frames.isEmpty {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 160)
                } else {
                    HStack(spacing: 8) {
                        ForEach(StickFigure.Angle.allCases) { angle in
                            StickFigure(points: frames[index], parents: parents, angle: angle, bounds: bounds)
                                .frame(height: 170)
                        }
                    }
                    if let player {
                        VideoPlayer(player: player).frame(height: 200).accessibilityIdentifier("reference-video")
                    }
                    HStack {
                        Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") { playing.toggle() }
                            .labelStyle(.iconOnly)
                            .accessibilityIdentifier("play")
                        Slider(value: $frame, in: 0...Double(max(1, frames.count - 1)), step: 1) { Text("Frame") }
                            .accessibilityIdentifier("scrub")
                        Text("\(index + 1)/\(frames.count)").font(.caption.monospacedDigit()).accessibilityIdentifier("frame-number")
                    }
                }
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
            Section("Trim") {
                LabeledContent("Start") {
                    Slider(value: $first, in: 0...Double(max(1, rawCount - 2)), step: 1).accessibilityIdentifier("trim-start")
                }
                LabeledContent("End") {
                    Slider(value: $last, in: 1...Double(max(2, rawCount - 1)), step: 1).accessibilityIdentifier("trim-end")
                }
                Text("Frames \(Int(first) + 1) to \(Int(last) + 1) of \(rawCount) captured")
                    .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("trim-note")
            }
            Section("Label") {
                TextField("Performer and take, such as walk 1", text: $performer).accessibilityIdentifier("performer")
                TextField("Action", text: $action).accessibilityIdentifier("action")
            }
            Section {
                Toggle("Smooth with One Euro filter", isOn: $filter).accessibilityIdentifier("filter")
            } footer: {
                Text("The raw frames are kept either way, so this can be changed again later.")
            }
            Section {
                LabeledContent("Source", value: entry.manifest.studio.source == "arkit" ? "ARKit body tracking" : "Camera pose (Vision)")
                LabeledContent("Joints", value: "\(entry.manifest.studio.jointCount)")
                LabeledContent("Length", value: AppModel.length(entry.seconds))
                LabeledContent("Size", value: AppModel.size(entry.bytes))
                if entry.manifest.studio.twist == "unknown" {
                    Text("Vision reports joint positions only, so twist along each bone is unknown.").font(.caption).foregroundStyle(.secondary)
                }
                if let failure { Text(failure).foregroundStyle(.red).accessibilityIdentifier("review-failure") }
            }
            Section {
                Button("Save changes") { save() }.disabled(working || raw == nil || model.deleting || model.link.sending)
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
        .onChange(of: filter) { _, _ in Task { await rebuild() } }
        .onChange(of: first) { _, value in if last <= value { last = min(Double(rawCount - 1), value + 1) } }
        .onChange(of: last) { _, value in if first >= value { first = max(0, value - 1) } }
        .onDisappear { player?.pause() }
    }

    private func load() async {
        let store = model.store, entry = entry
        do {
            let loaded = try await Task.detached { try store.load(entry) }.value
            raw = loaded.raw
            skeleton = loaded.skeleton
            rawCount = max(2, loaded.raw.frames.count)
            let studio = entry.manifest.studio
            first = Double(studio.rawRange?.first ?? 0)
            last = Double(studio.rawRange?.last ?? rawCount - 1)
            filter = studio.filter.enabled
            performer = studio.performer
            action = studio.action ?? ""
            if entry.hasVideo { player = AVPlayer(url: entry.url.appendingPathComponent(MotionCapture.videoName)) }
            await rebuild()
        } catch {
            raw = nil
            failure = error.localizedDescription
            model.refresh()
        }
    }

    private func options(range: ClosedRange<Int>?) -> MotionCapture.Options {
        let studio = entry.manifest.studio
        var settings = studio.filter
        settings.enabled = filter
        return MotionCapture.Options(frameRate: studio.frameRate, filter: settings, performer: performer,
                                     action: action.isEmpty ? nil : action, notes: entry.manifest.notes,
                                     dropUntracked: studio.untrackedJoints == "dropped", range: range)
    }

    /// Builds the whole take for the stick figures, with or without the filter.
    private func rebuild() async {
        guard let raw else { return }
        let skeleton = skeleton, options = options(range: nil)
        do {
            let built = try await Task.detached { () -> (frames: [[SIMD3<Float>]], parents: [Int], rate: Double) in
                let take = try MotionCapture.build(raw, skeleton: skeleton, options: options).take
                return ((0..<take.frameCount).map(take.worldPositions), take.parents, take.frameRate)
            }.value
            frames = built.frames
            parents = built.parents
            frameRate = built.rate
            var low = SIMD3<Float>(repeating: .greatestFiniteMagnitude), high = -low
            for pose in built.frames { for point in pose { low = simd_min(low, point); high = simd_max(high, point) } }
            if low.x <= high.x { bounds = (low, high) }
            frame = min(frame, Double(max(0, frames.count - 1)))
            failure = nil
        } catch { failure = error.localizedDescription }
    }

    private func play() async {
        guard playing, frames.count > 1 else { return }
        if index >= frames.count - 1 { frame = 0 }
        await player?.seek(to: CMTime(seconds: frame / frameRate, preferredTimescale: 600))
        player?.play()
        let clock = ContinuousClock(), start = clock.now, from = frame
        while playing, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(16))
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
        player?.pause()
    }

    private func save() {
        working = true
        let store = model.store, entry = entry
        let whole = Int(first) == 0 && Int(last) == rawCount - 1
        let options = options(range: whole ? nil : Int(first)...Int(last))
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
