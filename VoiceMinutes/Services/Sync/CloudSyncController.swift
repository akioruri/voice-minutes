import CloudKit
import CryptoKit
import Foundation
import Network
import Observation
import os

/// Drives iCloud sync of the meeting library through CKSyncEngine.
///
/// The local file library stays the source of truth while the app runs; this
/// controller mirrors it into the CloudKit private database and applies remote
/// changes back into the store. Recordings live in separate `Recording`
/// records in a separate zone. Download on demand unless opted into prefetch.
@Observable
@MainActor
final class CloudSyncController: CKSyncEngineDelegate {
    enum Status: Equatable {
        case disabled
        case unavailable
        case noAccount
        case idle
        case syncing
        case error(String)
    }

    private(set) var status: Status = .disabled
    /// Transient progress only. No placeholder meeting is ever committed to SQLite.
    var restoringTitle: String?
    /// Technical reason behind the current status, surfaced in Settings to
    /// diagnose device-only failures (entitlement probe, account status,
    /// CKError codes). Developer-facing detail, so it stays in English.
    private(set) var statusDetail: String?
    private(set) var lastSyncDate: Date?
    var downloads: [UUID: Task<Void, Error>] = [:]
    var downloadProgress: [UUID: Double] = [:]
    var downloadingMeetingIDs: Set<UUID> { Set(downloads.keys) }
    private var stagedMetadata: [CKRecord.ID: URL] = [:]
    private var failedFetch = false

    let store: MeetingStore
    let settings: AppSettings
    /// Nil while the iCloud entitlement is absent (e.g. before the developer
    /// account approval). `CKContainer(identifier:)` traps without it, so it
    /// must never be constructed unconditionally.
    let container: CKContainer?
    private(set) var engine: CKSyncEngine?
    private(set) var isRefreshing = false
    private var retired = false
    private var refreshAgain = false
    @ObservationIgnored private var connectivity: NWPathMonitor?
    private var wasOffline = false
    @ObservationIgnored private var accountObserver: NSObjectProtocol?
    private var pullingMetadata = false
    private var generation = UUID()

    private(set) var failures = [String]()
    private(set) var pendingMetadata = 0
    private(set) var pendingAudio = 0
    private(set) var pausedAudio = 0
    private(set) var failedCount = 0

    /// An idle engine alone cannot vouch for a recording still being written,
    /// an interrupted draft or a local edit still queued for delivery.
    enum LibraryStatus: String {
        case complete = "sync.status.synced"
        case textOnly = "sync.status.metadataOnly"
        case unfinished = "sync.status.unfinished"
        case preparing = "sync.status.preparing"
        case pending = "sync.status.pending"
    }

    var libraryStatus: LibraryStatus {
        if store.hasInterruptedDrafts { return .unfinished }
        if store.hasWorkInProgress { return .preparing }
        if failedCount > 0 || pendingMetadata > 0 || pendingAudio > 0 { return .pending }
        return pausedAudio > 0 ? .textOnly : .complete
    }

    private var sentJobs = [CKRecord.ID: LibraryDatabase.Change]()
    private var sentSnapshots = [CKRecord.ID: Data]()
    private var hadError = false
    private var deferredSends = Set<String>()
    private var retryTask: Task<Void, Never>?
    private var retry = SyncRetry()
    private(set) var requestedAccount: String?
    private(set) var owner: String?

    private static let log = Logger(
        subsystem: "com.akioruri.voiceminutes",
        category: "sync"
    )

