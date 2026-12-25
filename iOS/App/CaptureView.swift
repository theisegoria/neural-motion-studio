import CompanionFormat
import MotionCaptureCore
import simd
import SwiftUI

struct CaptureView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false
    @State private var confirmDiscard = false
    @State private var confirmWithoutVideo = false

    var body: some View {
        let capture = model.capture
        NavigationStack {
            Group {
                if capture.phase == .saveFailed {
                    recovery(capture)
                } else if capture.phase == .saving {
                    ProgressView("Preparing take…").controlSize(.large)
                } else {
                    camera(capture)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(item: Binding(get: { capture.saved }, set: { capture.saved = $0 })) { entry in
                ReviewView(entry: entry)
            }
        }
        .onAppear {
            visible = true
            updateSource()
        }
        .onDisappear {
            visible = false
            capture.stop()
        }
        .onChange(of: model.firstRunDone) { updateSource() }
        .onChange(of: scenePhase) { updateSource() }
        .onChange(of: capture.saved?.id) { updateSource() }
        .onChange(of: capture.phase) { _, phase in
            if phase == .idle || phase == .saveFailed { updateSource() }
        }
        .onChange(of: model.settings.forceVision) { _, _ in
            capture.stop()
            updateSource()
        }
    }

    private func camera(_ capture: CaptureController) -> some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { geometry in
                ZStack {
                    if !capture.replaying { CameraPreview(feed: capture.feed) }
                    SkeletonOverlay(points: capture.status.overlay, parents: capture.status.parents)
                }
                .onAppear { capture.setViewport(geometry.size) }
                .onChange(of: geometry.size) { _, size in capture.setViewport(size) }
            }
            .ignoresSafeArea(edges: .top)
            VStack(spacing: 8) {
                header(capture)
                Spacer()
                if case .countdown(let seconds) = capture.phase {
                    Text("\(seconds)")
                        .font(.system(size: 120, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("countdown")
                }
                Spacer()
                controls(capture)
            }
            .padding()
        }
    }

    private func recovery(_ capture: CaptureController) -> some View {
        @Bindable var capture = capture
        let invalidLabel = capture.needsLabelRepair && !CaptureFormat.acceptsPerformer(capture.recoveryPerformer)
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label(capture.needsRestore ? "Recovery unavailable" : "Unsaved take",
                      systemImage: capture.needsRestore ? "lock.trianglebadge.exclamationmark" : "tray.and.arrow.down")
                    .font(.title2.bold())
                if let take = capture.pending {
                    let frames = take.recording.raw.frames
                    let duration = max(0, (frames.last?.timestamp ?? 0) - (frames.first?.timestamp ?? 0))
                    VStack(alignment: .leading, spacing: 10) {
                        if capture.needsLabelRepair {
                            Text("Edit this take’s label before saving.").font(.headline)
                            TextField("Performer and take", text: $capture.recoveryPerformer)
                                .textFieldStyle(.roundedBorder)
                                .accessibilityIdentifier("recovery-performer")
                            PerformerWarning(label: capture.recoveryPerformer)
                        } else if !take.options.performer.isEmpty {
                            Text(verbatim: take.options.performer).font(.headline).lineLimit(2)
                        }
                        Text(take.date, format: .dateTime.month(.abbreviated).day().hour().minute().second())
                            .font(.subheadline).foregroundStyle(.secondary)
                        RecoveryPoses(take: take)
                        Divider()
                        HStack {
                            Label("\(frames.count) frames", systemImage: "figure.walk.motion")
                            Spacer()
                            Text("\(duration, format: .number.precision(.fractionLength(2))) s")
                            if take.expectedMovie {
                                Image(systemName: capture.movieMissing ? "video.slash" : "video")
                                    .accessibilityLabel(capture.movieMissing ? "Video missing" : "Includes video")
                            }
                        }
                        .font(.subheadline.monospacedDigit())
                        .accessibilityIdentifier("recovery-duration")
                    }
                    .padding()
                    .background(.background, in: RoundedRectangle(cornerRadius: 18))
                }
                VStack(alignment: .leading, spacing: 8) {
                    if let failure = capture.failure {
                        Text(verbatim: failure).font(.headline).accessibilityIdentifier("capture-failure")
                    }
                    Text(capture.recoveryMessage)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("recovery-status")
                }
                .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 8) {
                    if capture.needsRestore {
                        Button("Retry Recovery") { capture.restoreIfNeeded() }
                            .buttonStyle(.borderedProminent)
                    } else if !capture.movieMissing {
                        Button("Retry Save") { capture.retrySave() }
                            .buttonStyle(.borderedProminent)
                            .disabled(invalidLabel)
                            .accessibilityIdentifier("retry-save")
                    }
                    if capture.canSaveWithoutVideo {
                        Button("Save Without Video…") { confirmWithoutVideo = true }
                            .buttonStyle(.bordered)
                            .disabled(invalidLabel)
                            .confirmationDialog("Save this take without its reference video?",
                                                isPresented: $confirmWithoutVideo, titleVisibility: .visible) {
                                Button("Save Without Video", role: .destructive) { capture.retrySave(withoutVideo: true) }
                            } message: {
                                Text("Saving keeps only the motion and removes any remaining recovery files for this take.")
                            }
                    }
                    Button("Discard…", role: .destructive) { confirmDiscard = true }
                        .confirmationDialog("Discard this unsaved take?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                            Button("Discard Take", role: .destructive) { capture.discardPending() }
                        } message: {
                            Text("This removes the unsaved recording and its recovery copy, including any reference video.")
                        }
                }
                .buttonSizing(.flexible)
                .controlSize(.large)
                .frame(maxWidth: .infinity)
            }
            .padding(22)
        }
        .background(Color(.systemGroupedBackground))
    }

    private func updateSource() {
        let capture = model.capture
        if visible, scenePhase == .active, model.firstRunDone, capture.saved == nil, capture.phase != .saveFailed {
            capture.start()
        } else {
            capture.stop()
        }
    }

    private func header(_ capture: CaptureController) -> some View {
        VStack(spacing: 6) {
            HStack {
                Label(capture.sourceName, systemImage: "dot.radiowaves.left.and.right")
                    .accessibilityIdentifier("source-name")
                Spacer()
                Label(capture.bodyNote, systemImage: capture.status.wholeBody ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .foregroundStyle(capture.status.wholeBody ? .green : .yellow)
                    .accessibilityIdentifier("body-note")
            }
            .font(.footnote.weight(.medium))
            if let message = capture.status.message {
                Text(message)
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("source-message")
            }
            if capture.phase == .idle, !CaptureFormat.acceptsPerformer(model.settings.performer) {
                Text("Shorten the default label in Settings to \(CaptureFormat.maximumPerformerBytes) UTF-8 bytes or fewer before recording.")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("record-label-warning")
            } else if let failure = capture.failure {
                Text(failure)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("capture-failure")
            }
            if capture.status.full {
                Text("The take reached its length limit. Stop to save it.").font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .foregroundStyle(.white)
        .padding(10)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
    }

    private func controls(_ capture: CaptureController) -> some View {
        HStack {
            Text(AppModel.length(capture.phase == .recording ? capture.status.seconds : 0))
                .font(.title3.monospacedDigit())
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .accessibilityLabel("Take length")
                .accessibilityValue(AppModel.length(capture.phase == .recording ? capture.status.seconds : 0))
                .accessibilityIdentifier("take-length")
            Button { capture.toggle() } label: {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 76, height: 76)
                    if capture.phase == .idle {
                        Circle().fill(.red).frame(width: 62, height: 62)
                    } else {
                        RoundedRectangle(cornerRadius: 6).fill(.red).frame(width: 32, height: 32)
                    }
                }
            }
            .disabled(capture.phase == .saving || (capture.phase == .idle && !CaptureFormat.acceptsPerformer(model.settings.performer)))
            .accessibilityLabel(capture.phase == .idle ? "Record" : capture.phase == .recording ? "Stop" : "Cancel")
            .accessibilityIdentifier("record")
            Button { capture.mark() } label: {
                Label("Clap \(capture.status.markers)", systemImage: "hands.clap")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.white.opacity(0.2), in: Capsule())
                    .foregroundStyle(.white)
            }
            .disabled(capture.phase != .recording)
            .opacity(capture.phase == .recording ? 1 : 0.4)
            .frame(maxWidth: .infinity)
            .accessibilityLabel("Clap marker")
            .accessibilityValue("\(capture.status.markers)")
            .accessibilityIdentifier("marker")
        }
        .padding(.bottom, 8)
    }
}

