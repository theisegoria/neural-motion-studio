import Foundation

/// Inclusive source-frame range. A nil contact leaves automatic detection intact.
public struct Annotation: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let first: Int
    public let last: Int
    public internal(set) var tag: String
    public let left: Bool?
    public let right: Bool?

    public init(first: Int, last: Int, tag: String, left: Bool?, right: Bool?) {
        self.init(id: UUID(), first: first, last: last, tag: tag, left: left, right: right)
    }

    init(id: UUID, first: Int, last: Int, tag: String, left: Bool?, right: Bool?) {
        self.id = id
        self.first = first
        self.last = last
        self.tag = tag
        self.left = left
        self.right = right
    }

    public var valid: Bool { first >= 0 && last >= first && last < 72_000 && tag.utf8.count < 1024 }
}

extension Project {
    public var marks: [Annotation] {
        get { annotations ?? [] }
        set { annotations = newValue.isEmpty ? nil : newValue }
    }
}

extension Clip {
    /// Match may remove get-ups and unselected motion. Convert the surviving
    /// part of each tag to that clock using two binary searches per range.
    func timelineTags(_ marks: [Annotation]) -> [Annotation] {
        guard let sourceRows else { return marks.filter { !$0.tag.isEmpty } }
        func position(_ frame: Int) -> Int {
            var a = 0, b = sourceRows.count
            while a < b {
                let m = (a+b)/2
                if sourceRows[m] < frame { a = m+1 } else { b = m }
            }
            return a
        }
        return marks.compactMap { mark in
            guard mark.valid, !mark.tag.isEmpty else { return nil }
            let first = position(mark.first), last = position(mark.last+1)-1
            guard first <= last else { return nil }
            return Annotation(id: mark.id, first: first, last: last, tag: mark.tag, left: mark.left, right: mark.right)
        }
    }
}

extension Annotation {
    static func key(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func searchName(_ text: String) throws -> String {
        let name = key(text)
        guard !name.isEmpty, name.utf8.count < 1024, name != "getup" else {
            throw StudioError("Choose a motion tag other than getup. Keep it under 1,024 bytes.")
        }
        return name
    }
}

extension Project {
    /// Ordered by the first occurrence on the editable 60 Hz timeline.
    public var motionTags: [String] {
        var seen = Set<String>()
        return marks.sorted { $0.first < $1.first }.compactMap { mark in
            guard mark.valid, let name = try? Annotation.searchName(mark.tag),
                  seen.insert(name).inserted else { return nil }
            return name
        }
    }
}

extension Database {
    /// Filter the ordinary rows only. Contacts and derived poses are computed
    /// on the source timeline, while features and transitions use the new cuts.
    func selectingTag(_ tag: String, in project: Project) throws -> Database {
        let name = try Annotation.searchName(tag)
        var included = IndexSet()
        for mark in project.marks where mark.valid && Annotation.key(mark.tag) == name {
            included.insert(integersIn: mark.first...mark.last)
        }
        var frames = [Int](), cuts = [Int](), rows = [Int]()
        for i in clip.poses.indices {
            let row = clip.sourceRows?[i] ?? i
            guard included.contains(row) else { continue }
            if let previous = frames.last, let lastRow = rows.last,
               i != previous + 1 || clip.ends[previous] == previous || row != lastRow + 1 {
                cuts.append(frames.count)
            }
            frames.append(i)
            rows.append(row)
        }
        guard !frames.isEmpty else {
            throw StudioError("No ordinary motion has this tag. Edit the ranges in Clips or choose All motion.")
        }
        cuts.append(frames.count)
        guard cuts.count <= 64, zip([0] + cuts, cuts).allSatisfy({ $1 - $0 >= 2 }) else {
            throw StudioError("Keep 2 or more frames in each tagged interval across up to 64 intervals. Check clip and get-up boundaries.")
        }
        var selected = try Clip(names: clip.names, parents: clip.parents, poses: frames.map { clip.poses[$0] },
                                segments: cuts).assigningFeet(clip.feet)
        selected.spans = clip.spans
        selected.sourceRows = rows
        let mask = contacts.map { side in frames.map { side[$0] } }
        var db = Database(selected, threshold: Float(project["contact"]), mask: mask, cleanup: cleanup, retarget: retarget)
        db.selectedClock = FootClock(db,original:self,rows:frames)
        db.stanceGuide = StanceGuide(features:db.features,contacts:db.contacts,
                                    ends:selected.ends,clock:db.selectedClock)
        db.recovery = recovery
        db.store = store
        return db
    }
}

extension Engine {
    private struct TagReport: Encodable {
        struct Interval: Encodable {
            let first, last, sourceFirst, sourceLast: Int
        }
        let tags: [String]
        let selected: String?
        let frames: Int
        let intervals: [Interval]

        init(_ project: Project, _ clip: Clip) {
            tags = project.motionTags
            selected = project.matchTag
            frames = clip.poses.count
            intervals = clip.segments.map { end in
                let start = clip.starts[end - 1]
                return Interval(first: start, last: end - 1, sourceFirst: clip.sourceRows?[start] ?? start,
                                sourceLast: clip.sourceRows?[end - 1] ?? (end - 1))
            }
        }
    }

    static func tagCommand(_ arguments: [String], source: URL) throws -> String {
        var history = try HistoryTimeline(data: HistoryTimeline.file(source), tool: Studio.cli)
        guard history.warnings.isEmpty else {
            throw StudioError("Verify the project history before editing tags.")
        }
        let original = try Project.read(history.current)
        var project = original
        var destination: URL?
        var title = "Change motion filter"
        if arguments.count > 2 {
            guard arguments.count >= 5, arguments[arguments.count - 2] == "--out" else { throw StudioError(help) }
            let output = URL(fileURLWithPath: arguments[arguments.count - 1]).standardizedFileURL
            guard output.pathExtension == Studio.projectExtension,
                  !history.enrolled || source.deletingLastPathComponent().standardizedFileURL == output.deletingLastPathComponent() else {
                throw StudioError("Choose a new .nmotionproject beside the original to keep relative history references valid.")
            }
            destination = output
            switch arguments[2] {
            case "--all" where arguments.count == 5:
                project.matchTag = nil
            case "--only" where arguments.count == 6:
                project.matchTag = try Annotation.searchName(arguments[3])
            case "--mark" where arguments.count == 8:
                guard let first = Int(arguments[4]), let last = Int(arguments[5]) else { throw StudioError(help) }
                let name = try Annotation.searchName(arguments[3])
                let mark = Annotation(first: first, last: last, tag: name, left: nil, right: nil)
                guard mark.valid, project.marks.count < 2000, last < (try Clip.load(project)).poses.count else {
                    throw StudioError("Choose a range on the Clips timeline. Use up to 2,000 annotations.")
                }
                project.marks.append(mark)
                title = "Tag motion"
            default: throw StudioError(help)
            }
        }
        let clip = try Database(project: project).clip
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        let report = try encoder.encode(TagReport(project, clip))
        if let destination {
            if project != original { try history.record(project.encoded(), op: title) }
            try history.encoded().write(to: destination, options: .withoutOverwriting)
        }
        return String(decoding: report, as: UTF8.self)
    }
}