    init(store: MeetingStore, settings: AppSettings) {
        self.store = store
        self.settings = settings
        let probe = CloudEntitlements.probe(containerIdentifier: Self.containerIdentifier)
        self.entitlementTrace = "\(CloudEntitlements.libraryEnvironment) / \(probe.trace)"
        if CloudEntitlements.supportsSync(in: CloudEntitlements.libraryEnvironment), probe.containers.contains(Self.containerIdentifier) {
            self.container = CKContainer(identifier: Self.containerIdentifier)
        } else {
            self.container = nil
        }
        Self.log.info(
            "entitlement probe: \(probe.trace, privacy: .public), containers: \(probe.containers, privacy: .public)"
        )
        do { try settings.loadPrompts(from: store.database) } catch { store.lastError = error.localizedDescription }
        settings.promptsChanged = { [weak store] prompts in
            guard let store, let db = store.database else { throw SyncError.syncUnavailable }
            do {
                let removed = store.folders.contains { folder in
                    guard let id = folder.promptID else { return false }
                    return !prompts.contains { $0.id == id }
                }
                try db.savePrompts(prompts)
                if removed { try store.reloadRemote() }
                store.libraryDidChange?()
            } catch {
                store.lastError = error.localizedDescription
                throw error
            }
        }
        store.libraryDidChange = { [weak self] in
            self?.noteLocalChanges()
        }
    }

    private static let containerIdentifier = LibrarySyncMapping.containerIdentifier

    /// Human-readable outcome of the entitlement probe, kept for diagnostics.
    private let entitlementTrace: String

