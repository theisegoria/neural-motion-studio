import Foundation

/// A normalized playhead spans a full tick for each pose. Discrete seeks
/// target tick centres so converting back to an integer never loses a frame.
public enum ClipTimeline {
    public static func frame(at time: Double, count: Int) -> Int {
        guard count > 0, time > 0 else { return 0 }
        guard time < 1 else { return count - 1 }
        return min(count - 1, Int(time * Double(count)))
    }

    public static func time(for frame: Int, count: Int) -> Double {
        guard count > 0 else { return 0 }
        return (Double(min(count - 1, max(0, frame))) + 0.5) / Double(count)
    }

    public static func step(from position: Double, by delta: Int, count: Int) -> Double {
        guard count > 0 else { return 0 }
        let current = frame(at: position, count: count)
        let offset = min(count - 1 - current, max(-current, delta))
        return time(for: current + offset, count: count)
    }
}

/// Half-open, 60 Hz source coordinates. An empty range represents a whole take
/// outside a legacy global trim. Its embedded bytes remain available to restore.
struct ClipWindow: Codable, Equatable, Sendable {
    let start, end: Int
}

public struct ClipSpan: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let name: String
    public let sourceFrames: Int
    public let first: Int
    public let count: Int
    public let offset: Int
    public var isTrimmed: Bool { count != sourceFrames }
    public var end: Int { offset + count }
    public func contains(_ frame: Int) -> Bool { offset <= frame && frame < end }

    static func layout(_ p: Project, cuts: [Int]) throws -> [ClipSpan] {
        guard let total = cuts.last, total >= 2, cuts.count == 1 + (p.additionalClips?.count ?? 0),
              p.clipTrims == nil || p.clipTrims?.count == cuts.count else {
            throw StudioError("The clip list does not match the source files.")
        }
        try p.checkClipSettings()
        let inputs = p.clipInputs
        let start = Int(max(0, min(Double(total - 1), p["trimStart"])))
        let end = Int(min(Double(total - 1), max(0, p.values["trimEnd"] ?? Double(total - 1)))) + 1
        guard start + 1 < end else { throw StudioError("Trim requires at least two frames.") }
        var previous = 0, offset = 0
        var result: [ClipSpan] = []
        for (i, cut) in cuts.enumerated() {
            let length = cut - previous
            let range = p.clipTrims?[i] ?? ClipWindow(start: min(length, max(0, start - previous)),
                                                    end: min(length, max(0, end - previous)))
            guard range.start >= 0, range.end >= range.start, range.end <= length else {
                throw StudioError("A trim falls outside its source clip.")
            }
            let count = range.end - range.start
            guard count != 1 else { throw StudioError("Trim leaves a one-frame clip. Move the trim boundary.") }
            result.append(ClipSpan(id: inputs.isEmpty ? Project.originalClipID : inputs[i].id,
                                   name: inputs.isEmpty ? p.name : inputs[i].name,
                                   sourceFrames: length, first: range.start, count: count, offset: offset))
            previous = cut
            offset += count
        }
        guard offset > 0 else { throw StudioError("Keep at least one visible clip.") }
        return result
    }
}

public enum ClipEdit: Sendable {
    case replace([ClipInput])
    case append([ClipInput])
    case move(UUID, to: Int)
    case remove(UUID)
    /// The boundaries are inclusive, relative to the original take at 60 Hz.
    case trim(UUID, first: Int, last: Int)
    case restore(UUID)
}

extension Project {
    /// Existing v1 documents store source zero directly, without an identity.
    static let originalClipID = UUID(uuid: (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0))
    /// Every import gives its clips new identities, so this tells two opened files apart.
    public var firstClipID: UUID { primaryClipID ?? Self.originalClipID }
    var clipInputs: [ClipInput] {
        guard let input else { return [] }
        return [ClipInput(id: primaryClipID ?? Self.originalClipID, name: inputName ?? name, bytes: input,
                          animation: inputAnimation, origin: inputOrigin)]
            + (additionalClips ?? [])
    }

    func checkClipSettings() throws {
        let ids = [primaryClipID ?? Self.originalClipID] + (additionalClips ?? []).map(\.id)
        guard ids.count <= 64, Set(ids).count == ids.count else {
            throw StudioError("Use at most 64 clips, each with its own identifier.")
        }
        if let ranges = clipTrims {
            guard values["trimStart"] == nil, values["trimEnd"] == nil,
                  !ranges.isEmpty, ranges.count <= 64,
                  input == nil || ranges.count == ids.count,
                  ranges.allSatisfy({ $0.start >= 0 && $0.start <= $0.end && $0.end <= 72_000 && $0.end - $0.start != 1 }) else {
                throw StudioError("Invalid per-clip trim ranges.")
            }
        }
    }

