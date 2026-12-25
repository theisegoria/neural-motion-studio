import AVFoundation
import CoreMedia
import SwiftUI
import UIKit

/// Shows camera images as they arrive. The sensor's image lies on its side, so the layer is
/// turned a quarter and fills the portrait view.
final class CameraFeedView: UIView {
    let display = AVSampleBufferDisplayLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        display.videoGravity = .resizeAspectFill
        layer.addSublayer(display)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        display.setAffineTransform(.identity)
        display.bounds = CGRect(x: 0, y: 0, width: bounds.height, height: bounds.width)
        display.position = CGPoint(x: bounds.midX, y: bounds.midY)
        display.setAffineTransform(CGAffineTransform(rotationAngle: .pi / 2))
        CATransaction.commit()
    }
}

/// Hands camera images from the capture thread to the preview layer.
final class CameraFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var renderer: AVSampleBufferVideoRenderer?

    func attach(_ renderer: AVSampleBufferVideoRenderer?) {
        lock.lock(); self.renderer = renderer; lock.unlock()
    }

    func show(_ image: CameraImage) {
        lock.lock(); let renderer = renderer; lock.unlock()
        guard let renderer else { return }
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image.buffer, formatDescriptionOut: &format) == noErr,
              let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(seconds: image.time, preferredTimescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image.buffer, formatDescription: format,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return }
        // Show each image at once: the preview follows the camera, not a timeline.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sample)
    }
}

struct CameraPreview: UIViewRepresentable {
    let feed: CameraFeed

    func makeUIView(context: Context) -> CameraFeedView {
        let view = CameraFeedView()
        feed.attach(view.display.sampleBufferRenderer)
        return view
    }

    func updateUIView(_ view: CameraFeedView, context: Context) {}

    static func dismantleUIView(_ view: CameraFeedView, coordinator: ()) {
        view.display.sampleBufferRenderer.flush()
    }
}

/// Writes a silent HEVC movie. Only admission state crosses queues. The writer,
/// receiver and timing state belong exclusively to the serial encoding queue.
final class ReferenceVideo: @unchecked Sendable {
    let url: URL
    private let queue: DispatchQueue
    private let admission = NSLock()
    private var accepting = true
    private var inFlight = 0
    private var writer: AVAssetWriter?
    private var receiver: AVAssetWriterInput.PixelBufferReceiver?
    private var lastTime: CMTime?
    private var startTime: CMTime?
    private var failed = false

    init(target: DispatchQueue? = nil) {
        queue = DispatchQueue(label: "motion-capture.video", target: target)
        url = FileManager.default.temporaryDirectory.appendingPathComponent("reference-\(UUID().uuidString).mov")
    }

    /// Never retain more than two camera frames here, including the one being
    /// submitted. A slow encoder must leave ARKit free to keep tracking.
    @discardableResult
    func append(_ image: CameraImage, completion: (@Sendable (Bool) -> Void)? = nil) -> Bool {
        let admitted = admission.withLock {
            guard accepting, inFlight < 2 else { return false }
            inFlight += 1
            queue.async { [self] in
                let written = write(image)
                admission.withLock { inFlight -= 1 }
                completion?(written)
            }
            return true
        }
        if !admitted { completion?(false) }
        return admitted
    }

    private func write(_ image: CameraImage) -> Bool {
        guard !failed, image.time.isFinite, image.time >= 0 else { return false }
        let time = CMTime(seconds: image.time, preferredTimescale: 1_000_000)
        guard time.isNumeric, startTime.map({ time >= $0 }) ?? true,
              lastTime.map({ time > $0 }) ?? true else { return false }
        do {
            if writer == nil { try begin(image, at: time) }
            guard let receiver, writer?.status == .writing else { return false }
            // CameraImage only carries immutable images from ARKit. Retain the
            // original presentation time even if the preceding frame was dropped.
            let pixels = CVReadOnlyPixelBuffer(unsafeBuffer: image.buffer)
            guard try receiver.appendImmediately(pixels, with: time) else { return false }
            lastTime = time
            return true
        } catch {
            failed = true
            return false
        }
    }

    private func begin(_ image: CameraImage, at time: CMTime) throws {
        let width = CVPixelBufferGetWidth(image.buffer), height = CVPixelBufferGetHeight(image.buffer)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        input.transform = CGAffineTransform(rotationAngle: .pi / 2)
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
        try writer.start()
        writer.startSession(atSourceTime: time)
        self.writer = writer
        self.receiver = receiver
        startTime = time
    }

    // Take the same lock as append before closing the queue. A callback that
    // already obtained the tap must not open a new file after finish/discard.
    private func closeAdmission() -> Bool {
        admission.withLock {
            guard accepting else { return false }
            accepting = false
            return true
        }
    }

    private func cancel() {
        if writer?.status == .writing { writer?.cancelWriting() }
        receiver = nil
        writer = nil
        try? FileManager.default.removeItem(at: url)
    }

    func finish() async -> URL? {
        guard closeAdmission() else { return nil }
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard let output = writer, let receiver, lastTime != nil, !failed, output.status == .writing else {
                    cancel()
                    continuation.resume(returning: nil)
                    return
                }
                receiver.finish()
                output.finishWriting { [self] in
                    queue.async { [self] in
                        let complete = writer?.status == .completed
                        if !complete { cancel() }
                        self.receiver = nil
                        writer = nil
                        continuation.resume(returning: complete ? url : nil)
                    }
                }
            }
        }
    }

    func discard() {
        guard closeAdmission() else { return }
        queue.async { [self] in cancel() }
    }
}