    static func accountHash(_ id: CKRecord.ID) -> String {
        SHA256.hash(data: Data(id.recordName.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func describe(_ account: CKAccountStatus) -> String {
        switch account {
        case .available: return "available"
        case .noAccount: return "noAccount"
        case .restricted: return "restricted"
        case .couldNotDetermine: return "couldNotDetermine"
        case .temporarilyUnavailable: return "temporarilyUnavailable"
        @unknown default: return "unknown(\(account.rawValue))"
        }
    }

    // MARK: - Lifecycle

    /// Watch account changes independently of the number of library windows.
    /// A new sign-in must also be observed when there was no engine to notify us.
    func preferenceChanged() {
        guard !retired else { return }
        if settings.syncEnabled {
            if accountObserver == nil {
                accountObserver = NotificationCenter.default.addObserver(
                    forName: .CKAccountChanged, object: nil, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.settings.syncEnabled, !self.retired else { return }
                        self.stop()
                        self.requestRefresh()
                    }
                }
            }
            requestRefresh()
        } else {
            disableSync()
        }
    }

    private func stopObservingAccount() {
        if let accountObserver {
            NotificationCenter.default.removeObserver(accountObserver)
            self.accountObserver = nil
        }
    }

    private func disableSync() {
        stopObservingAccount()
        stop()
        guard let db = store.database else { return }
        do {
            let zones = try db.purgedZones()
            let audio = zones.audio ? store.meetings.filter { $0.duration > 0 && store.hasLocalAudio(for: $0) } : []
            try db.resetPurgedZones(localAudio: Set(audio.map(\.id)))
        } catch { reportFailure("zone reset", error) }
    }

    /// Starts sync when enabled, or nudges an already-running engine. Safe to
    /// call on launch, on foreground, and whenever the toggle changes.
    func refresh() async {
        guard !retired else { return }
        guard let db = store.database else {
            stop()
            return
        }
        guard settings.syncEnabled else {
            disableSync()
            return
        }

        if failedFetch {
            // Reopen at the last persisted token so a failed batch can be replayed.
            failedFetch = false
            stop()
        }
        guard let container else {
            statusDetail = "entitlement: \(entitlementTrace)"
            status = .unavailable
            Self.log.error(
                "sync unavailable — entitlement: \(self.entitlementTrace, privacy: .public)"
            )
            return
        }

        guard !isRefreshing else { return }
        let session = generation
        isRefreshing = true
        status = .syncing
        updateQueue()
        defer {
            if generation == session {
                isRefreshing = false
                if refreshAgain {
                    refreshAgain = false
                    requestRefresh()
                }
            }
        }

        // Right after install or an account switch the account can be
        // momentarily undeterminable; retry briefly before degrading.
        var account: CKAccountStatus = .couldNotDetermine
        for attempt in 1...3 {
            do {
                account = try await container.accountStatus()
                guard generation == session, settings.syncEnabled else { return }
            } catch {
                guard generation == session else { return }
                stop()
                statusDetail = "accountStatus error: \(error.localizedDescription)"
                status = .unavailable
                scheduleRetry(after: (error as? CKError)?.retryAfterSeconds)
                Self.log.error(
                    "accountStatus failed: \(error.localizedDescription, privacy: .private)"
                )
                return
            }
            if account == .available || account == .noAccount {
                break
            }
            if attempt < 3 {
                try? await Task.sleep(for: .seconds(2))
                guard generation == session, !Task.isCancelled else { return }
            }
        }
        switch account {
        case .available:
            break
        case .noAccount:
            stop()
            statusDetail = nil
            status = .noAccount
            return
        default:
            stop()
            statusDetail = "accountStatus: \(Self.describe(account))"
            status = .unavailable
            if account != .restricted { scheduleRetry(after: nil) }
            Self.log.error(
                "sync unavailable — accountStatus: \(Self.describe(account), privacy: .public)"
            )
            return
        }

        let user: CKRecord.ID
        do {
            user = try await container.userRecordID()
        } catch {
            guard generation == session else { return }
            stop()
            reportFailure("verify account", error)
            scheduleRetry(after: (error as? CKError)?.retryAfterSeconds)
            return
        }
        guard generation == session, settings.syncEnabled else { return }
        do {
            let identity = Self.accountHash(user)
            requestedAccount = nil
            let accounts = LibraryAccounts(current: db.url.deletingLastPathComponent(), defaults: UserDefaults.standard)
            do {
                try accounts.bind(identity, to: db)
            } catch SyncError.accountMismatch {
                stop()
                requestedAccount = identity
                reportFailure("account binding", SyncError.accountMismatch)
                return
            }
            // A purged A must not prevent switching to a healthy B.
            let zones = try db.purgedZones()
            if zones.metadata || zones.audio {
                stop()
                showPurgeWarning()
                return
            }
            owner = identity
        } catch {
            guard generation == session else { return }
            stop()
            reportFailure("account binding", error)
            return
        }
        deferredSends.removeAll()
        hadError = false
        statusDetail = nil
        if let engine {
            status = .syncing
            await synchronize(engine)
            return
        }

        let serialization: CKSyncEngine.State.Serialization?
        do { serialization = try loadStateSerialization(db) } catch {
            stop()
            reportFailure("read sync state", error)
            return
        }
        let configuration = CKSyncEngine.Configuration(
            database: container.privateCloudDatabase,
            stateSerialization: serialization,
            delegate: self
        )
        let engine = CKSyncEngine(configuration)
        do { try configureZones(engine, db: db) } catch {
            stop()
            reportFailure("load zones", error)
            return
        }
        self.engine = engine
        status = .syncing
        Self.log.info(
            "sync engine started for \(Self.containerIdentifier, privacy: .public)"
        )
        await synchronize(engine)
    }

    /// A manual refresh must finish receiving the latest parent before encoding pending edits.
    private func pullMetadata(_ current: CKSyncEngine) async throws {
        pullingMetadata = true
        defer { if engine === current { pullingMetadata = false } }
        try await current.fetchChanges()
        guard engine === current, !failedFetch else { return }
        if let db = store.database, let container {
            try await reconcileAudio(from: current, database: container.privateCloudDatabase, db: db)
            guard engine === current else { return }
            try db.transaction {
                try db.run("DELETE FROM syncFailures WHERE recordKey IN (SELECT recordKey FROM syncOutbox)")
                _ = try db.drainInbox()
            }
            try publishChanges()
        }
    }

    private func synchronize(_ current: CKSyncEngine) async {
        do {
            try await pullMetadata(current)
            guard engine === current, !failedFetch, settings.syncEnabled else { return }
            noteLocalChanges(sendImmediately: false)
            try await current.sendChanges()
            if engine === current {
                if UserDefaults.standard.bool(forKey: CloudEntitlements.autoDownloadKey) {
                    try await prefetchAudio(from: current)
                } else if UserDefaults.standard.bool(forKey: CloudEntitlements.optimizeKey), let db = store.database {
                    for id in try db.staleDownloads() {
                        guard engine === current, !store.isBusy else { break }
                        if let meeting = db.meetings[id], !meeting.isDeleted, store.selectedMeetingID != id,
                            store.hasLocalAudio(for: meeting)
                        {
                            await removeDownload(meeting, automatic: true)
                        }
                    }
                }
                if engine === current { finishCycle(current, afterRefresh: true) }
            }
        } catch let error as CKError where Self.missingZone(error) {
            await resolveMissingZones(current, error: error)
            if engine === current { finishCycle(current, afterRefresh: true) }
        } catch {
            if engine === current { reportFailure("sync", error) }
        }
    }

    /// SwiftUI tasks and network events can outlive the window that requested a switch.
    func retire() {
        retired = true
        stopObservingAccount()
        stop()
        store.retire()
    }

    func stop() {
        generation = UUID()
        isRefreshing = false
        refreshAgain = false
        requestedAccount = nil
        cancelDownloads()
        restoringTitle = nil
        retryTask?.cancel()
        retryTask = nil
        retry.deadline = nil
        connectivity?.cancel()
        connectivity = nil
        wasOffline = false
        deferredSends.removeAll()
        if let previous = engine {
            engine = nil
            Self.scheduleEngineWork { await previous.cancelOperations() }
        }
        failedFetch = false
        pullingMetadata = false
        owner = nil
        lastSyncDate = nil
        hadError = false
        sentJobs.removeAll()
        sentSnapshots.removeAll()
        statusDetail = nil
        status = .disabled
        updateQueue()
    }

    /// This device's upload preference never removes a cloud copy.
    func audioSyncPreferenceChanged() {
        noteLocalChanges()
        if let engine, !isRefreshing, !settings.syncAudioEnabled { finishCycle(engine) }
    }

    /// A regular Task inherits CloudKit's delegate context, even after a sleep
    /// or an actor hop. Never await this task from a delegate callback.
    @discardableResult
    nonisolated static func scheduleEngineWork(
        _ operation: @escaping @MainActor @Sendable () async -> Void
    ) -> Task<Void, Never> {
        Task.detached { await operation() }
    }

    // MARK: - Local change tracking

    /// Keep the durable counts visible even before sign-in or while offline.
    private func updateQueue() {
        guard let db = store.database else { return }
        do {
            failures = Set(try db.failures()).union(deferredSends).sorted()
            failedCount = failures.count
            let counts = try db.pendingCounts(audio: settings.syncAudioEnabled)
            pendingAudio = counts.audio
            pendingMetadata = counts.metadata
            pausedAudio = counts.pausedAudio
        } catch { failFetch(error) }
    }

    func noteLocalChanges(sendImmediately: Bool = true) {
        guard !retired, let db = store.database else { return }
        updateQueue()
        guard !failedFetch, let engine, settings.syncEnabled else { return }
        if sendImmediately && !store.hasWorkInProgress && !failures.isEmpty { requestRefresh() }
        guard !pullingMetadata else { return }
        do {
            let blocked = Set(failures)
            let pending = try db.uploadWindow(audio: settings.syncAudioEnabled, excluding: blocked)
            let desired = Set(
                pending.map { change -> CKSyncEngine.PendingRecordZoneChange in
                    change.removing ? .deleteRecord(change.key.cloudID) : .saveRecord(change.key.cloudID)
                })
            let existing = Set(engine.state.pendingRecordZoneChanges)
            let obsolete = existing.subtracting(desired)
            if !obsolete.isEmpty { engine.state.remove(pendingRecordZoneChanges: Array(obsolete)) }
            let additions = desired.subtracting(existing)
            if !additions.isEmpty { engine.state.add(pendingRecordZoneChanges: Array(additions)) }
            guard !desired.isEmpty else { return }
            if !hadError { status = .syncing }
            if sendImmediately {
                Self.scheduleEngineWork { [weak self, weak engine] in
                    guard let self, let engine, self.engine === engine,
                        self.settings.syncEnabled, !self.failedFetch
                    else { return }
                    do { try await engine.sendChanges() } catch {
                        if self.engine === engine { self.reportFailure("send", error) }
                    }
                }
            }
        } catch { failFetch(error) }
    }

    private func finishCycle(_ current: CKSyncEngine, afterRefresh: Bool = false) {
        guard !pullingMetadata, !hadError, !isRefreshing || afterRefresh else { return }
        noteLocalChanges(sendImmediately: false)
        guard !hadError, !failedFetch, failedCount == 0, pendingMetadata + pendingAudio == 0,
            current.state.pendingRecordZoneChanges.isEmpty, current.state.pendingDatabaseChanges.isEmpty
        else { return }
        retry = SyncRetry()
        retryTask?.cancel()
        retryTask = nil
        connectivity?.cancel()
        connectivity = nil
        wasOffline = false
        lastSyncDate = Date()
        statusDetail = nil
        status = .idle
    }

    static func systemFields(_ record: CKRecord) -> Data {
        let encoder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: encoder)
        encoder.finishEncoding()
        return encoder.encodedData
    }

    /// On a read, a broken archive is a cache miss. Keep the base snapshot and
    /// outbox intact and let the authoritative record repair the change tag.
    func cachedRecordForComparison(_ id: CKRecord.ID, type: String = "Recording") throws -> CKRecord? {
        do { return try cachedRecord(id, type: type) } catch let error as LibraryDatabase.DatabaseError {
            throw error
        } catch {
            reportCacheMiss("recover server fields", error)
            return nil
        }
    }

    func cachedRecord(_ id: CKRecord.ID, type: String = "Recording") throws -> CKRecord? {
        guard let uuid = UUID(uuidString: id.recordName),
            let data = try store.database?.state(RecordKey(type, uuid).name).fields, !data.isEmpty
        else { return nil }
        let decoder = try NSKeyedUnarchiver(forReadingFrom: data)
        decoder.requiresSecureCoding = true
        decoder.decodingFailurePolicy = .setErrorAndReturn
        defer { decoder.finishDecoding() }
        guard let record = CKRecord(coder: decoder), decoder.error == nil, record.recordID == id else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return record
    }

    // MARK: - CKSyncEngineDelegate

    func nextFetchChangesOptions(
        _ context: CKSyncEngine.FetchChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.FetchChangesOptions {
        var options = context.options
        let zone = LibrarySyncMapping.recordZoneID
        options.scope = .zoneIDs(options.scope.contains(zone) ? [zone] : [])
        return options
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard syncEngine === engine else { return }
        Self.log.info(
            "engine event: \(String(describing: event).prefix(100), privacy: .private)"
        )
        switch event {
        case .stateUpdate(let update):
            if !failedFetch { saveStateSerialization(update.stateSerialization) }

        case .accountChange(let change):
            handleAccountChange(change)

        case .fetchedRecordZoneChanges(let changes):
            await applyFetched(changes, from: syncEngine)

        case .fetchedDatabaseChanges(let changes):
            let deleted = Set(changes.deletions.map(\.zoneID))
            let reset = Set(changes.deletions.filter { $0.reason != .deleted }.map(\.zoneID))
            if !deleted.isEmpty { handleMissingZones(deleted, explicitReset: reset) }

        case .sentDatabaseChanges(let sent):
            for zone in sent.savedZones {
                do {
                    if zone.zoneID == LibrarySyncMapping.audioZoneID { try store.database?.markAudioZoneReady() }
                    if zone.zoneID == LibrarySyncMapping.recordZoneID { try store.database?.markMetadataZoneReady() }
                } catch { failFetch(error) }
            }
            for failure in sent.failedZoneSaves { report(failure.error) }

        case .sentRecordZoneChanges(let sent):
            await handleSent(sent, from: syncEngine)

        case .willFetchChanges, .willSendChanges:
            if !hadError { status = .syncing }

        case .didFetchChanges, .didSendChanges:
            finishCycle(syncEngine)

        case .didFetchRecordZoneChanges(let finished):
            if let error = finished.error {
                if Self.missingZone(error) {
                    handleMissingZones(
                        [finished.zoneID], explicitReset: error.code == .userDeletedZone ? [finished.zoneID] : [])
                } else {
                    report(error)
                }
            }

        default:
            break
        }
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard engine === syncEngine, !pullingMetadata, !failedFetch, settings.syncEnabled, let db = store.database
        else { return nil }
        do {
            let allowed = Set(syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) })
            var saves = [CKRecord]()
            var deletes = [CKRecord.ID]()
            let jobs = try db.uploadWindow(audio: settings.syncAudioEnabled, excluding: Set(failures))
            for job in jobs {
                let id = job.key.cloudID
                guard allowed.contains(job.removing ? .deleteRecord(id) : .saveRecord(id)) else { continue }
                if job.removing {
                    deletes.append(id)
                } else {
                    guard let row = try db.row(job.key) else { continue }
                    var file: URL?
                    if job.key.type == "Recording" {
                        guard saves.isEmpty && deletes.isEmpty else { break }
                        let recording = try row.decode(Recording.self)
                        let source: any LibraryStore = db
                        let url: URL
                        do {
                            url = try await source.fileURL(for: recording.asset)
                            guard try await AudioFileStore.digest(url) == recording.sha256 else {
                                throw SyncError.audioConflict
                            }
                        } catch {
                            guard engine === syncEngine else { return nil }
                            deferredSends.insert(job.name)
                            reportFailure("verify recording", error)
                            noteLocalChanges(sendImmediately: false)
                            return nil
                        }
                        guard engine === syncEngine, settings.syncAudioEnabled, settings.syncEnabled,
                            try db.pending(job.name)?.revision == job.revision
                        else { return nil }
                        file = url
                    }
                    let base = try cachedRecord(id, type: job.key.type)
                    let snapshot = try row.data()
                    let record = try CloudLibraryStore.prepare(row, base: base, file: file)
                    saves.append(record)
                    sentSnapshots[id] = snapshot
                }
                sentJobs[id] = job
                if saves.count + deletes.count >= 40 || job.key.type == "Recording" { break }
            }
            guard !saves.isEmpty || !deletes.isEmpty else { return nil }
            return CKSyncEngine.RecordZoneChangeBatch(
                recordsToSave: saves, recordIDsToDelete: deletes, atomicByZone: false)
        } catch {
            failFetch(error)
            return nil
        }
    }