    /// The bytes and all inputs are unchanged on failure. Expensive parsing and
    /// pose preparation belong on a worker, before a single document undo step.
    public func editingClips(_ edit: ClipEdit) throws -> Project {
        try validatedEdit(edit).project
    }

    public func validatedEdit(_ edit: ClipEdit) throws -> (project: Project, spans: [ClipSpan]) {
        try Task.checkCancellation()
        var next = self
        if case let .replace(inputs) = edit {
            guard (1...64).contains(inputs.count) else { throw StudioError("Select 1 to 64 clips.") }
            next.trainingHistory = nil
            next.mirrorPairs = nil
            next["mirror"] = 0
            next.removeTarget()
            next.marks = []
            next.matchTag = nil
            next.demoGetups = false
            next.clipTrims = nil
            for key in ["trimStart","trimEnd","leftFoot","rightFoot","cleanFeet","steadyFeet"] { next.values[key] = nil }
            next.name = inputs[0].animation == nil ? (inputs[0].name as NSString).deletingPathExtension : inputs[0].name
            next.setInputs(inputs)
            next.bvhOffsets = inputs.contains(where: \.isBVH) ? .replace : nil
        } else {
            var inputs = clipInputs
            let before: [ClipSpan]
            var appended: [ClipSpan] = []
            if case let .append(new) = edit {
                guard !inputs.isEmpty else { throw StudioError("Import the first clip before adding files.") }
                guard !new.isEmpty, inputs.count + new.count <= 64 else { throw StudioError("Select 1 to 64 clips.") }
                let oldCount = inputs.count
                // Existing BVH takes keep their reading. The first BVH in a glTF project is a new import.
                if new.contains(where: \.isBVH), !inputs.contains(where: \.isBVH) { next.bvhOffsets = .replace }
                inputs.append(contentsOf: new)
                next.setInputs(inputs)
                let cuts = try Clip.concatenate(next).segments
                before = try ClipSpan.layout(self, cuts:Array(cuts.prefix(oldCount)))
                for i in oldCount..<inputs.count {
                    let count = cuts[i] - cuts[i-1]
                    appended.append(ClipSpan(id: inputs[i].id, name: inputs[i].name, sourceFrames: count,
                                             first: 0, count: count, offset: 0))
                }
            } else {
                before = try Clip.load(self).spans
            }
            var spans = before
            func position(_ id: UUID) throws -> Int {
                guard let i = before.firstIndex(where: { $0.id == id }) else {
                    throw StudioError("The selected clip changed. Select it again.")
                }
                return i
            }
            switch edit {
            case .replace: break
            case .append: spans.append(contentsOf:appended)
            case let .move(id, destination):
                let i = try position(id)
                guard inputs.indices.contains(destination) else { throw StudioError("Choose a position in the clip list.") }
                if destination == i { return (self, before) }
                let span = spans.remove(at: i), input = inputs.remove(at: i)
                spans.insert(span, at: destination)
                inputs.insert(input, at: destination)
            case let .remove(id):
                let i = try position(id)
                guard inputs.count > 1 else { throw StudioError("Keep at least one clip in the project.") }
                inputs.remove(at: i)
                spans.remove(at: i)
            case let .trim(id, _, _), let .restore(id):
                let i = try position(id)
                let span = spans[i]
                var a = 0, b = span.sourceFrames - 1
                if case let .trim(_, first, last) = edit { a = first; b = last }
                guard a >= 0, b < span.sourceFrames, b > a else {
                    throw StudioError("Keep at least two frames inside the source clip.")
                }
                if a == span.first && b + 1 - a == span.count { return (self, before) }
                spans[i] = ClipSpan(id: id, name: span.name, sourceFrames: span.sourceFrames,
                                    first: a, count: b + 1 - a, offset: 0)
            }
            next.values["trimStart"] = nil
            next.values["trimEnd"] = nil
            next.clipTrims = spans.contains(where: \.isTrimmed) ?
                spans.map { ClipWindow(start: $0.first, end: $0.first + $0.count) } : nil
            if !inputs.isEmpty { next.setInputs(inputs) }
            try next.checkClipSettings()
            if appended.isEmpty || marks.contains(where: { $0.last >= (before.last?.end ?? 0) }) {
                next.marks = try remapMarks(from: before, to: spans)
            }
            if inputs != clipInputs { next.trainingHistory = nil }
        }
        try next.checkClipSettings()
        try Task.checkCancellation()
        let db = try Database(project: next)
        try Task.checkCancellation()
        return (next, db.clip.spans)
    }

    /// Where the stored reading matters: a BVH joint has both a nonzero OFFSET and a nonzero position channel.
    public func bvhOffsetConflicts() throws -> (root: Bool, below: Bool) {
        var result = (root: false, below: false)
        for input in clipInputs where input.isBVH {
            try Task.checkCancellation()
            var parser = try BVH(data: input.bytes)
            let joints = try parser.offsetConflicts()
            result.root = result.root || joints.contains(0)
            result.below = result.below || joints.contains { $0 != 0 }
        }
        return result
    }

