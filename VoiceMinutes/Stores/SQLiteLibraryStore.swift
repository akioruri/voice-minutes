import Foundation
import SQLite3

extension LibraryDatabase: LibraryStore {
    func rows(_ type: String, where predicate: String = "1", _ args: [Any?] = []) throws -> [RecordRow] {
        guard let columns = RecordKey.columns[type] else { throw DatabaseError(code: SQLITE_MISUSE) }
        var rows = [RecordRow]()
        try run("SELECT recordName,\(columns.joined(separator: ",")) FROM \(type) WHERE \(predicate)", args) { stmt in
            var values = [String: Any]()
            for (index, name) in columns.enumerated() {
                let i = Int32(index + 1)
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER: values[name] = sqlite3_column_int64(stmt, i)
                case SQLITE_FLOAT: values[name] = sqlite3_column_double(stmt, i)
                case SQLITE_TEXT: values[name] = text(stmt, i)
                default: break
                }
            }
            rows.append(try RecordRow(RecordKey(type, uuid(stmt, 0)), values))
        }
        return rows
    }

    func row(_ key: RecordKey) throws -> RecordRow? {
        try rows(key.type, where: "recordName=?", [key.id.uuidString]).first
    }

    func fetch<R: LibraryRecord>(_ type: R.Type, recordName: UUID) async throws -> R? {
        try row(RecordKey(String(describing: type), recordName))?.decode(type)
    }

    func write(_ row: RecordRow, remote: Bool = false) throws {
        let key = row.key
        guard !key.columns.isEmpty else { throw DatabaseError(code: SQLITE_MISUSE) }
        if key.type == "Minutes" {
            guard try RecordKey.minutesID(row.decode(Minutes.self).meeting) == key.id else {
                throw DatabaseError(code: SQLITE_CONSTRAINT)
            }
        }
        if key.type == "Recording", let old = try self.row(key) {
            guard old.values["sha256"] as? String == row.values["sha256"] as? String,
                old.owner == row.owner
            else { throw SyncError.audioConflict }
        }
        let keys = key.columns
        let columns = keys.joined(separator: ",")
        let placeholders = keys.map { _ in "?" }.joined(separator: ",")
        let changes = keys.map { "\($0) IS NOT excluded.\($0)" }.joined(separator: " OR ")
        let assignments = keys.map { "\($0)=excluded.\($0)" }.joined(separator: ",")
        try run(
            """
            INSERT INTO \(key.type)(recordName,\(columns)) VALUES(?,\(placeholders))
            ON CONFLICT(recordName) DO UPDATE SET \(assignments) WHERE \(changes)
            """, [key.id.uuidString] + keys.map { row.values[$0] })
        if !remote && changedRows > 0 { try enqueue(key) }
    }

    func erase(_ key: RecordKey, remote: Bool = false) throws {
        guard !key.columns.isEmpty else { throw DatabaseError(code: SQLITE_MISUSE) }
        if key.type == "Meeting" {
            for child in ["Sentence", "Annotation", "Minutes", "Speaker", "Recording"] {
                let field = child == "Recording" ? "meetingID" : "meeting"
                try run("SELECT recordName FROM \(child) WHERE \(field)=?", [key.id.uuidString]) { stmt in
                    try markDeleted(RecordKey(child, uuid(stmt, 0)), remote: false)
                }
            }
            if !remote { try markDeleted(RecordKey("Recording", key.id), remote: false) }
        }
        try run("DELETE FROM \(key.type) WHERE recordName=?", [key.id.uuidString])
        try markDeleted(key, remote: remote)
    }

    func save<R: LibraryRecord>(_ record: R) async throws {
        let row = try RecordRow(record)
        if let rec = record as? Recording {
            guard try await AudioFileStore.digest(audioURL(rec)) == rec.sha256 else { throw SyncError.audioConflict }
        }
        try transaction {
            try write(row)
            try reindex(row)
        }
        try reload()
    }

    func delete<R: LibraryRecord>(_ type: R.Type, recordName: UUID) async throws {
        let key = RecordKey(String(describing: type), recordName)
        try transaction {
            let old = try row(key)
            try erase(key)
            if let old, key.type != "Meeting" { try reindex(old) }
        }
        try reload()
    }

    func audioURL(_ recording: Recording) -> URL {
        let file = recording.recordName == recording.meetingID ? "audio.m4a" : recording.recordName.uuidString + ".m4a"
        return url.deletingLastPathComponent().appendingPathComponent(
            "Meetings/\(recording.meetingID.uuidString)/\(file)")
    }

    func fileURL(for asset: RecordingAsset) async throws -> URL {
        guard let rec = try await fetch(Recording.self, recordName: asset.recordingID),
            FileManager.default.fileExists(atPath: audioURL(rec).path)
        else { throw SyncError.audioNotSynced }
        return audioURL(rec)
    }

    func saveRecording(_ recording: Recording, fileURL: URL) async throws {
        let dest = audioURL(recording)
        guard try await AudioFileStore.digest(fileURL) == recording.sha256,
            try fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(recording.fileSize)
        else { throw SyncError.audioConflict }
        if dest != fileURL { _ = try await AudioFileStore.install(fileURL, at: dest) }
        do { try await save(recording) } catch {
            if dest != fileURL { try? FileManager.default.removeItem(at: dest) }
            throw error
        }
    }

    func reindex(_ row: RecordRow) throws {
        let id =
            row.key.type == "Meeting" ? row.key.id : (row.values["meeting"] as? String).flatMap(UUID.init(uuidString:))
        if let id { try rebuildSearch(id) }
    }

    func rebuildSearch(_ id: UUID) throws {
        let name = id.uuidString
        try run("DELETE FROM searchDocuments WHERE meetingID=?", [name])
        guard let header = try row(RecordKey("Meeting", id))?.decode(Meeting.self) else { return }
        try index(id, source: "title", body: header.title)
        let details = try expanded(summary(header))
        try indexTranscript(details, previous: [])
        try index(id, source: "minutes", body: details.minutesMarkdown)
        try indexNotes(details)
    }

    func indexNotes(_ meeting: MeetingRecord) throws {
        let notes = meeting.keyNoteBlocks.map { $0.text + "\n" + $0.analysis }
        let marks = meeting.marks.map { $0.label + "\n" + $0.analysis }
        try index(meeting.id, source: "annotations", body: (notes + marks).joined(separator: "\n"))
    }
}
