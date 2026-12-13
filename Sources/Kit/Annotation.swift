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
        self.id = UUID()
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
