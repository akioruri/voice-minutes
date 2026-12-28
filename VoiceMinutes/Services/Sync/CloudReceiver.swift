import CloudKit
import Foundation
import SQLite3

extension LibraryDatabase {
    /// Stage references before advancing the server cursor. Assets stay on the server.
    struct InboxEntry: Codable {
        let snapshot: Data
        let fields: Data
    }

    func stage(_ record: CKRecord) throws {
        let incoming = try RecordRow(cloud: record)
        let key = incoming.key
        let deleted = try removed(key)
        let deleting = try pending(key.name)?.removing == true
        if deleting || (deleted && ["Meeting", "Recording"].contains(key.type)) {
            try enqueue(key, removing: true)
            return
        }
        try run("DELETE FROM tombstones WHERE recordKey=?", [key.name])
        let payload = try JSONEncoder().encode(
            InboxEntry(snapshot: incoming.data(), fields: CloudSyncController.systemFields(record)))
        try run("INSERT OR REPLACE INTO syncInbox VALUES(?,?,?)", [key.name, payload, Date().timeIntervalSince1970])
    }

    private func freePosition(for key: RecordKey, owner: UUID, position: Int64) throws {
        let table = key.type
        var sibling: UUID?
        try run(
            "SELECT recordName FROM \(table) WHERE meeting=? AND position=? AND recordName<>?",
            [owner.uuidString, position, key.id.uuidString]
        ) { sibling = try uuid($0, 0) }
        guard let sibling else { return }
        let next = position < 0 ? "min(0,min(position))-1" : "max(0,max(position))+1"
        try run(
            "UPDATE \(table) SET position=(SELECT \(next) FROM \(table) WHERE meeting=?) WHERE recordName=?",
            [owner.uuidString, sibling.uuidString])
        let other = RecordKey(table, sibling)
        if let job = try pending(other.name), !job.removing { try enqueue(other) }
    }

    /// Apply parents first. Missing dependencies stay durable for the next page.
    func drainInbox(reindexing deletedOwners: Set<UUID> = []) throws -> Set<UUID> {
        var entries = [(RecordKey, InboxEntry)]()
        try run("SELECT recordKey,payload FROM syncInbox ORDER BY receivedAt") { r in
            guard let key = RecordKey(text(r, 0)), let data = blob(r, 1) else {
                throw DatabaseError(code: SQLITE_CORRUPT)
            }
            entries.append((key, try JSONDecoder().decode(InboxEntry.self, from: data)))
        }
        var changed = deletedOwners
        for type in RecordKey.order {
            for (key, entry) in entries where key.type == type {
                guard let fields = try JSONSerialization.jsonObject(with: entry.snapshot) as? [String: Any] else {
                    throw DatabaseError(code: SQLITE_CORRUPT)
                }
                var incoming = try RecordRow(key, fields)
                let owner = incoming.owner
                if let owner, let m = meetings[owner], !LibrarySyncMapping.isUploadable(m.status) { continue }
                var waiting = false
                for (field, target) in RecordKey.references.merging(
                    ["meetingID": "Meeting"], uniquingKeysWith: { a, _ in a })
                {
                    guard let raw = fields[field] as? String, let id = UUID(uuidString: raw) else { continue }
                    let parent = RecordKey(target, id)
                    if try removed(parent) {
                        if target == "Meeting" {
                            try markDeleted(key, remote: false)
                            waiting = true
                        } else {
                            incoming.values[field] = nil
                        }
                    } else if try row(parent) == nil {
                        waiting = true
                    }
                }
                if waiting { continue }
                let pending = try pending(key.name)
                if pending?.removing == true { continue }
                var keepLocal = false
                if type == "Recording", let local = try row(key),
                    local.values["sha256"] as? String != fields["sha256"] as? String
                {
                    try quarantine(key.name, message: SyncError.audioConflict.localizedDescription)
                    continue
                }
                if let local = try row(key), pending != nil {
                    let data = try state(key.name).base
                    let base = try data.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                    let newer = (local.values["updatedAt"] as? Double ?? 0) > (fields["updatedAt"] as? Double ?? 0)
                    for column in key.columns {
                        let left = local.values[column] as? NSObject
                        let right = fields[column] as? NSObject
                        let old = base[column] as? NSObject
                        if left != old && left != right && (right == old || newer) {
                            incoming.values[column] = local.values[column]
                            keepLocal = true
                        }
                    }
                }
                // A swap can span multiple pages. Move only the occupied slot and preserve both rows.
                do {
                    try run("SAVEPOINT incomingRow")
                    if let owner, ["Annotation", "Sentence"].contains(type),
                        let position = (incoming.values["position"] as? NSNumber)?.int64Value
                    {
                        try freePosition(for: key, owner: owner, position: position)
                    }
                    try write(incoming, remote: true)
                    try run("RELEASE incomingRow")
                } catch let error as DatabaseError where error.code == SQLITE_CONSTRAINT {
                    try run("ROLLBACK TO incomingRow")
                    try run("RELEASE incomingRow")
                    try quarantine(key.name, message: error.localizedDescription)
                    continue
                }
                if let owner { changed.insert(owner) }
                try recordAcknowledgement(
                    key.name, revision: keepLocal ? nil : pending?.revision, fields: entry.fields,
                    base: entry.snapshot, digest: fields["sha256"] as? String)
                try run("DELETE FROM syncInbox WHERE recordKey=?", [key.name])
            }
        }
        for id in changed { try rebuildSearch(id) }
        return changed
    }
}

extension CloudSyncController {
    func applyFetched(_ changes: CKSyncEngine.Event.FetchedRecordZoneChanges, from current: CKSyncEngine) async {
        guard let db = store.database, engine === current else { return }
        do {
            try db.transaction {
                var owners = Set<UUID>()
                for deletion in changes.deletions {
                    if let owner = try applyDeletion(deletion.recordID, type: deletion.recordType, db: db) {
                        owners.insert(owner)
                    }
                }
                for modification in changes.modifications {
                    let record = modification.record
                    guard RecordKey.columns[record.recordType] != nil, record["schemaVersion"] == nil else { continue }
                    if let latest = try cachedRecordForComparison(record.recordID, type: record.recordType) {
                        if let tag = record.recordChangeTag, latest.recordChangeTag == tag { continue }
                        if let a = record.modificationDate, let b = latest.modificationDate, a < b { continue }
                    }
                    try db.stage(record)
                }
                _ = try db.drainInbox(reindexing: owners)
            }
            try publishChanges()
            noteLocalChanges(sendImmediately: false)
        } catch { failFetch(error) }
    }

    @discardableResult
    func applyDeletion(_ id: CKRecord.ID, type: String, db: LibraryDatabase) throws -> UUID? {
        guard let uuid = UUID(uuidString: id.recordName), RecordKey.columns[type] != nil else { return nil }
        let key = RecordKey(type, uuid)
        guard key.cloudID == id else { return nil }
        let old = try db.row(key)
        try db.erase(key, remote: true)
        if type == "Meeting" {
            downloads[uuid]?.cancel()
            try db.enqueue(RecordKey("Recording", uuid), removing: true)
        }
        return type == "Recording" ? nil : old?.owner
    }

    func publishChanges() throws {
        try store.reloadRemote()
        try settings.loadPrompts(from: store.database)
    }
}
