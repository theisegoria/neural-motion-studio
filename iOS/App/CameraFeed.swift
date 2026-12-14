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

/// Writes camera images to an HEVC movie while a take records.
final class ReferenceVideo: @unchecked Sendable {
    private let queue = DispatchQueue(label: "motion-capture.video")
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var started = false
    private(set) var failure: String?
    let url: URL

    init() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("reference-\(UUID().uuidString).mov")
    }

    func append(_ image: CameraImage) {
        queue.async { [self] in
            guard failure == nil else { return }
            do {
                if writer == nil { try begin(image) }
                guard let writer, let input, let adaptor, writer.status == .writing else { return }
                let time = CMTime(seconds: image.time, preferredTimescale: 1_000_000)
                if !started {
                    writer.startSession(atSourceTime: time)
                    started = true
                }
                // A frame that arrives while the encoder is busy is left out, not queued.
                if input.isReadyForMoreMediaData, !adaptor.append(image.buffer, withPresentationTime: time) {
                    failure = writer.error?.localizedDescription ?? "The reference video could not be written."
                }
            } catch { failure = error.localizedDescription }
        }
    }

    private func begin(_ image: CameraImage) throws {
        let width = CVPixelBufferGetWidth(image.buffer), height = CVPixelBufferGetHeight(image.buffer)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        input.expectsMediaDataInRealTime = true
        // Players turn the sideways sensor image upright.
        input.transform = CGAffineTransform(rotationAngle: .pi / 2)
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        self.writer = writer
        self.input = input
        self.adaptor = adaptor
    }

    /// Closes the movie. Returns its location, or nil when nothing usable was written.
    func finish() async -> URL? {
        await withCheckedContinuation { (continuation: CheckedContinuation<URL?, Never>) in
            queue.async { [self] in
                guard let writer, let input, started, failure == nil, writer.status == .writing else {
                    writer?.cancelWriting()
                    try? FileManager.default.removeItem(at: url)
                    continuation.resume(returning: nil)
                    return
                }
                input.markAsFinished()
                let url = url
                let done = FinishedWriter(writer)
                writer.finishWriting {
                    continuation.resume(returning: done.writer.status == .completed ? url : nil)
                }
            }
        }
    }

    func discard() {
        queue.async { [self] in
            writer?.cancelWriting()
            try? FileManager.default.removeItem(at: url)
        }
    }

    private struct FinishedWriter: @unchecked Sendable {
        let writer: AVAssetWriter
        init(_ writer: AVAssetWriter) { self.writer = writer }
    }
}
