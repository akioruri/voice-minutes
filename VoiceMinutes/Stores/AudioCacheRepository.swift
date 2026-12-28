import Foundation
import SQLite3

extension LibraryDatabase {
    // Only downloaded copies qualify for automatic eviction. Originals never do.
    func trackAudio(_ id: UUID, downloaded: Bool, now: Date = Date()) throws {
        try run(
            """
            INSERT INTO audioFiles(recordingID, downloaded, lastAccess, pinned) VALUES (?, ?, ?, 0)
            ON CONFLICT(recordingID) DO UPDATE SET downloaded=excluded.downloaded, lastAccess=excluded.lastAccess
            """, [id.uuidString, downloaded ? 1 : 0, now.timeIntervalSince1970])
    }

    func accessed(_ id: UUID) throws {
        try run(
            "UPDATE audioFiles SET lastAccess=? WHERE recordingID=?", [Date().timeIntervalSince1970, id.uuidString])
    }

    func pin(_ id: UUID, _ pinned: Bool) throws {
        try run("UPDATE audioFiles SET pinned=? WHERE recordingID=?", [pinned ? 1 : 0, id.uuidString])
        guard changedRows == 1 else { throw SyncError.audioNotSynced }
    }

    func isDownloaded(_ id: UUID) throws -> Bool {
        var value = false
        try run("SELECT downloaded FROM audioFiles WHERE recordingID=?", [id.uuidString]) {
            value = sqlite3_column_int($0, 0) != 0
        }
        return value
    }

    func pinned(_ id: UUID) throws -> Bool {
        var value = false
        try run("SELECT pinned FROM audioFiles WHERE recordingID=?", [id.uuidString]) {
            value = sqlite3_column_int($0, 0) != 0
        }
        return value
    }

    func staleDownloads() throws -> Set<UUID> {
        var ids = Set<UUID>()
        let cutoff = Date().addingTimeInterval(-30 * 86400).timeIntervalSince1970
        try run("SELECT recordingID FROM audioFiles WHERE downloaded=1 AND pinned=0 AND lastAccess<?", [cutoff]) {
            ids.insert(try uuid($0, 0))
        }
        return ids
    }

    func clearDownload(_ id: UUID) throws {
        try run("DELETE FROM audioFiles WHERE recordingID=?", [id.uuidString])
    }

}