/// Render three captured poses without resampling an entire take or opening
/// the camera. The middle view faces sideways to show forward motion.
private struct RecoveryPoses: View {
    let take: PendingTake

    var body: some View {
        let samples = take.previewPoses
        if !samples.isEmpty {
            HStack(spacing: 8) {
                ForEach(samples.indices, id: \.self) { index in
                    let pose = samples[index]
                    Canvas { context, size in
                        let low = pose.joints.reduce(SIMD2<Float>(repeating: .greatestFiniteMagnitude), simd_min)
                        let high = pose.joints.reduce(SIMD2<Float>(repeating: -.greatestFiniteMagnitude), simd_max)
                        let middle = low * 0.5 + high * 0.5
                        let span = simd_max(high - low, SIMD2(repeating: 0.1))
                        let scale = min(size.width / CGFloat(span.x), size.height / CGFloat(span.y)) * 0.84
                        guard scale.isFinite, scale > 0 else { return }
                        func project(_ joint: Int) -> CGPoint {
                            let d = pose.joints[joint] - middle
                            return CGPoint(x:size.width/2 + CGFloat(d.x)*scale, y:size.height/2 - CGFloat(d.y)*scale)
                        }
                        var lines = Path()
                        for (joint, parent) in pose.parents.enumerated() where parent >= 0 {
                            lines.move(to:project(parent))
                            lines.addLine(to:project(joint))
                        }
                        context.stroke(lines, with:.color(.accentColor), style:StrokeStyle(lineWidth:2, lineCap:.round))
                    }
                    .frame(height: 125)
                    .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .accessibilityElement(children:.ignore)
            .accessibilityLabel("First, middle and last poses")
            .accessibilityIdentifier("recovery-poses")
        }
    }
}
