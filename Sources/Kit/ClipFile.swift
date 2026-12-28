import Foundation

/// The takes of one BVH or glTF file, with a note for each animation left out.
public struct ClipFile: Sendable {
    struct Skipped: Sendable {
        enum Reason: Sendable { case still, outsideRig, unreadable(String) }
        let title: String
        let reason: Reason
    }

    public let takes: [ClipInput]
    let name: String
    let skipped: [Skipped]

    public var notes: [String] {
        skipped.map { item in
            switch item.reason {
            case .still: String(format:String(localized:"%@: skipped %@. It moves no joint."),name,item.title)
            case .outsideRig: String(format:String(localized:"%@: skipped %@. It moves nodes outside the rig."),name,item.title)
            case .unreadable(let why): String(format:String(localized:"%@: skipped %@. %@"),name,item.title,why)
            }
        }
    }

    /// The same notes for a report, which must not change with the language of the Mac.
    func reportNotes(path: String) -> [String] {
        skipped.map { item in
            switch item.reason {
            case .still: "\(path): skipped \(item.title). It moves no joint."
            case .outsideRig: "\(path): skipped \(item.title). It moves nodes outside the rig."
            case .unreadable(let why): "\(path): skipped \(item.title). \(why)"
            }
        }
    }

    public init(_ url: URL) throws {
        let bytes = try Data(contentsOf:url)
        try self.init(name:url.lastPathComponent,bytes:bytes,origin:ClipOrigin(beside:url,bytes:bytes))
    }

    /// A file with one animation stays one clip named after the file. A glTF with more gives
    /// a take per animation, named after it. Every take holds the same bytes.
    /// One unusable animation does not stop the others. `keepingUnreadable` leaves an animation that
    /// cannot be read in the list, for a check that reports it.
    init(name: String, bytes: Data, origin: ClipOrigin? = nil, keepingUnreadable: Bool = false) throws {
        self.name = name
        let whole = ClipInput(id:UUID(),name:name,bytes:bytes,origin:origin)
        guard !whole.isBVH else { takes = [whole]; skipped = []; return }
        let scene = try GLTF(bytes)
        guard scene.animations.count > 1 else { takes = [whole]; skipped = []; return }
        let usable = scene.usableAnimations()
        if usable.isEmpty { _ = try scene.skeleton(everyAnimation:true) }
        var takes = [ClipInput](), skipped = [Skipped](), used = Set<String>(), failure: Error?
        for (i,animation) in scene.animations.enumerated() {
            let given = (animation.name ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
            let title = given.isEmpty ? "\((name as NSString).deletingPathExtension) \(i+1)" : given
            guard usable.contains(i) else { skipped.append(Skipped(title:title,reason:.outsideRig)); continue }
            do {
                guard try scene.movesJoint(animation) else { skipped.append(Skipped(title:title,reason:.still)); continue }
                if !keepingUnreadable { _ = try GLTFCurves(scene,animation:i) }
            } catch let error as StudioError where !keepingUnreadable {
                failure = failure ?? error
                skipped.append(Skipped(title:title,reason:.unreadable(error.localizedDescription)))
                continue
            } catch where keepingUnreadable && !(error is CancellationError) {
                // Kept. Reading the take reports the reason.
            }
            var unique = title, copy = 1
            while !used.insert(unique).inserted { copy += 1; unique = "\(title) \(copy)" }
            takes.append(ClipInput(id:UUID(),name:unique,bytes:bytes,animation:i,origin:origin))
        }
        guard !takes.isEmpty else { throw failure ?? StudioError("\(name) has no animation that moves a joint.") }
        // Only the first animation fits the rig, so the file reads as it always did.
        self.takes = usable == [0] && takes.count == 1 ? [whole] : takes
        self.skipped = skipped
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
