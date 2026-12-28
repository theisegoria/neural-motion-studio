import Foundation

extension Project {
    public func origin(of clip: UUID) -> ClipOrigin? { clipInputs.first { $0.id == clip }?.origin }
}

/// What `<name>.origin.json` beside a clip says about it. Motion shows and passes on these
/// words. Nothing in the file changes how the clip is read.
public struct ClipOrigin: Codable, Equatable, Sendable {
    public enum Motion: String, Codable, Sendable { case reference, simulated, scripted }
    public enum Use: String, Codable, Sendable { case yes, no, unknown }
    public let motion: Motion?
    let commercialUse: Use?

    init(motion: Motion?, commercialUse: Use?) { self.motion = motion; self.commercialUse = commercialUse }

    /// Nil without a readable statement, or when it names the hash of another file.
    init?(beside url: URL, bytes: Data) {
        let file = url.deletingPathExtension().appendingPathExtension("origin.json")
        guard let size = try? file.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey]), size.isRegularFile == true,
              (size.fileSize ?? .max) <= 256*1024, let data = try? Data(contentsOf:file),
              let object = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else { return nil }
        if let hash = object["sha256"] as? String, hash.lowercased() != RetargetBinding.hash(bytes) { return nil }
        self.init(motion:(object["motion"] as? String).flatMap(Motion.init),
                  commercialUse:(object["commercialUse"] as? String).flatMap(Use.init))
        if motion == nil && commercialUse == nil { return nil }
    }
}
