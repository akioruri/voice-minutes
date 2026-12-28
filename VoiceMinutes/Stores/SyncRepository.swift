import CloudKit
import CryptoKit
import Foundation
import SQLite3

extension LibraryDatabase {
    func accountOwner() throws -> String? {
        var value: String?
        try run("SELECT accountHash FROM syncOwner") { value = text($0, 0) }
        return value
    }

    func bindAccount(_ account: String) throws {
        try transaction {
            try run("INSERT OR IGNORE INTO syncOwner VALUES(1,?)", [account])
            guard try accountOwner() == account else { throw SyncError.accountMismatch }
        }
    }

    func flag(_ key: String) throws -> Data? {
        var data: Data?
        try run("SELECT value FROM syncState WHERE key=?", [key]) { data = blob($0, 0) }
        return data
    }

    func setFlag(_ key: String, _ data: Data = Data([1])) throws {
        try run("INSERT OR REPLACE INTO syncState VALUES(?,?)", [key, data])
    }

    func saveEngineState(_ data: Data, for owner: String) throws {
        guard try accountOwner() == owner else { throw SyncError.accountMismatch }
        let prefix = Data((CloudEntitlements.libraryEnvironment + "." + owner).utf8)
        try setFlag("engineState", Data(SHA256.hash(data: prefix + data)) + data)
    }