    private mutating func setInputs(_ inputs: [ClipInput]) {
        primaryClipID = inputs[0].id == Self.originalClipID ? nil : inputs[0].id
        inputName = inputs[0].name
        input = inputs[0].bytes
        inputAnimation = inputs[0].animation
        inputOrigin = inputs[0].origin
        additionalClips = inputs.count == 1 ? nil : Array(inputs.dropFirst())
    }

    /// Intersect in original source coordinates. Never stretch a tag over a
    /// neighbouring take after reordering. Preserve override precedence.
    private func remapMarks(from old: [ClipSpan], to new: [ClipSpan]) throws -> [Annotation] {
        let origins = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0) })
        var result: [Annotation] = []
        for mark in marks {
            var cursor = 0, usedID = false
            for span in new {
                defer { cursor += span.count }
                guard let prior = origins[span.id], prior.count > 0, span.count > 0 else { continue }
                let first = max(span.first, prior.first + max(0, mark.first - prior.offset))
                let last = min(span.first + span.count - 1, prior.first + min(prior.count - 1, mark.last - prior.offset))
                guard first <= last else { continue }
                guard result.count < 2000 else { throw StudioError("This edit would create more than 2,000 annotations.") }
                result.append(Annotation(id: usedID ? UUID() : mark.id, first: cursor + first - span.first,
                                         last: cursor + last - span.first, tag: mark.tag, left: mark.left, right: mark.right))
                usedID = true
            }
        }
        return result
    }
}

extension Engine {
    static func editClips(_ arguments: [String], source: URL) throws -> String {
        var history = try HistoryTimeline(data:HistoryTimeline.file(source), tool:Studio.cli)
        guard history.warnings.isEmpty else {
            throw StudioError("Verify the project history before editing clips.")
        }
        let original = try Project.read(history.current)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        func report(_ spans: [ClipSpan]) throws -> String {
            String(decoding:try encoder.encode(spans), as:UTF8.self)
        }
        if arguments.count == 2 { return try report(Clip.load(original).spans) }
        guard arguments.count >= 6, arguments[arguments.count-2] == "--out" else { throw StudioError(help) }
        let destination = URL(fileURLWithPath:arguments.last!).standardizedFileURL
        guard destination.pathExtension == Studio.projectExtension,
              !history.enrolled || source.deletingLastPathComponent().standardizedFileURL == destination.deletingLastPathComponent() else {
            throw StudioError("Choose a new .nmotionproject beside the original to keep relative history references valid.")
        }
        func index(_ value: String) throws -> Int {
            guard let i = Int(value), (1...(1 + (original.additionalClips?.count ?? 0))).contains(i) else {
                throw StudioError("Use a clip number starting at 1 in the current list.")
            }
            return i - 1
        }
        func clipID() throws -> UUID {
            let i = try index(arguments[3])
            if i == 0 { return original.primaryClipID ?? Project.originalClipID }
            guard let clips = original.additionalClips else { throw StudioError(help) }
            return clips[i-1].id
        }
        let action: ClipEdit
        let title: String
        var notes = [String]()
        switch arguments[2] {
        case "--append":
            let paths = arguments[3..<(arguments.count-2)]
            guard paths.count + 1 + (original.additionalClips?.count ?? 0) <= 64 else {
                throw StudioError("A project accepts at most 64 clips.")
            }
            let files = try paths.map { try ClipFile(URL(fileURLWithPath:$0)) }
            notes = files.flatMap(\.notes)
            action = .append(files.flatMap(\.takes))
            title = "Add Clips"
        case "--remove" where arguments.count == 6:
            action = .remove(try clipID())
            title = "Remove Clip"
        case "--restore" where arguments.count == 6:
            action = .restore(try clipID())
            title = "Restore Clip"
        case "--move" where arguments.count == 7:
            action = .move(try clipID(), to:try index(arguments[4]))
            title = "Move Clip"
        case "--trim" where arguments.count == 8:
            guard let first = Int(arguments[4]), let last = Int(arguments[5]) else { throw StudioError(help) }
            action = .trim(try clipID(), first:first, last:last)
            title = "Trim Clip"
        default: throw StudioError(help)
        }
        let (updated, spans) = try original.validatedEdit(action)
        let summary = try report(spans)
        if original != updated { try history.record(updated.encoded(), op:title) }
        try history.encoded().write(to:destination, options:.withoutOverwriting)
        // The report is JSON. Keep it whole on standard output.
        for note in notes { FileHandle.standardError.write(Data((note + "\n").utf8)) }
        return summary
    }
}
