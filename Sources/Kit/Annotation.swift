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
    /// Match removes get-up rows from ordinary playback. Convert the surviving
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
