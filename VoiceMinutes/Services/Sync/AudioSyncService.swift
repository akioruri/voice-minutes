import CloudKit
import Foundation

extension CloudSyncController {
    // MARK: - On-demand audio

    func cancelDownloads() {
        for task in downloads.values { task.cancel() }
        downloads.removeAll()
        downloadProgress.removeAll()
    }

    /// Metadata alone is not proof that an immutable recording is recoverable.
    static func verifiedAsset(_ record: CKRecord, id: UUID, expected: String?) async throws -> (url: URL, digest: String) {
        guard record.recordID == LibrarySyncMapping.audioRecordID(id),
              record.recordType == LibrarySyncMapping.audioRecordType,
              record["meetingID"] as? String == id.uuidString,
              let asset = record["asset"] as? CKAsset, let source = asset.fileURL,
              let digest = record["sha256"] as? String, LibrarySyncMapping.validDigest(digest) else {
            throw SyncError.audioNotSynced
        }
        guard expected == nil || expected == digest else { throw SyncError.audioConflict }
        guard let size = record["fileSize"] as? Int64, size > 0, try source.resourceValues(forKeys:[.fileSizeKey]).fileSize == Int(size),
              try await AudioFileStore.digest(source) == digest else { throw CocoaError(.fileReadCorruptFile) }
        return (source, digest)
    }

    /// Check for available recordings in batches without loading their assets.
    /// An absent or damaged recording must not strand all later downloads.
    func prefetchAudio(from current: CKSyncEngine) async throws {
        guard let container, let db = store.database else { return }
        let candidates = store.allMeetings.filter { $0.duration > 0 && !store.hasLocalAudio(for: $0) }
        func active() -> Bool {
            engine === current && settings.syncEnabled && UserDefaults.standard.bool(forKey: CloudEntitlements.autoDownloadKey)
        }
        for offset in stride(from: 0, to: candidates.count, by: 40) {
            guard active() else { return }
            let batch = candidates.dropFirst(offset).prefix(40)
            let ids = batch.map { LibrarySyncMapping.audioRecordID($0.id) }
            let results = try await container.privateCloudDatabase.records(for: ids, desiredKeys: ["sha256"])
            for (meeting, id) in zip(batch, ids) {
                guard active() else { return }
                guard let row = db.meetings[meeting.id], !row.isDeleted, !store.hasLocalAudio(for: row) else { continue }
                guard let result = results[id] else { throw CocoaError(.fileReadUnknown) }
                if case .failure(let error) = result {
                    if (error as? CKError)?.code == .unknownItem {
                        // A text-only meeting may never have had a remote recording.
                        if try db.state(RecordKey("Recording",meeting.id).name).digest != nil {
                            reportFailure("missing recording", SyncError.audioNotSynced)
                        }
                        continue
                    }
                    throw error
                }
                do { try await downloadAudio(for: row) }
                catch is CancellationError { continue }
                catch {
                    // downloadAudio already reported the individual error. Back
                    // off for service failures rather than retrying every file.
                    if error is CKError || error is URLError { throw error }
                }
            }
        }
    }

    /// Every waiter observes the same result, even when the user selects a new sentence.
    func downloadAudio(for meeting: MeetingRecord) async throws {
        guard settings.syncEnabled, owner != nil, let engine, let container, let db = store.database else {
            if status == .noAccount { throw SyncError.signInRequired }
            throw SyncError.syncUnavailable
        }
        if let task = downloads[meeting.id], !task.isCancelled { return try await task.value }
        let task = Task {
            let record = try await fetchAudio(meeting.id, database: container.privateCloudDatabase, from: engine)
            try Task.checkCancellation()
            let name = RecordKey("Recording",meeting.id).name
            let asset = try await Self.verifiedAsset(record, id: meeting.id, expected: db.state(name).digest)
            try Task.checkCancellation()
            guard self.engine === engine, settings.syncEnabled else { throw CancellationError() }
            guard !store.hasLocalAudio(for: meeting) else { return }
            try await store.storeDownloadedAudio(asset.url, for: meeting)
            try Task.checkCancellation()
            guard self.engine === engine, settings.syncEnabled,
                  store.meetings.contains(where: { $0.id == meeting.id && !$0.isDeleted && $0.audioFileName == meeting.audioFileName })
            else { throw CancellationError() }
            try db.transaction {
                try db.write(RecordRow(cloud:record),remote:true)
                try db.trackAudio(meeting.id, downloaded: true)
                try db.recordAcknowledgement(name, revision: nil, fields: Self.systemFields(record), digest: asset.digest)
            }
            store.audioAvailabilityChanged()
        }
        downloads[meeting.id] = task
        defer {
            if downloads[meeting.id] == task {
                downloads[meeting.id] = nil
                downloadProgress[meeting.id] = nil
            }
        }
        do {
            try await task.value
        } catch {
            if task.isCancelled || self.engine !== engine || error is CancellationError { throw CancellationError() }
            reportFailure("audio download", error)
            throw error
        }
    }

