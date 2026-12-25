import CompanionFormat
import Foundation

/// The takes on this phone: a folder of `.motioncapture` bundles.
public struct TakeStore: Sendable {
    public struct Entry: Identifiable, Equatable, Hashable, Sendable {
        public let url: URL
        public let manifest: CaptureManifest
        public let bytes: Int
        fileprivate let revision: String

        fileprivate init(_ bundle: CaptureBundle, at destination: URL? = nil) {
            // FileManager can enumerate /private/var for a take saved via /var.
            url = (destination ?? bundle.url).standardizedFileURL
            manifest = bundle.manifest
            bytes = bundle.totalBytes
            // A trim or label edit keeps the capture ID and can keep the byte count.
            revision = CaptureBundle.sha256(bundle.manifestData)
        }

        public var id: String { url.lastPathComponent }
        public var seconds: Double {
            manifest.studio.frameRate > 0 ? Double(max(0, manifest.studio.frameCount - 1)) / manifest.studio.frameRate : 0
        }
        public var hasVideo: Bool { manifest.file(role: "video") != nil }
        public func hash(into hasher: inout Hasher) { hasher.combine(url) }
    }

    public let folder: URL
    /// Store files with complete file protection. Off in tests on a Mac.
    public var protect: Bool

    public init(folder: URL, protect: Bool) {
        self.folder = folder
        self.protect = protect
    }

