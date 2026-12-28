import Foundation
import SQLite3

/// One writer per library. Only committed rows participate in the next diff.
final class LibraryDatabase {
    static let schemaVersion = 3
    let url: URL
    let handle: OpaquePointer
    var changedRows: Int32 { sqlite3_changes(handle) }
    private(set) var folders: [UUID: MeetingFolder] = [:]
    private(set) var meetings: [UUID: MeetingRecord] = [:]

    init(url: URL) throws {
        self.url = url
        var connection: OpaquePointer?
        let result = sqlite3_open(url.path, &connection)
        guard result == SQLITE_OK, let connection else {
            defer { sqlite3_close(connection) }
            throw DatabaseError(code: result)
        }
        handle = connection
        sqlite3_busy_timeout(handle, 2000)
        try run("PRAGMA foreign_keys = ON")
        try transaction {
            try prepareSchema()
            try reload()
        }
        try run("PRAGMA journal_mode = WAL")
    }

    deinit { sqlite3_close(handle) }

    func discardEmptyRecording(_ id: UUID) throws {
        guard let m = meetings[id], m.duration == 0, m.status == .pending else {
            throw DatabaseError(code: SQLITE_CONSTRAINT)
        }
        let details = try expanded(m)
        guard details.marks.isEmpty, details.keyNoteBlocks.isEmpty,
            details.segments.isEmpty, details.minutesMarkdown.isEmpty,
            try state(RecordKey("Meeting", id).name).fields == nil
        else { throw DatabaseError(code: SQLITE_CONSTRAINT) }
        try transaction {
            try run("DELETE FROM Meeting WHERE recordName=?", [id.uuidString])
            try run("DELETE FROM syncOutbox WHERE recordKey=?", [RecordKey("Meeting", id).name])
        }
        meetings[id] = nil
    }

    func save(folders: [MeetingFolder], meetings: [MeetingRecord]) throws {
        let fs = Set(folders.map(\.id))
        let ms = Set(meetings.map(\.id))
        guard fs.count == folders.count, ms.count == meetings.count else {
            throw DatabaseError(code: SQLITE_CONSTRAINT)
        }
        try commit(
            folders: folders.filter { self.folders[$0.id] != $0 },
            meetings: meetings.filter { self.meetings[$0.id] != $0 },
            deletedFolders: Set(self.folders.keys).subtracting(fs),
            deletedMeetings: Set(self.meetings.keys).subtracting(ms))
    }

