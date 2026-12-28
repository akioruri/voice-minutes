import CloudKit
import Foundation

/// Direct access to the same records used by CKSyncEngine. Always save against a fetched change tag.
@MainActor
final class CloudLibraryStore: LibraryStore {
    private let db: CKDatabase
    init(database: CKDatabase) throws {
        guard CloudEntitlements.supportsSync(in: CloudEntitlements.libraryEnvironment), database.databaseScope == .private else {
            throw SyncError.syncUnavailable
        }
        db = database
    }

    /// Preserve cached change tags for engine sends without a redundant server read.
    static func prepare(_ row: RecordRow, base: CKRecord?, file: URL? = nil) throws -> CKRecord {
        try row.cloud(base: base, file: file)
    }

    private func existing(_ key: RecordKey) async throws -> CKRecord? {
        do { return try await db.record(for: key.cloudID) } catch let error as CKError where error.code == .unknownItem
        { return nil }
    }

    func fetch<R: LibraryRecord>(_ type: R.Type, recordName: UUID) async throws -> R? {
        let key = RecordKey(String(describing: type), recordName)
        guard let record = try await existing(key) else { return nil }
        return try RecordRow(cloud: record).decode(type)
    }

    func save<R: LibraryRecord>(_ record: R) async throws {
        let row = try RecordRow(record)
        let base = try await existing(row.key)
        _ = try await db.save(Self.prepare(row, base: base))
    }

    func delete<R: LibraryRecord>(_ type: R.Type, recordName: UUID) async throws {
        let key = RecordKey(String(describing: type), recordName)
        guard let record = try await existing(key), record.recordType == key.type else { return }
        _ = try await db.deleteRecord(withID: key.cloudID)
    }

    func fileURL(for asset: RecordingAsset) async throws -> URL {
        let record = try await db.record(for: LibrarySyncMapping.audioRecordID(asset.recordingID))
        let row = try RecordRow(cloud: record).decode(Recording.self)
        guard let url = (record["asset"] as? CKAsset)?.fileURL,
            try await AudioFileStore.digest(url) == row.sha256
        else { throw SyncError.audioConflict }
        return url
    }

    func saveRecording(_ recording: Recording, fileURL: URL) async throws {
        guard try await AudioFileStore.digest(fileURL) == recording.sha256,
            try fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(recording.fileSize)
        else { throw SyncError.audioConflict }
        let row = try RecordRow(recording)
        if let old = try await existing(row.key) {
            guard try RecordRow(cloud: old).decode(Recording.self).sha256 == recording.sha256 else {
                throw SyncError.audioConflict
            }
            return
        }
        _ = try await db.save(Self.prepare(row, base: nil, file: fileURL))
    }
}