    /// Newest first. A folder that is not a readable bundle is left out.
    public func entries() -> [Entry] {
        let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                                  options: .skipsHiddenFiles)) ?? []
        return found.compactMap { url -> Entry? in
            guard isLibraryBundle(url), let bundle = try? CaptureBundle.read(url) else { return nil }
            return Entry(bundle)
        }.sorted {
            let a = $0.manifest.created ?? .distantPast, b = $1.manifest.created ?? .distantPast
            return a == b ? $0.id < $1.id : a > b
        }
    }

    public func bytes() -> Int { entries().reduce(0) { $0 + $1.bytes } }

    private func isLibraryBundle(_ url: URL) -> Bool {
        guard url.pathExtension == CaptureFormat.motionExtension, !url.lastPathComponent.hasPrefix("."),
              url.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path else { return false }
        // Files can put links or ordinary documents into the shared captures folder.
        return isDirectory(folder) && isDirectory(url)
    }

    private func isDirectory(_ url: URL) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.type] as? FileAttributeType == .typeDirectory
    }

    private func verifiedRecording(_ entry: Entry) throws -> CaptureBundle {
        guard isLibraryBundle(entry.url) else {
            throw CaptureError("This take is no longer in the library. Reopen it from Library.")
        }
        let bundle = try CaptureBundle.open(entry.url)
        guard CaptureBundle.sha256(bundle.manifestData) == entry.revision else {
            throw CaptureError("This take has changed. Reopen it from Library before continuing.")
        }
        return bundle
    }

    /// Open the complete folder for editing or transfer.
    public func open(_ entry: Entry) throws -> CaptureBundle {
        let bundle = try verifiedRecording(entry)
        // Sharing, replacing and deleting act on the whole folder. The generic
        // importer intentionally ignores unlisted files, including private notes.
        let contents = try FileManager.default.contentsOfDirectory(atPath: entry.url.path)
        let listed = Set(bundle.manifest.files.map(\.path)).union([CaptureFormat.manifestName])
        guard Set(contents) == listed else {
            throw CaptureError("This take contains other files. Move them out of the capture folder in Files first.")
        }
        return bundle
    }

    /// Recheck the reviewed revision inside the coordinated write. Preparing a
    /// replacement can take time, and Files or a second review can edit it meanwhile.
    private func commit(_ entry: Entry, options: NSFileCoordinator.WritingOptions,
                        _ operation: () throws -> Void) throws {
        var coordinationError: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: entry.url, options: options, error: &coordinationError) { url in
            result = Result {
                guard url.standardizedFileURL.path == entry.url.standardizedFileURL.path else {
                    throw CaptureError("This take has moved. Reopen it from Library.")
                }
                _ = try open(entry)
                try operation()
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CaptureError("Unable to update this take. Try again from Library.") }
        try result.get()
    }

    private static func name(_ date: Date, id: UUID, part: Int?) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let suffix = part.map { "-part\($0)" } ?? ""
        return "take-\(formatter.string(from: date))-\(id.uuidString.prefix(8).lowercased())\(suffix).\(CaptureFormat.motionExtension)"
    }

    /// Reuse the same identity across crash recovery. Part numbers change only
    /// the low bits, retaining the random prefix and the UUID version and variant.
    private static func partID(_ id: UUID, at index: Int) -> UUID {
        var bytes = id.uuid
        bytes.12 ^= UInt8(truncatingIfNeeded: index >> 24)
        bytes.13 ^= UInt8(truncatingIfNeeded: index >> 16)
        bytes.14 ^= UInt8(truncatingIfNeeded: index >> 8)
        bytes.15 ^= UInt8(truncatingIfNeeded: index)
        return UUID(uuid: bytes)
    }

    /// Writes a recording. A take too long for one BVH file becomes several bundles, each with
    /// its own raw frames and its part number. The video, if any, goes with the first part.
    @discardableResult
    public func save(_ recording: CapturePipeline.Recording, options: MotionCapture.Options, app: CaptureManifest.App,
                     device: CaptureManifest.Device, video: URL? = nil, now: Date = Date(), recoveryID: UUID? = nil) throws -> [Entry] {
        try publish(recording, options: options, app: app, device: device, video: video, now: now,
                    recoveryID: recoveryID, matchRepairedLabel: false)
    }

    /// Preserve the intent of a user's explicit label repair across repeated
    /// saves. Unedited retries can still reopen a take renamed in the library.
    @discardableResult
    public func save(_ take: PendingTake, app: CaptureManifest.App, device: CaptureManifest.Device,
                     withoutVideo: Bool = false) throws -> [Entry] {
        guard withoutVideo || !take.expectedMovie || take.movie != nil else {
            throw CaptureError("The reference movie could not be completed. Save the motion without video or discard the take.")
        }
        return try publish(take.recording, options: take.options, app: app, device: device,
                           video: withoutVideo ? nil : take.movie, now: take.date,
                           recoveryID: take.id, matchRepairedLabel: take.allowsLabelRepair)
    }

    private func publish(_ recording: CapturePipeline.Recording, options: MotionCapture.Options,
                         app: CaptureManifest.App, device: CaptureManifest.Device, video: URL?, now: Date,
                         recoveryID: UUID?, matchRepairedLabel: Bool) throws -> [Entry] {
        // Reject an invalid label before encoding the take or copying a movie.
        try CaptureFormat.checkPerformer(options.performer)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard isDirectory(folder) else { throw CaptureError("The captures folder must be a directory, not a link.") }
        let raw = recording.raw
        let joints = raw.source == .vision ? VisionBody.names.count : max(1, (recording.skeleton?.names.count ?? raw.jointCount) - 1)
        let parts = try MotionCapture.parts(timestamps: raw.frames.map(\.timestamp), jointCount: joints,
                                            frameRate: options.frameRate)
        var written = [Entry](), created = [Entry]()
        do {
            for (index, range) in parts.enumerated() {
                let piece = parts.count == 1 ? raw : RawTake(source: raw.source, jointCount: raw.jointCount, frames: Array(raw.frames[range]))
                // A part in which the body was never seen holds nothing to write.
                guard piece.frames.contains(where: { $0.flags.contains(.bodyTracked) }) else { continue }
                var partOptions = options
                partOptions.range = nil
                partOptions.estimatedScale = options.estimatedScale ?? recording.estimatedScale
                partOptions.part = parts.count == 1 ? nil : index + 1
                let id = recoveryID.map { Self.partID($0, at: index) } ?? UUID()
                let url = folder.appendingPathComponent(Self.name(now, id: id, part: partOptions.part), isDirectory: true)
                let rawData = try piece.encoded()
                // A retry can find already published parts if the app closed
                // between a successful write and recovery directory cleanup.
                if recoveryID != nil, FileManager.default.fileExists(atPath: url.path) {
                    guard isLibraryBundle(url) else { throw CaptureError("The recovery destination is not a saved take.") }
                    let existing = try CaptureBundle.open(url)
                    guard existing.manifest.captureId.lowercased() == id.uuidString.lowercased(),
                          existing.manifest.file(role: "raw")?.sha256 == CaptureBundle.sha256(rawData),
                          existing.manifest.studio.part == partOptions.part else {
                        throw CaptureError("Another take occupies the recovery destination. It was left in place.")
                    }
                    if matchRepairedLabel,
                       !existing.manifest.studio.performer.utf8.elementsEqual(partOptions.performer.utf8) {
                        throw CaptureError("A saved part has a different performer label. Use its label or move the saved take out of the library in Files before retrying.")
                    }
                    // A successful retry clears the recovery copy, including
                    // its movie. Never treat a motion-only save as a video save.
                    if written.isEmpty, let video {
                        guard let published = existing.manifest.file(role: "video"),
                              try CaptureRecovery.movieHash(video) == published.sha256 else {
                            throw CaptureError("The saved take has a different or missing movie. Move it out of the library in Files and retry to keep both copies.")
                        }
                    }
                    written.append(Entry(existing))
                    continue
                }
                let bundle = try MotionCapture.write(raw: piece, rawData: rawData, skeleton: recording.skeleton,
                                                     options: partOptions, captureId: id, createdAt: now, app: app, device: device,
                                                     video: written.isEmpty ? video : nil, to: url, protect: protect)
                let entry = Entry(bundle)
                created.append(entry)
                written.append(entry)
            }
        } catch {
            for entry in created { try? delete(entry) }
            throw error
        }
        guard !written.isEmpty else { throw CaptureError("The take holds no frame with a tracked body.") }
        return written
    }

    /// The raw frames and skeleton of a take, for review.
    public func load(_ entry: Entry) throws -> (raw: RawTake, skeleton: MotionSkeleton?) {
        // Playback reads only verified payloads and never touches extra files.
        let bundle = try verifiedRecording(entry)
        let raw = try RawTake(data: bundle.data(role: "raw"))
        let skeleton = raw.source == .arkit ? try JSONDecoder().decode(MotionSkeleton.self, from: bundle.data(role: "skeleton")) : nil
        return (raw, skeleton)
    }

    /// Writes the take again from its raw frames with a new trim, filter or label. The raw
    /// frames, the capture ID, the date and the video stay as they were.
    @discardableResult
    public func rewrite(_ entry: Entry, options: MotionCapture.Options) throws -> Entry {
        try CaptureFormat.checkPerformer(options.performer)
        let bundle = try open(entry)
        let rawData = try bundle.data(role: "raw")
        let raw = try RawTake(data: rawData)
        let skeleton = raw.source == .arkit ? try JSONDecoder().decode(MotionSkeleton.self, from: bundle.data(role: "skeleton")) : nil
        guard let id = UUID(uuidString: bundle.manifest.captureId), let created = bundle.manifest.created else {
            throw CaptureError("The take's manifest has no usable ID or date.")
        }
        var next = options
        next.part = bundle.manifest.studio.part
        next.estimatedScale = options.estimatedScale ?? bundle.manifest.studio.estimatedScale
        let video = bundle.manifest.file(role: "video") == nil ? nil : try bundle.url(role: "video")
        let staged = folder.appendingPathComponent(".\(UUID().uuidString).\(CaptureFormat.motionExtension)", isDirectory: true)
        let fm = FileManager.default
        do {
            let written = try MotionCapture.write(raw: raw, rawData: rawData, skeleton: skeleton, options: next, captureId: id,
                                                  createdAt: created, app: bundle.manifest.app, device: bundle.manifest.device,
                                                  video: video, to: staged, protect: protect)
            try commit(entry, options: []) {
                _ = try fm.replaceItemAt(entry.url, withItemAt: staged)
            }
            return Entry(written, at: entry.url)
        } catch {
            try? fm.removeItem(at: staged)
            throw error
        }
    }

    public func delete(_ entry: Entry) throws {
        try delete([entry])
    }

    /// Delete only the confirmed revisions. Check the whole selection first so
    /// a known stale entry cannot cause a partially applied batch.
    public func delete(_ selection: [Entry]) throws {
        if selection.count > 1 {
            for entry in selection { _ = try open(entry) }
        }
        for entry in selection {
            try commit(entry, options: .forDeleting) {
                try FileManager.default.removeItem(at: entry.url)
            }
        }
    }

    /// Only listed takes belong to the library. Leave staging folders, unreadable
    /// bundles and unrelated files provided through Files alone.
    public func deleteAll() throws {
        try delete(entries())
    }
}