    func commit(
        folders: [MeetingFolder] = [], meetings: [MeetingRecord] = [],
        deletedFolders: Set<UUID> = [], deletedMeetings: Set<UUID> = [], installedDigest: String? = nil
    ) throws {
        guard !folders.isEmpty || !meetings.isEmpty || !deletedFolders.isEmpty || !deletedMeetings.isEmpty else {
            return
        }
        guard Set(meetings.map(\.id)).count == meetings.count,
            Set(folders.map(\.id)).count == folders.count,
            Set(folders.map(\.id)).isDisjoint(with: deletedFolders),
            Set(folders.map(\.id)).isDisjoint(with: meetings.map(\.id)),
            folders.allSatisfy({ self.meetings[$0.id] == nil }),
            meetings.allSatisfy({ self.folders[$0.id] == nil })
        else { throw DatabaseError(code: SQLITE_CONSTRAINT) }
        try transaction {
            for id in deletedMeetings { try erase(RecordKey("Meeting", id)) }
            for id in deletedFolders {
                guard var folder = try row(RecordKey("Folder", id))?.decode(Folder.self) else { continue }
                folder.updatedAt = Date()
                folder.deletedAt = folder.updatedAt
                try write(RecordRow(folder))
            }
            for f in folders {
                try write(
                    RecordRow(
                        Folder(
                            recordName: f.id, name: f.name, prompt: f.promptID, createdAt: f.createdAt,
                            updatedAt: f.updatedAt, deletedAt: nil)))
            }
            for m in meetings {
                guard AudioFileStore.validName(m.audioFileName), !deletedMeetings.contains(m.id),
                    try !removed(RecordKey("Meeting", m.id))
                else { throw DatabaseError(code: SQLITE_CONSTRAINT) }
                let old = self.meetings[m.id]
                guard
                    m.detailsLoaded
                        || (old?.detailsLoaded == false && m.segments.isEmpty && m.marks.isEmpty
                            && m.keyNoteBlocks.isEmpty && m.minutesMarkdown.isEmpty)
                else { throw DatabaseError(code: SQLITE_MISUSE) }
                let header = Meeting(
                    recordName: m.id, folder: m.folderID, title: m.title, duration: m.duration,
                    createdAt: m.createdAt, updatedAt: m.updatedAt, deletedAt: m.deletedAt)
                try write(RecordRow(header))
                try run(
                    "INSERT OR REPLACE INTO processingJobs VALUES(?,?,?,?)",
                    [m.id.uuidString, m.status.rawValue, m.stage.rawValue, m.errorMessage])
                if m.duration > 0 && (old == nil || old?.duration == 0) {
                    let file = url.deletingLastPathComponent().appendingPathComponent(m.audioPath)
                    if FileManager.default.fileExists(atPath: file.path) {
                        let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                        let recording = Recording(
                            recordName: m.id, meetingID: m.id, duration: m.duration,
                            fileSize: Int64(bytes), sha256: try installedDigest ?? AudioFileStore.fileDigest(file),
                            asset: RecordingAsset(recordingID: m.id), createdAt: m.createdAt)
                        try write(RecordRow(recording))
                        try trackAudio(m.id, downloaded: false)
                    }
                }
                if old?.title != m.title { try index(m.id, source: "title", body: m.title) }
                if m.detailsLoaded { try writeDetails(m, previous: try old.map { try expanded($0) }) }
            }
        }
        for id in deletedMeetings { self.meetings[id] = nil }
        for id in deletedFolders { self.folders[id] = nil }
        for f in folders { self.folders[f.id] = f }
        for m in meetings { self.meetings[m.id] = m }
    }

    func summary(_ m: Meeting) -> MeetingRecord {
        var item = MeetingRecord(
            id: m.recordName, folderID: m.folder, title: m.title, createdAt: m.createdAt,
            updatedAt: m.updatedAt, duration: m.duration, audioFileName: "audio.m4a", status: .completed,
            deletedAt: m.deletedAt)
        item.detailsLoaded = false
        return item
    }

    func reload() throws {
        var fs = [UUID: MeetingFolder]()
        var ms = [UUID: MeetingRecord]()
        for row in try rows("Folder", where: "deletedAt IS NULL") {
            let f = try row.decode(Folder.self)
            fs[f.recordName] = MeetingFolder(
                id: f.recordName, name: f.name, createdAt: f.createdAt, updatedAt: f.updatedAt, promptID: f.prompt)
        }
        for row in try rows("Meeting") {
            let m = try row.decode(Meeting.self)
            var value = summary(m)
            if let old = meetings[value.id], abs(old.updatedAt.timeIntervalSince(value.updatedAt)) < 0.0011 {
                value.transcriptRevision = old.transcriptRevision
                value.minutesRevision = old.minutesRevision
            }
            ms[value.id] = value
        }
        try run("SELECT meetingID,status,stage,error FROM processingJobs") { r in
            let id = try uuid(r, 0)
            guard let status = MeetingStatus(rawValue: text(r, 1)), let stage = ProcessingStage(rawValue: text(r, 2))
            else { throw DatabaseError(code: SQLITE_CORRUPT) }
            ms[id]?.status = status
            ms[id]?.stage = stage
            ms[id]?.errorMessage = sqlite3_column_type(r, 3) == SQLITE_NULL ? nil : text(r, 3)
        }
        folders = fs
        meetings = ms
    }

