import Foundation

nonisolated protocol AnalyzableAnnotation {
    var analysis: String { get set }
}

/// Marks and note blocks share storage. Ordering is owned by the meeting, answers by their annotation.
nonisolated struct AnnotationDraft: Identifiable, Equatable, Codable, Sendable {
    enum Kind: String, Codable { case mark, note }

    let id: UUID
    let kind: Kind
    let anchorTime: TimeInterval?
    let text: String
    let createdAt: Date
    let updatedAt: Date

    init(_ item: MeetingMark) {
        self.init(
            id: item.id, kind: .mark, anchorTime: item.time, text: item.label,
            createdAt: item.createdAt, updatedAt: item.updatedAt)
    }

    init(_ item: KeyNoteBlock) {
        self.init(
            id: item.id, kind: .note, anchorTime: item.anchorTime, text: item.text,
            createdAt: item.createdAt, updatedAt: item.updatedAt)
    }

    init(id: UUID, kind: Kind, anchorTime: TimeInterval?, text: String, createdAt: Date, updatedAt: Date) {
        self.id = id
        self.kind = kind
        self.anchorTime = anchorTime
        self.text = text
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

}