    func engineState(for owner: String) throws -> Data? {
        guard try accountOwner() == owner else { throw SyncError.accountMismatch }
        guard let bytes = try flag("engineState") else { return nil }
        let prefix = Data((CloudEntitlements.libraryEnvironment + "." + owner).utf8)
        let data = Data(bytes.dropFirst(32))
        guard bytes.prefix(32) == Data(SHA256.hash(data: prefix + data)) else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    func markAudioZoneReady() throws { try setFlag("audioZone") }
    func markMetadataZoneReady() throws { try setFlag("metadataZone") }
    func confirmedZones() throws -> (metadata: Bool, audio: Bool) {
        try (flag("metadataZone") != nil, flag("audioZone") != nil)
    }
    func purgedZones() throws -> (metadata: Bool, audio: Bool) {
        try (flag("purgedMetadata") != nil, flag("purgedAudio") != nil)
    }
    func pauseAfterPurge(metadata: Bool, audio: Bool) throws {
        try transaction {
            if metadata { try setFlag("purgedMetadata") }
            if audio { try setFlag("purgedAudio") }
        }
    }
    func resetPurgedZones(localAudio: Set<UUID>) throws {
        let zones = try purgedZones()
        guard zones.metadata || zones.audio else { return }
        try transaction {
            try run("DELETE FROM syncState WHERE key='engineState'")
            for audio in [true, false] where audio ? zones.audio : zones.metadata {
                let zone = audio ? "VoiceMinutesAudio" : "VoiceMinutesLibrary"
                try run(
                    "DELETE FROM syncState WHERE key IN (?,?,?)",
                    [audio ? "audioZone" : "metadataZone", audio ? "purgedAudio" : "purgedMetadata", zone])
                for table in ["syncRecords", "syncFailures", "syncInbox", "syncOutbox"] {
                    try run("DELETE FROM \(table) WHERE recordKey GLOB ?", [zone + "/*"])
                }
                for type in RecordKey.order where (type == "Recording") == audio {
                    try run("SELECT recordName FROM \(type)") { stmt in
                        let id = try uuid(stmt, 0)
                        if !audio || localAudio.contains(id) { try enqueue(RecordKey(type, id)) }
                    }
                }
            }
        }
    }

    struct Change {
        let key: RecordKey
        let revision: String
        let removing: Bool
        var name: String { key.name }
    }

    func enqueue(_ key: RecordKey, removing: Bool = false) throws {
        if !removing { try run("DELETE FROM tombstones WHERE recordKey=?", [key.name]) }
        try run(
            "INSERT OR REPLACE INTO syncOutbox VALUES(?,?,?,?)",
            [key.name, UUID().uuidString, removing ? 1 : 0, Date().timeIntervalSince1970])
    }

    func removed(_ key: RecordKey) throws -> Bool {
        var found = false
        try run("SELECT 1 FROM tombstones WHERE recordKey=?", [key.name]) { _ in found = true }
        return found
    }

    func markDeleted(_ key: RecordKey, remote: Bool) throws {
        try run("INSERT OR REPLACE INTO tombstones VALUES(?,?)", [key.name, Date().timeIntervalSince1970])
        for table in ["syncRecords", "syncInbox", "syncFailures", "syncOutbox"] {
            try run("DELETE FROM \(table) WHERE recordKey=?", [key.name])
        }
        if !remote { try enqueue(key, removing: true) }
    }

    func pending(_ name: String) throws -> Change? {
        guard let key = RecordKey(name) else { return nil }
        var result: Change?
        try run("SELECT revision,removing FROM syncOutbox WHERE recordKey=?", [name]) {
            result = Change(key: key, revision: text($0, 0), removing: sqlite3_column_int($0, 1) != 0)
        }
        return result
    }

    func uploadWindow(audio: Bool, excluding blocked: Set<String>) throws -> [Change] {
        var jobs = [Change]()
        let excluded = String(decoding: try JSONEncoder().encode(Array(blocked)), as: UTF8.self)
        try run(
            """
            SELECT o.recordKey,revision,removing FROM syncOutbox o
            WHERE (removing=1 OR ?=1 OR o.recordKey NOT GLOB 'VoiceMinutesAudio/*')
              AND NOT EXISTS (SELECT 1 FROM syncInbox i WHERE i.recordKey=o.recordKey)
              AND o.recordKey NOT IN (SELECT value FROM json_each(?))
              AND NOT EXISTS (
                  SELECT 1 FROM Meeting m WHERE m.duration=0 AND m.recordName=CASE
                    WHEN o.recordKey GLOB '*/Meeting/*' THEN substr(o.recordKey,-36)
                    WHEN o.recordKey GLOB '*/Annotation/*' THEN (SELECT meeting FROM Annotation WHERE recordName=substr(o.recordKey,-36))
                  END AND o.removing=0)
            ORDER BY removing DESC,queuedAt,rowid LIMIT 160
            """, [audio ? 1 : 0, excluded]
        ) { r in
            guard let key = RecordKey(text(r, 0)) else { throw DatabaseError(code: SQLITE_CORRUPT) }
            let removing = sqlite3_column_int(r, 2) != 0
            jobs.append(Change(key: key, revision: text(r, 1), removing: removing))
        }
        return jobs
    }

    func pendingCounts(audio: Bool) throws -> (metadata: Int, audio: Int, pausedAudio: Int) {
        var m = 0
        var a = 0
        var p = 0
        try run("SELECT recordKey GLOB 'VoiceMinutesAudio/*',removing,count(*) FROM syncOutbox GROUP BY 1,2") { r in
            let count = Int(sqlite3_column_int64(r, 2))
            if sqlite3_column_int(r, 0) == 0 {
                m += count
            } else if audio || sqlite3_column_int(r, 1) != 0 {
                a += count
            } else {
                p += count
            }
        }
        return (m, a, p)
    }

    func state(_ name: String) throws -> (fields: Data?, base: Data?, digest: String?) {
        var result: (Data?, Data?, String?) = (nil, nil, nil)
        try run("SELECT fields,snapshot,digest FROM syncRecords WHERE recordKey=?", [name]) { r in
            result = (blob(r, 0), blob(r, 1), sqlite3_column_type(r, 2) == SQLITE_NULL ? nil : text(r, 2))
        }
        return result
    }

    func recordAcknowledgement(
        _ name: String, revision: String?, fields: Data? = nil,
        base: Data? = nil, digest: String? = nil
    ) throws {
        if let fields, let key = RecordKey(name) {
            if try removed(key) {
                try enqueue(key, removing: true)
                return
            }
            try run("INSERT OR REPLACE INTO syncRecords VALUES(?,?,?,?)", [name, fields, base, digest])
        }
        try run("DELETE FROM syncOutbox WHERE recordKey=? AND revision=?", [name, revision])
        try run("DELETE FROM syncFailures WHERE recordKey=?", [name])
    }

    func failures() throws -> [String] {
        var names = [String]()
        try run("SELECT recordKey FROM syncFailures UNION SELECT recordKey FROM syncInbox") {
            names.append(text($0, 0))
        }
        return names
    }

    func quarantine(_ name: String, message: String) throws {
        try run(
            """
            INSERT INTO syncFailures VALUES(?,?,1,unixepoch()) ON CONFLICT(recordKey) DO UPDATE SET
            message=excluded.message, attempts=attempts+1,lastAttempt=excluded.lastAttempt
            """, [name, message])
    }
}

extension RecordRow {
    var owner: UUID? {
        if key.type == "Meeting" { return key.id }
        return ((values["meeting"] ?? values["meetingID"]) as? String).flatMap(UUID.init(uuidString:))
    }
}