    private func handleSent(_ sent: CKSyncEngine.Event.SentRecordZoneChanges, from syncEngine: CKSyncEngine) async {
        guard let db = store.database else { return }
        do {
            let errors =
                sent.failedRecordSaves.map { ($0.record.recordID, $0.error) }
                + sent.failedRecordDeletes.map { ($0.key, $0.value) }
            let missing = Set(errors.filter { Self.missingZone($0.1) }.map { $0.0.zoneID })
            if !missing.isEmpty {
                handleMissingZones(
                    missing, explicitReset: Set(errors.filter { $0.1.code == .userDeletedZone }.map { $0.0.zoneID }))
                guard engine === syncEngine else { return }
            }
            var received = false
            try db.transaction {
                for record in sent.savedRecords {
                    let id = record.recordID
                    guard let job = sentJobs.removeValue(forKey: id) else { continue }
                    try db.recordAcknowledgement(
                        job.name, revision: job.revision, fields: Self.systemFields(record),
                        base: sentSnapshots.removeValue(forKey: id), digest: record["sha256"] as? String)
                }
                for id in sent.deletedRecordIDs {
                    if let job = sentJobs.removeValue(forKey: id) {
                        try db.recordAcknowledgement(job.name, revision: job.revision)
                    }
                }
                for (id, error) in errors {
                    sentSnapshots[id] = nil
                    guard let job = sentJobs.removeValue(forKey: id) else { continue }
                    if job.removing && error.code == .unknownItem {
                        try db.recordAcknowledgement(job.name, revision: job.revision)
                    } else if error.code == .serverRecordChanged, let record = error.serverRecord {
                        try db.stage(record)
                        received = true
                    } else if !job.removing && error.code == .unknownItem {
                        try db.run("DELETE FROM syncRecords WHERE recordKey=?", [job.name])
                    } else {
                        deferredSends.insert(job.name)
                        try db.quarantine(job.name, message: error.localizedDescription)
                        report(error)
                    }
                }
                if received { _ = try db.drainInbox() }
            }
            if received { try publishChanges() }
            noteLocalChanges(sendImmediately: false)
        } catch { failFetch(error) }
    }

