import CloudKit
import Foundation

extension CloudSyncController {
    /// A new installation may need to create zones. A previously confirmed zone
    /// disappearing requires explicit recovery before reusing any cached change tags.
    func configureZones(_ current: CKSyncEngine, db: LibraryDatabase) throws {
        let known = try db.confirmedZones()
        var create = [CKSyncEngine.PendingDatabaseChange]()
        if !known.metadata { create.append(.saveZone(CKRecordZone(zoneID: LibrarySyncMapping.recordZoneID))) }
        if !known.audio { create.append(.saveZone(CKRecordZone(zoneID: LibrarySyncMapping.audioZoneID))) }
        let obsolete = current.state.pendingDatabaseChanges.filter { change in
            guard case .saveZone(let zone) = change else { return false }
            return (known.metadata && zone.zoneID == LibrarySyncMapping.recordZoneID) ||
                (known.audio && zone.zoneID == LibrarySyncMapping.audioZoneID)
        }
        if !obsolete.isEmpty { current.state.remove(pendingDatabaseChanges: obsolete) }
        if !create.isEmpty { current.state.add(pendingDatabaseChanges: create) }
    }

    /// Handles explicit deletion events, per-zone errors and operation-level errors alike.
    func handleMissingZones(_ missing: Set<CKRecordZone.ID>, explicitReset: Set<CKRecordZone.ID> = []) {
        guard let engine, let db = store.database else { return }
        do {
            let known = try db.confirmedZones()
            let library = LibrarySyncMapping.recordZoneID, recordings = LibrarySyncMapping.audioZoneID
            let metadata = explicitReset.contains(library) || (missing.contains(library) && known.metadata)
            let audio = explicitReset.contains(recordings) || (missing.contains(recordings) && known.audio)
            if metadata || audio {
                stop()
                try db.pauseAfterPurge(metadata: metadata, audio: audio)
                showPurgeWarning()
                return
            }
            if missing.contains(library) || missing.contains(recordings) {
                try configureZones(engine, db: db)
            }
        } catch {
            stop()
            settings.syncEnabled = false
            reportFailure("persist zone reset", error)
        }
    }

    static func missingZone(_ error: CKError) -> Bool {
        error.code == .zoneNotFound || error.code == .userDeletedZone
    }

    /// A top-level CKError need not identify which of the two zones disappeared.
    /// Resolve that ambiguity with a read, never by blindly saving both zones.
    func resolveMissingZones(_ current: CKSyncEngine, error: CKError) async {
        guard engine === current, let container else { return }
        do {
            let ids = [LibrarySyncMapping.recordZoneID, LibrarySyncMapping.audioZoneID]
            let result = try await container.privateCloudDatabase.recordZones(for: ids)
            guard engine === current, settings.syncEnabled else { return }
            var missing = Set<CKRecordZone.ID>()
            for id in ids {
                guard let state = result[id] else { throw error }
                if case .failure(let failure) = state {
                    guard let ck = failure as? CKError, Self.missingZone(ck) || ck.code == .unknownItem else {
                        throw failure
                    }
                    missing.insert(id)
                }
            }
            guard !missing.isEmpty else { throw error }
            handleMissingZones(missing, explicitReset: error.code == .userDeletedZone ? missing : [])
            guard engine === current else { return }
            try await current.sendChanges()
        } catch {
            if engine === current { failFetch(error) }
        }
    }
}