    /// Cache transitions are memory-only and never enter the synchronization outbox.
    func releaseDetails(matching record: MeetingRecord) -> MeetingRecord? {
        guard meetings[record.id] == record else { return nil }
        var summary = record
        summary.detailsLoaded = false
        summary.segments = []
        summary.marks = []
        summary.keyNoteBlocks = []
        summary.minutesMarkdown = ""
        meetings[record.id] = summary
        return summary
    }

    func retainLoaded(_ record: MeetingRecord) {
        guard let stored = meetings[record.id], !stored.detailsLoaded else { return }
        var cached = stored
        cached.segments = record.segments
        cached.marks = record.marks
        cached.keyNoteBlocks = record.keyNoteBlocks
        cached.minutesMarkdown = record.minutesMarkdown
        cached.detailsLoaded = true
        meetings[record.id] = cached
    }

    func transaction(_ operation: () throws -> Void) throws {
        try run("BEGIN IMMEDIATE")
        do {
            try operation()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    func run(
        _ sql: String, _ values: [Any?] = [],
        onRow: (OpaquePointer) throws -> Void = { _ in }
    ) throws {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else { throw DatabaseError(code: result) }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32
            switch value {
            case nil:
                code = sqlite3_bind_null(statement, index)
            case let number as NSNumber:
                if CFNumberIsFloatType(number) {
                    guard number.doubleValue.isFinite else { throw DatabaseError(code: SQLITE_CONSTRAINT) }
                    code = sqlite3_bind_double(statement, index, number.doubleValue)
                } else {
                    code = sqlite3_bind_int64(statement, index, number.int64Value)
                }
            case let integer as Int:
                code = sqlite3_bind_int64(statement, index, Int64(integer))
            case let number as Double:
                guard number.isFinite else { throw DatabaseError(code: SQLITE_CONSTRAINT) }
                code = sqlite3_bind_double(statement, index, number)
            case let bytes as Data:
                guard let count = Int32(exactly: bytes.count) else { throw DatabaseError(code: SQLITE_TOOBIG) }
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                code = bytes.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, count, transient) }
            case let string as String:
                guard let count = Int32(exactly: string.utf8.count) else { throw DatabaseError(code: SQLITE_TOOBIG) }
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                code = sqlite3_bind_text(statement, index, string, count, transient)
            default:
                throw DatabaseError(code: SQLITE_MISMATCH)
            }
            guard code == SQLITE_OK else { throw DatabaseError(code: code) }
        }
        while true {
            let code = sqlite3_step(statement)
            switch code {
            case SQLITE_ROW: try onRow(statement)
            case SQLITE_DONE: return
            default: throw DatabaseError(code: code)
            }
        }
    }

    func blob(_ row: OpaquePointer, _ column: Int32) -> Data? {
        guard let pointer = sqlite3_column_blob(row, column) else { return nil }
        return Data(bytes: pointer, count: Int(sqlite3_column_bytes(row, column)))
    }

    func text(_ row: OpaquePointer, _ column: Int32) -> String {
        let bytes = sqlite3_column_text(row, column)
        let count = Int(sqlite3_column_bytes(row, column))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }

    func uuid(_ row: OpaquePointer, _ column: Int32) throws -> UUID {
        guard let id = UUID(uuidString: text(row, column)) else {
            throw DatabaseError(code: SQLITE_CORRUPT)
        }
        return id
    }

    func optionalUUID(_ row: OpaquePointer, _ column: Int32) throws -> UUID? {
        sqlite3_column_type(row, column) == SQLITE_NULL ? nil : try uuid(row, column)
    }

    func date(_ row: OpaquePointer, _ column: Int32) -> Date {
        Date(timeIntervalSince1970: sqlite3_column_double(row, column))
    }

    nonisolated struct DatabaseError: LocalizedError {
        let code: Int32
        var errorDescription: String? { String(cString: sqlite3_errstr(code)) }
    }
}