    private func requestRefresh() {
        guard !retired, settings.syncEnabled else { return }
        if isRefreshing {
            refreshAgain = true
            return
        }
        let session = generation
        Self.scheduleEngineWork { [weak self] in
            guard let self, self.generation == session, self.settings.syncEnabled else { return }
            await self.refresh()
        }
    }

    /// Retrying account verification cannot depend on an engine that isn't created yet.
    private func retryTransientFailure(_ error: Error) {
        guard let failure = error as? CKError else {
            if error is URLError { scheduleRetry(after: nil) }
            return
        }
        switch failure.code {
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited,
            .zoneBusy, .internalError, .accountTemporarilyUnavailable, .notAuthenticated:
            scheduleRetry(after: failure.retryAfterSeconds)
        default: break
        }
    }

    /// A batch shares one timer. Reconnecting can advance a network retry,
    /// but cannot shorten a server-specified wait.
    private func scheduleRetry(after requested: TimeInterval?) {
        guard !retired, settings.syncEnabled, let delay = retry.schedule(after: requested) else { return }
        let session = generation
        retryTask?.cancel()
        retryTask = Self.scheduleEngineWork { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, self.generation == session, !Task.isCancelled else { return }
            self.retryTask = nil
            self.retry.deadline = nil
            self.requestRefresh()
        }
        guard connectivity == nil else { return }
        let monitor = NWPathMonitor()
        connectivity = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            let online = path.status == .satisfied
            Self.scheduleEngineWork { [weak self, weak monitor] in
                guard let self, let monitor, self.connectivity === monitor, self.generation == session else { return }
                let returned = self.wasOffline && online
                self.wasOffline = !online
                if returned, self.retry.canReconnect() { self.requestRefresh() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "VoiceMinutes.Sync.Connectivity"))
    }

