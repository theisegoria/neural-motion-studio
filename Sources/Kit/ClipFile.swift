import Foundation

/// The takes of one BVH or glTF file, with a note for each animation left out.
public struct ClipFile: Sendable {
    public let takes: [ClipInput]
    public let notes: [String]

    public init(_ url: URL) throws {
        let bytes = try Data(contentsOf:url)
        try self.init(name:url.lastPathComponent,bytes:bytes,origin:ClipOrigin(beside:url,bytes:bytes))
    }

    /// A file with one animation stays one clip named after the file. A glTF with more gives
    /// a take per animation, named after it. Every take holds the same bytes, saved once.
    init(name: String, bytes: Data, origin: ClipOrigin? = nil) throws {
        let whole = ClipInput(id:UUID(),name:name,bytes:bytes,origin:origin)
        guard !whole.isBVH else { takes = [whole]; notes = []; return }
        let scene = try GLTF(bytes)
        guard scene.animations.count > 1 else { takes = [whole]; notes = []; return }
        do { _ = try scene.skeleton(everyAnimation:true) } catch {
            // Another animation moves something outside the rig, such as a camera or a prop.
            guard (try? scene.skeleton()) != nil else { throw error }
            takes = [whole]
            notes = [String(format:String(localized:"%@: only the first animation was imported. The others move nodes outside its rig."),name)]
            return
        }
        var takes = [ClipInput](), notes = [String](), used = Set<String>()
        for (i,animation) in scene.animations.enumerated() {
            let given = (animation.name ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
            let title = given.isEmpty ? "\((name as NSString).deletingPathExtension) \(i+1)" : given
            guard try scene.movesJoint(animation) else {
                notes.append(String(format:String(localized:"%@: skipped %@. It moves no joint."),name,title))
                continue
            }
            var unique = title, copy = 1
            while !used.insert(unique).inserted { copy += 1; unique = "\(title) \(copy)" }
            takes.append(ClipInput(id:UUID(),name:unique,bytes:bytes,animation:i,origin:origin))
        }
        guard !takes.isEmpty else { throw StudioError("\(name) has no animation that moves a joint.") }
        self.takes = takes
        self.notes = notes
    }
}

extension GLTF {
    /// Morph weights move no joint. Neither does a single key, which holds one pose for no time.
    func movesJoint(_ animation: Animation) throws -> Bool {
        for channel in animation.channels where ["translation","rotation"].contains(channel.target.path) {
            guard animation.samplers.indices.contains(channel.sampler) else { throw StudioError("Invalid animation channel.") }
            let times = try read(animation.samplers[channel.sampler].input,.time)
            if let last = times.last, (last*60).rounded() >= 1 { return true }
        }
        return false
    }
}
