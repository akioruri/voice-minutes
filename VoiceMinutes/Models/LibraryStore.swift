import Foundation

/// Shared persistence contract. Each adapter binds one account and environment.
/// References are resolved relative to VoiceMinutesLibrary.
/// Minutes uses a distinct stable UUID derived from the meeting UUID in both stores.
nonisolated protocol LibraryRecord: Codable, Sendable, Equatable {
    var recordName: UUID { get }
}

nonisolated struct RecordingAsset: Codable, Sendable, Equatable {
    let recordingID: UUID
}

@MainActor
protocol LibraryStore: AnyObject {
    func fetch<R: LibraryRecord>(_ type: R.Type, recordName: UUID) async throws -> R?
    func save<R: LibraryRecord>(_ record: R) async throws
    /// Permanent deletion. Soft delete Folder or Meeting via save with deletedAt set.
    func delete<R: LibraryRecord>(_ type: R.Type, recordName: UUID) async throws
    func fileURL(for asset: RecordingAsset) async throws -> URL
    func saveRecording(_ recording: Recording, fileURL: URL) async throws
}

nonisolated struct Prompt: LibraryRecord {
    let recordName: UUID
    var name: String
    var content: String
    var position: Int64
    var createdAt: Date
    var updatedAt: Date
}

nonisolated struct Folder: LibraryRecord {
    let recordName: UUID
    var name: String
    var prompt: UUID?
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
}

nonisolated struct Meeting: LibraryRecord {
    let recordName: UUID
    var folder: UUID?
    var title: String
    var duration: Double
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
}

nonisolated struct Recording: LibraryRecord {
    let recordName: UUID
    var meetingID: UUID
    var duration: Double
    var fileSize: Int64
    var sha256: String
    var asset: RecordingAsset
    var createdAt: Date
}

nonisolated struct Minutes: LibraryRecord {
    let recordName: UUID
    var meeting: UUID
    var markdown: String
    var createdAt: Date
    var updatedAt: Date
}

nonisolated struct Annotation: LibraryRecord {
    let recordName: UUID
    var meeting: UUID
    var content: String
    var aiContent: String?
    var timestamp: Double?
    var position: Int64
    var createdAt: Date
    var updatedAt: Date
}

nonisolated struct Speaker: LibraryRecord {
    let recordName: UUID
    var meeting: UUID
    var sourceLabel: String
    var displayName: String?
}

nonisolated struct Sentence: LibraryRecord {
    let recordName: UUID
    var meeting: UUID
    var speaker: UUID?
    var position: Int64
    var startTime: Double
    var endTime: Double
    var text: String
}