    private func handleAccountChange(_ change: CKSyncEngine.Event.AccountChange) {
        if case .signIn(let user) = change.changeType, Self.accountHash(user) == owner {
            // Only the identity verified before creating this engine may continue.
            noteLocalChanges(sendImmediately: false)
            return
        }
        stop()
        status = settings.syncEnabled ? .noAccount : .disabled
        let session = generation
        Self.scheduleEngineWork { [weak self] in
            guard self?.generation == session, !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    func reportCacheMiss(_ operation: String, _ error: Error) {
        if !hadError { statusDetail = "\(operation): \(error.localizedDescription)" }
        Self.log.warning("\(operation, privacy: .public): \(error.localizedDescription, privacy: .private)")
    }

    func reportFailure(_ operation: String, _ error: Error) {
        retryTransientFailure(error)
        hadError = true
        statusDetail = "\(operation): \(error.localizedDescription)"
        status = .error(error.localizedDescription)
        Self.log.error("\(operation, privacy: .public) failed: \(error.localizedDescription, privacy: .private)")
    }

    func failFetch(_ error: Error) {
        failedFetch = true
        reportFailure("metadata fetch", error)
    }

    private func report(_ error: CKError) {
        retryTransientFailure(error)
        hadError = true
        statusDetail = "CKError \(error.code.rawValue): \(error.localizedDescription)"
        Self.log.error(
            "sync CKError \(error.code.rawValue, privacy: .public): \(error.localizedDescription, privacy: .private)"
        )
        switch error.code {
        case .notAuthenticated, .permissionFailure, .badContainer:
            status = .unavailable
        case .quotaExceeded:
            status = .error(InterfaceLanguage.current.text("sync.error.quota"))
        case .networkUnavailable:
            status = .error(InterfaceLanguage.current.text("sync.error.network"))
        default:
            status = .error(error.localizedDescription)
        }
    }

    // MARK: - Engine state persistence

    private func saveStateSerialization(_ serialization: CKSyncEngine.State.Serialization) {
        do {
            guard let owner, let db = store.database else { throw SyncError.accountMismatch }
            try db.saveEngineState(JSONEncoder().encode(serialization), for: owner)
        } catch {
            reportFailure("save sync state", error)
        }
    }

    private func loadStateSerialization(_ db: LibraryDatabase) throws -> CKSyncEngine.State.Serialization? {
        guard let owner else { throw SyncError.accountMismatch }
        do {
            guard let data = try db.engineState(for: owner) else { return nil }
            return try JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data)
        } catch let error as LibraryDatabase.DatabaseError { throw error } catch let error as SyncError {
            throw error
        } catch {
            try db.run("DELETE FROM syncState WHERE key='engineState'")
            reportCacheMiss("discard damaged sync state", error)
            return nil
        }
    }

    func showPurgeWarning() {
        statusDetail = "CloudKit zone purged"
        Self.log.error("CloudKit zone purged")
        status = .error(InterfaceLanguage.current.text("sync.error.purged"))
    }
}

/// One backoff step per failed attempt, independent of the number of records.
struct SyncRetry {
    private var next: TimeInterval = 30
    var deadline: Date?
    private var serverDeadline: Date?