    /// Pin only after the verified asset is installed. The initiating library may
    /// have been closed or the meeting deleted during the network operation.
    func setOfflineCopy(_ pinned: Bool, for meeting: MeetingRecord) async {
        guard let db = store.database, settings.syncEnabled else { return }
        let current = engine
        do {
            if pinned && !store.hasLocalAudio(for: meeting) {
                try await downloadAudio(for: meeting)
            }
            guard store.database === db, engine === current, settings.syncEnabled, !Task.isCancelled,
                  let row = db.meetings[meeting.id], !row.isDeleted, row.audioFileName == meeting.audioFileName,
                  store.hasLocalAudio(for: row) else { return }
            guard try db.state(RecordKey("Recording",row.id).name).digest != nil else {
                throw SyncError.audioNotSynced
            }
            try db.pin(row.id, pinned)
            store.audioAvailabilityChanged()
        } catch is CancellationError {
            return
        } catch {
            guard store.database === db, engine === current else { return }
            if status != .noAccount { reportFailure("keep offline recording", error) }
            store.lastError = error.localizedDescription
        }
    }

    /// Recheck the server before evicting a verified, unchanged local copy.
    func removeDownload(_ meeting: MeetingRecord, automatic: Bool = false) async {
        guard let engine, let container, let db = store.database, settings.syncEnabled,
              !store.isBusy, downloads[meeting.id] == nil else { return }
        do {
            let id = LibrarySyncMapping.audioRecordID(meeting.id)
            guard try !db.pinned(meeting.id), try db.pending(RecordKey("Recording",meeting.id).name) == nil,
                  let confirmed = try db.state(RecordKey("Recording",meeting.id).name).digest else { throw SyncError.audioNotSynced }
            // A downloaded copy was already verified against its asset. For an original
            // or a different server version, verify the server bytes before removing it.
            let server = container.privateCloudDatabase
            let downloaded = try db.isDownloaded(meeting.id)
            let record: CKRecord
            if downloaded {
                let result = try await server.records(for: [id], desiredKeys: ["sha256", "meetingID"])
                guard let found = try result[id]?.get() else { throw SyncError.audioNotSynced }
                record = found
                guard self.engine === engine else { return }
                guard let tag = record.recordChangeTag, try cachedRecord(id)?.recordChangeTag == tag else {
                    throw SyncError.audioConflict
                }
            } else {
                guard !automatic else { return }
                record = try await server.record(for: id)
                _ = try await Self.verifiedAsset(record, id: meeting.id, expected: confirmed)
            }
            guard self.engine === engine, settings.syncEnabled else { return }
            let url = store.audioURL(for: meeting)
            let before = store.audioVersion(for: meeting)
            let digest = try await AudioFileStore.digest(url)
            guard self.engine === engine, settings.syncEnabled, !store.isBusy, downloads[meeting.id] == nil,
                  store.meetings.contains(where: { $0.id == meeting.id && !$0.isDeleted && $0.audioFileName == meeting.audioFileName })
            else { return }
            guard before != nil,
                  before == store.audioVersion(for: meeting),
                  record.recordID == id, record.recordType == LibrarySyncMapping.audioRecordType,
                  record["meetingID"] as? String == meeting.id.uuidString,
                  confirmed == digest, record["sha256"] as? String == digest, try db.state(RecordKey("Recording",meeting.id).name).digest == digest,
                  try db.pending(RecordKey("Recording",meeting.id).name) == nil else { throw SyncError.audioNotSynced }
            guard try !db.pinned(meeting.id), !UserDefaults.standard.bool(forKey: CloudEntitlements.autoDownloadKey) else { return }
            if automatic {
                guard UserDefaults.standard.bool(forKey: CloudEntitlements.optimizeKey), store.selectedMeetingID != meeting.id,
                      try db.staleDownloads().contains(meeting.id) else { return }
            }
            try FileManager.default.removeItem(at: url)
            store.audioAvailabilityChanged()
            try db.clearDownload(meeting.id)
        } catch {
            guard self.engine === engine else { return }
            reportFailure("remove download", error)
            store.lastError = error.localizedDescription
        }
    }

    private func fetchAudio(_ id: UUID, database: CKDatabase, from current: CKSyncEngine) async throws -> CKRecord {
        let operation = CKFetchRecordsOperation(recordIDs: [LibrarySyncMapping.audioRecordID(id)])
        operation.perRecordProgressBlock = { [weak self] _, fraction in
            Task { @MainActor in
                guard let self, self.engine === current, self.downloads[id] != nil else { return }
                self.downloadProgress[id] = fraction
            }
        }
        return try await withTaskCancellationHandler {
            let stream = AsyncThrowingStream<CKRecord, Error> { continuation in
                operation.perRecordResultBlock = { _, result in
                    switch result {
                    case .success(let record): continuation.yield(record)
                    case .failure(let error):
                        if (error as? CKError)?.code == .unknownItem {
                            continuation.finish(throwing: SyncError.audioNotSynced)
                        } else {
                            continuation.finish(throwing: error)
                        }
                    }
                }
                operation.fetchRecordsResultBlock = { result in
                    switch result {
                    case .success: continuation.finish()
                    case .failure(let error): continuation.finish(throwing: error)
                    }
                }
                database.add(operation)
            }
            for try await record in stream { return record }
            try Task.checkCancellation()
            throw SyncError.audioNotSynced
        } onCancel: {
            operation.cancel()
        }
    }
}
