import CloudKit
import Foundation

extension CloudSyncController {
    /// Fetch only the recording metadata. Never download audio during a library scan.
    func reconcileAudio(from current: CKSyncEngine, database: CKDatabase, db: LibraryDatabase) async throws {
        let zone = LibrarySyncMapping.audioZoneID
        guard try db.confirmedZones().audio else { return }
        var token: CKServerChangeToken?
        if let data = try db.flag(zone.zoneName) {
            do { token = try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data) } catch {
                reportCacheMiss("invalid recording cursor", error)
            }
        }
        while engine === current, settings.syncEnabled {
            do {
                let page = try await database.recordZoneChanges(
                    inZoneWith: zone, since: token,
                    desiredKeys: RecordKey.columns["Recording"]?.filter { $0 != "asset" }, resultsLimit: 200)
                guard engine === current, settings.syncEnabled else { return }
                try db.transaction {
                    for deletion in page.deletions {
                        try applyDeletion(deletion.recordID, type: deletion.recordType, db: db)
                    }
                    for result in page.modificationResultsByID.values {
                        let record = try result.get().record
                        if record.recordType == "Recording" { try db.stage(record) }
                    }
                    _ = try db.drainInbox()
                    try db.setFlag(
                        zone.zoneName,
                        NSKeyedArchiver.archivedData(withRootObject: page.changeToken, requiringSecureCoding: true))
                }
                if !page.moreComing { return }
                token = page.changeToken
            } catch let error as CKError where error.code == .changeTokenExpired && token != nil {
                token = nil
            }
        }
    }
}