    func canReconnect(now: Date = Date()) -> Bool {
        serverDeadline.map { $0 <= now } ?? true
    }

    mutating func schedule(after requested: TimeInterval?, now: Date = Date()) -> TimeInterval? {
        let minimum = requested.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
        if minimum > 0 { serverDeadline = max(serverDeadline ?? now, now.addingTimeInterval(minimum)) }
        if let deadline, deadline >= now.addingTimeInterval(minimum) { return nil }
        let delay = deadline == nil ? max(minimum, next) : minimum
        if deadline == nil { next = min(1_800, next * 2) }
        deadline = now.addingTimeInterval(delay)
        return delay
    }
}

// MARK: - Errors

enum SyncError: LocalizedError {
    case processing
    case signInRequired
    case audioNotSynced
    case syncUnavailable
    case accountMismatch
    case audioConflict
    case unconfirmedDeletion

    var errorDescription: String? {
        switch self {
        case .processing:
            return InterfaceLanguage.current.text("sync.waitingForProcessing")
        case .signInRequired:
            return InterfaceLanguage.current.text("sync.status.noAccount")
        case .audioNotSynced:
            return InterfaceLanguage.current.text("sync.audio.notSynced")
        case .unconfirmedDeletion:
            return InterfaceLanguage.current.text("sync.unconfirmedDeletion")
        case .audioConflict:
            return InterfaceLanguage.current.text("sync.audioConflict")
        case .accountMismatch:
            return InterfaceLanguage.current.text("sync.accountMismatch")
        case .syncUnavailable:
            return InterfaceLanguage.current.text("sync.status.unavailable")
        }
    }
}
