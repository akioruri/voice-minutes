import AVFoundation
import Foundation
import Observation

/// Owns the meeting library, folder state, and the transcription pipeline.
@Observable
final class MeetingStore {
    private(set) var folders: [MeetingFolder] = []
    private(set) var meetings: [MeetingRecord] = []

    /// Extension methods commit only the referenced meeting, leaving concurrent edits to other rows intact.
    func mutateMeeting(at index: Int, _ change: (inout MeetingRecord) -> Void) {
        change(&meetings[index])
    }
    var selectedLibrary: LibrarySelection?
    var selectedMeetingID: UUID? {
        didSet {
            if let oldValue, oldValue != selectedMeetingID { releaseDetails(oldValue) }
            loadSelectedDetails()
        }
    }
    // All windows of this library must control the same microphone session.
    let recorder = AudioRecorder()
    var recordingMeetingID: UUID?
    private let imports = MeetingTaskQueue()
    let processing = MeetingTaskQueue()
    var importingCount: Int { imports.ids.count }
    var waitingCount: Int { max(0, processing.ids.count - 1) }
    private var finishingRecordings = Set<UUID>()
    var isBusy: Bool { importingCount > 0 || !processing.ids.isEmpty || !finishingRecordings.isEmpty }
    var hasWorkInProgress: Bool {
        isBusy || !analyzingBlockIDs.isEmpty || !analyzingMarkIDs.isEmpty ||
            meetings.contains(where: { $0.status == .pending || $0.status == .processing })
    }
    var canSwitchAccount: Bool { !hasWorkInProgress }

    /// A failed recording may still contain audio or typed notes. Until a
    /// duration is committed it cannot have a recoverable cloud manifest.
    var hasInterruptedDrafts: Bool {
        meetings.contains { $0.duration == 0 && $0.status == .failed }
    }

    func queuePosition(for id: UUID) -> Int? {
        processing.ids.dropFirst().firstIndex(of: id)
    }

    var chunkProgress: (completed: Int, total: Int)?
    var transcriptPreview = ""
    var processingMessage = ""
    var processingMeetingID: UUID?
    var lastError: String?

    /// Notifies the sync controller after every persisted local mutation.
    var libraryDidChange: (() -> Void)?

    private let fileManager = FileManager.default
    private let rootURL: URL
    private let meetingsDirectory: URL
    private(set) var database: LibraryDatabase?
    var isLibraryAvailable: Bool { database != nil }
    let chunker = AudioChunker()
    @ObservationIgnored private var notificationTask: Task<Void, Never>?

    static func accountRoot(_ hash: String?) -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return LibraryAccounts.root(in: support, environment: CloudEntitlements.libraryEnvironment, account: hash)
    }

    init(rootURL customRoot: URL? = nil) {
        rootURL = customRoot ?? Self.accountRoot(nil)
        meetingsDirectory = rootURL.appendingPathComponent(
            "Meetings",
            isDirectory: true
        )
        do {
            try fileManager.createDirectory(at: meetingsDirectory, withIntermediateDirectories: true)
            let library = try LibraryDatabase(
                url: rootURL.appendingPathComponent("recordings.sqlite")
            )
            database = library
            folders = library.folders.values.sorted { $0.createdAt < $1.createdAt }
            recoverMeetings(Array(library.meetings.values))
            saveLibrary()
            do { try retryFileCleanup(in: library) }
            catch { lastError = error.localizedDescription }
        } catch {
            lastError = InterfaceLanguage.current.format("error.openLibrary", error.localizedDescription)
        }
        selectedLibrary = .all
        selectedMeetingID = allMeetings.first?.id
        loadSelectedDetails()
    }

    /// A closed window, undo action or suspended task must no longer write
    /// through the old in-memory snapshot after switching accounts.
    func retire() {
        notificationTask?.cancel()
        notificationTask = nil
        libraryDidChange = nil
        database = nil
    }

    /// Only release a committed, inactive detail. Pending edits and recording controls need live children.
    private func releaseDetails(_ id: UUID) {
        guard !processing.ids.contains(id), let index = meetings.firstIndex(where: { $0.id == id }),
              meetings[index].detailsLoaded, LibrarySyncMapping.isUploadable(meetings[index].status),
              !meetings[index].marks.contains(where: { analyzingMarkIDs.contains($0.id) }),
              !meetings[index].keyNoteBlocks.contains(where: { analyzingBlockIDs.contains($0.id) }),
              let summary = database?.releaseDetails(matching: meetings[index]) else { return }
        meetings[index] = summary
    }

    private func loadSelectedDetails() {
        if let id = selectedMeetingID { _ = detailIndex(id) }
    }

    /// A keyboard command or another window can edit a row whose detail was released.
    /// Never append to the empty arrays of a list summary.
    private func detailIndex(_ id: UUID) -> Int? {
        guard let index = meetings.firstIndex(where: { $0.id == id }) else { return nil }
        if meetings[index].detailsLoaded { return index }
        do {
            meetings[index] = try completeRecord(meetings[index])
            database?.retainLoaded(meetings[index])
            return index
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func completeRecord(_ record: MeetingRecord) throws -> MeetingRecord {
        guard let database else { throw CocoaError(.fileReadUnknown) }
        return try database.expanded(record)
    }

    private(set) var searchRevision = 0

    var selectedMeeting: MeetingRecord? {
        guard let selectedMeetingID else {
            return nil
        }
        return meetings.first { $0.id == selectedMeetingID }
    }

    var selectedFolder: MeetingFolder? {
        guard let selectedFolderID else {
            return nil
        }
        return folders.first { $0.id == selectedFolderID }
    }

    var selectedFolderID: UUID? {
        guard case .folder(let id) = selectedLibrary else {
            return nil
        }
        return id
    }

    var allMeetings: [MeetingRecord] {
        meetings
            .filter { !$0.isDeleted }
            .sorted { $0.createdAt > $1.createdAt }
    }

    var recentlyDeletedMeetings: [MeetingRecord] {
        meetings
            .filter(\.isDeleted)
            .sorted {
                ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast)
            }
    }

    func meetings(in folderID: UUID) -> [MeetingRecord] {
        meetings
            .filter { $0.folderID == folderID && !$0.isDeleted }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func meetingCount(in folderID: UUID) -> Int {
        meetings.lazy.filter { $0.folderID == folderID && !$0.isDeleted }.count
    }

    func meetings(for selection: LibrarySelection?) -> [MeetingRecord] {
        switch selection {
        case .all:
            return allMeetings
        case .unfiled:
            return allMeetings.filter { $0.folderID == nil }
        case .recentlyDeleted:
            return recentlyDeletedMeetings
        case .folder(let id):
            return meetings(in: id)
        case nil:
            return []
        }
    }

    // MARK: - Folders

    @discardableResult
    func createFolder(name: String) -> UUID {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = MeetingFolder(
            name: trimmed.isEmpty
                ? InterfaceLanguage.current.text("folder.new")
                : trimmed
        )
        folders.append(folder)
        folders.sort { $0.createdAt < $1.createdAt }
        selectLibrary(.folder(folder.id))
        saveLibrary()
        return folder.id
    }

    func renameFolder(_ id: UUID, name: String, original: String? = nil) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != original,
              let index = folders.firstIndex(where: { $0.id == id }), folders[index].name != trimmed else {
            return
        }

        folders[index].name = trimmed
        folders[index].updatedAt = Date()
        saveLibrary()
    }

    func deleteFolder(_ id: UUID) {
        guard !isBusy,
              let index = folders.firstIndex(where: { $0.id == id }) else {
            return
        }

        folders.remove(at: index)
        for meetingIndex in meetings.indices where meetings[meetingIndex].folderID == id {
            meetings[meetingIndex].folderID = nil
            meetings[meetingIndex].touch()
        }

        selectLibrary(.all)
        saveLibrary()
    }

    /// Assigns a minutes-prompt override to a folder (nil = global default).
    func setFolderPrompt(_ id: UUID, promptID: UUID?) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else {
            return
        }
        folders[index].promptID = promptID
        touchFolder(id)
        saveLibrary()
    }

    // MARK: - Meeting metadata

    /// A field can lose focus after a remote rename. An untouched draft must
    /// not issue a new local write that undoes the incoming title.
    func renameMeeting(_ id: UUID, title: String, original: String? = nil) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != original,
              let index = meetings.firstIndex(where: { $0.id == id }), meetings[index].title != trimmed else {
            return
        }

        meetings[index].title = trimmed
        meetings[index].touch()
        saveLibrary(changing: id)
    }

    /// Moves a meeting into another folder, or out of every folder when nil.
    func canMoveMeeting(_ id: UUID, to folderID: UUID?) -> Bool {
        guard let meeting = meetings.first(where: { $0.id == id }),
              !meeting.isDeleted, meeting.folderID != folderID else { return false }
        return folderID.map { target in folders.contains { $0.id == target } } ?? true
    }

    /// Drag, menu and swipe moves share validation, persistence and undo.
    func moveMeeting(_ id: UUID, to folderID: UUID?, undoManager: UndoManager? = nil) {
        guard canMoveMeeting(id, to: folderID),
              let index = meetings.firstIndex(where: { $0.id == id }) else { return }
        let origin = meetings[index].folderID
        if let folderID { touchFolder(folderID) }
        meetings[index].folderID = folderID
        meetings[index].touch()
        guard saveLibrary(changing: id) else { return }

        if selectedMeetingID == id, selectedFolderID != nil || selectedLibrary == .unfiled {
            selectedMeetingID = meetings(for: selectedLibrary).first?.id
        }
        undoManager?.registerUndo(withTarget: self) { [weak undoManager] store in
            guard let current = store.meetings.first(where: { $0.id == id }),
                  current.folderID == folderID else { return }
            store.moveMeeting(id, to: origin, undoManager: undoManager)
        }
        undoManager?.setActionName(InterfaceLanguage.current.text("meeting.moveToFolder"))
    }

    func selectLibrary(_ selection: LibrarySelection?) {
        selectedLibrary = selection
        #if os(iOS)
        // A collapsed split view pushes the detail as soon as a meeting is selected.
        // Leave the list open until the user chooses a meeting.
        selectedMeetingID = nil
        #else
        selectedMeetingID = meetings(for: selection).first?.id
        #endif
    }

    func selectFolder(_ id: UUID?) {
        selectLibrary(id.map(LibrarySelection.folder))
    }

    func renameSpeaker(_ source: String, to newName: String, meetingID: UUID) {
        guard let index = detailIndex(meetingID) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        var meeting = meetings[index]
        for i in meeting.segments.indices where meeting.segments[i].speakerID == source {
            meeting.segments[i].speakerName = trimmed.isEmpty || trimmed == source ? nil : trimmed
        }
        guard meeting != meetings[index] else { return }
        meeting.touch()
        meetings[index] = meeting
        saveLibrary(changing: meetingID)
    }

    // MARK: - Meeting lifecycle

    func importAudio(from urls: [URL], folderID: UUID?, settings: AppSettings) {
        guard isLibraryAvailable else { return }
        importAudio(from: urls, folderID: folderID) { [self] id in
            await processMeeting(id: id, settings: settings)
        }
    }

    func importAudio(
        from urls: [URL],
        folderID: UUID?,
        process: @escaping @MainActor (UUID) async -> Void
    ) {
        var selectedFirst = false
        var errors: [String] = []
        for (offset, url) in urls.enumerated() {
            let id = UUID()
            imports.enqueue(id: id) { [self] in
                do {
                    let destination = try await installAudio(url, id: id, folderID: folderID)
                    if !selectedFirst {
                        selectedFirst = true
                        selectedLibrary = destination.map(LibrarySelection.folder) ?? .all
                        selectedMeetingID = id
                    }
                    processing.enqueue(id: id) { await process(id) }
                } catch {
                    removeMeetingFiles(id)
                    errors.append("\(url.lastPathComponent) — \(error.localizedDescription)")
                }
                if offset == urls.count - 1, !errors.isEmpty {
                    lastError = errors.joined(separator: "\n")
                }
            }
        }
    }

    private func installAudio(_ sourceURL: URL, id: UUID, folderID: UUID?) async throws -> UUID? {
        let hasSecurityAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if hasSecurityAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        guard let database else { throw CocoaError(.fileWriteUnknown) }
        let audioFileName = "audio.m4a"
        let destination = directoryURL(for: id).appendingPathComponent(audioFileName)
        let duration = try await AudioFileStore.writeM4A(source: sourceURL, destination: destination)
        let digest = try await AudioFileStore.digest(destination)
        // A folder can be deleted by another device while the file is being copied.
        let folderID = folderID.flatMap { id in database.folders[id]?.id }
        let record = MeetingRecord(
            id: id,
            folderID: folderID,
            title: sourceURL.deletingPathExtension().lastPathComponent,
            duration: duration,
            audioFileName: audioFileName
        )
        try database.commit(meetings: [record], installedDigest: digest)
        meetings.insert(record, at: 0)
        notifyLibraryChange(coalescing: false)
        return folderID
    }

    // MARK: - Recording

    /// Creates the meeting record the moment recording starts, so the detail
    /// view opens right away and key notes can be typed while the meeting is
    /// still in progress.
    @discardableResult
    func beginRecording(folderID: UUID?) -> UUID? {
        let title = InterfaceLanguage.current.format(
            "meeting.generatedTitle",
            Self.formattedTitleDate(Date())
        )
        let record = MeetingRecord(
            folderID: folderID,
            title: title,
            audioFileName: "audio.m4a",
            status: .pending
        )
        meetings.insert(record, at: 0)
        do {
            try fileManager.createDirectory(at: directoryURL(for: record.id), withIntermediateDirectories: true)
        } catch {
            meetings.removeAll { $0.id == record.id }
            lastError = error.localizedDescription
            return nil
        }

        if let folderID {
            selectedLibrary = .folder(folderID)
        } else {
            // Surface the unfiled recording in All Minutes.
            selectedLibrary = .all
        }
        guard saveLibrary(changing: record.id) else {
            removeMeetingFiles(record.id)
            return nil
        }
        selectedMeetingID = record.id
        return record.id
    }

    func draftURL(for id: UUID) -> URL {
        directoryURL(for: id).appendingPathComponent("draft.m4a")
    }

    /// Attaches the finished recording to the meeting created by
    /// `beginRecording` and starts the processing pipeline.
    func finishRecording(
        meetingID: UUID,
        recordingURL: URL,
        settings: AppSettings,
        waitForProcessing: Bool = true
    ) async {
        guard let record = meetings.first(where: { $0.id == meetingID && $0.duration == 0 }),
              let database, finishingRecordings.insert(meetingID).inserted else { return }
        defer { finishingRecordings.remove(meetingID) }
        do {
            let duration = try await AudioFileStore.commit(recordingURL, at: audioURL(for: record))
            let digest = try await AudioFileStore.digest(audioURL(for:record))
            guard let index = meetings.firstIndex(where: { $0.id == meetingID }) else {
                removeMeetingFiles(meetingID)
                return
            }
            meetings[index].duration = duration
            meetings[index].touch()
            try database.commit(meetings: [meetings[index]], installedDigest: digest)
            libraryDidChange?()
        } catch {
            if let index = meetings.firstIndex(where: { $0.id == meetingID }) {
                meetings[index].status = .failed
                meetings[index].errorMessage = error.localizedDescription
                meetings[index].touch()
                saveLibrary(changing: meetingID)
            }
            lastError = error.localizedDescription
            return
        }

        // A Live Activity intent must wait for the file and database commit,
        // but a network transcription can outlive its execution window.
        let task = enqueueProcessing(id: meetingID, settings: settings)
        if waitForProcessing { await task.value }
    }

    /// Permission denial can race with typing in the already visible meeting.
    /// Only an actually empty, never-started recording may be discarded.
    func cancelRecording(meetingID: UUID) {
        guard !finishingRecordings.contains(meetingID), let database,
              let index = detailIndex(meetingID), meetings[index].status == .pending,
              meetings[index].duration == 0 else { return }
        let record = meetings[index]
        if !record.keyNoteBlocks.isEmpty || !record.marks.isEmpty || hasLocalAudio(for: record) ||
            fileManager.fileExists(atPath: draftURL(for: meetingID).path) {
            meetings[index].status = .failed
            meetings[index].errorMessage = InterfaceLanguage.current.text("error.recordingInterrupted")
            meetings[index].touch()
            saveLibrary(changing: meetingID)
            return
        }
        do { try database.discardEmptyRecording(meetingID) }
        catch {
            lastError = InterfaceLanguage.current.format("error.saveLibrary", error.localizedDescription)
            return
        }
        meetings.remove(at: index)
        if selectedMeetingID == meetingID {
            selectedMeetingID = meetings(for: selectedLibrary).first?.id
        }
        removeMeetingFiles(meetingID)
        searchRevision &+= 1
    }

    // MARK: - Key notes & marks

    /// Adds a key-note block, optionally after a given block (Cmd+Enter) and
    /// optionally anchored to a mark's time. Returns the new block's id so
    /// the editor can focus it.
    @discardableResult
    func addBlock(
        to meetingID: UUID,
        after blockID: UUID? = nil,
        anchorTime: TimeInterval? = nil,
        text: String = ""
    ) -> UUID? {
        guard let index = detailIndex(meetingID) else {
            return nil
        }
        let block = KeyNoteBlock(text: text, anchorTime: anchorTime)
        if let blockID,
           let position = meetings[index].keyNoteBlocks.firstIndex(
               where: { $0.id == blockID }
           ) {
            meetings[index].keyNoteBlocks.insert(block, at: position + 1)
        } else {
            meetings[index].keyNoteBlocks.append(block)
        }
        meetings[index].touch()
        return saveLibrary(changing: meetingID, coalesceNotifications: true) ? block.id : nil
    }

    /// A focused editor can still be composing against the previous revision.
    /// Preserve the intervening edit in the same transaction as the next keystroke.
    private func preserveInterveningEdit(_ annotation: AnnotationDraft, replacing draft: String?, at index: Int) {
        guard let draft, draft != annotation.text, !annotation.text.isEmpty else { return }
        let copy = LibraryMerge.conflictCopy(annotation)
        guard !meetings[index].keyNoteBlocks.contains(where: { $0.id == copy.id }) else { return }
        meetings[index].keyNoteBlocks.append(copy)
    }

    /// Persist text and its outbox revision together before returning to the editor.
    @discardableResult
    func updateBlockText(_ text: String, blockID: UUID, meetingID: UUID, replacing draft: String? = nil) -> Bool {
        guard let index = detailIndex(meetingID),
              let blockIndex = meetings[index].keyNoteBlocks.firstIndex(
                  where: { $0.id == blockID }
              ) else {
            return false
        }
        let current = meetings[index].keyNoteBlocks[blockIndex]
        guard current.text != text, draft != text else { return true }
        preserveInterveningEdit(AnnotationDraft(current), replacing: draft, at: index)
        meetings[index].keyNoteBlocks[blockIndex].text = text
        meetings[index].keyNoteBlocks[blockIndex].touch()
        meetings[index].touch()
        return saveLibrary(changing: meetingID, coalesceNotifications: true)
    }

    func deleteBlock(blockID: UUID, meetingID: UUID) {
        guard let index = detailIndex(meetingID) else {
            return
        }
        meetings[index].keyNoteBlocks.removeAll { $0.id == blockID }
        meetings[index].touch()
        saveLibrary(changing: meetingID)
    }

    func setBlockAnalysis(_ analysis: String, blockID: UUID, meetingID: UUID, model: String = "") {
        guard let index = detailIndex(meetingID),
              let blockIndex = meetings[index].keyNoteBlocks.firstIndex(
                  where: { $0.id == blockID }
              ) else {
            return
        }
        meetings[index].keyNoteBlocks[blockIndex].analysis = analysis
        meetings[index].keyNoteBlocks[blockIndex].touch()
        meetings[index].touch()
        saveLibrary(changing: meetingID)
    }

    /// Drops a time mark at the current recording position.
    @discardableResult
    func addMark(to meetingID: UUID, time: TimeInterval) -> UUID? {
        guard let index = detailIndex(meetingID) else {
            return nil
        }
        let mark = MeetingMark(time: time)
        meetings[index].marks.append(mark)
        meetings[index].marks.sort { $0.time < $1.time }
        meetings[index].touch()
        return saveLibrary(changing: meetingID) ? mark.id : nil
    }

    @discardableResult
    func updateMarkLabel(_ label: String, markID: UUID, meetingID: UUID, replacing draft: String? = nil) -> Bool {
        guard let index = detailIndex(meetingID),
              let markIndex = meetings[index].marks.firstIndex(
                  where: { $0.id == markID }
              ) else {
            return false
        }
        let current = meetings[index].marks[markIndex]
        guard current.label != label, draft != label else { return true }
        preserveInterveningEdit(AnnotationDraft(current), replacing: draft, at: index)
        meetings[index].marks[markIndex].label = label
        meetings[index].marks[markIndex].updatedAt = Date()
        meetings[index].touch()
        return saveLibrary(changing: meetingID, coalesceNotifications: true)
    }

    func deleteMark(markID: UUID, meetingID: UUID) {
        guard let index = detailIndex(meetingID) else {
            return
        }
        meetings[index].marks.removeAll { $0.id == markID }
        meetings[index].touch()
        saveLibrary(changing: meetingID)
    }

    /// Converts a mark into an anchored block (time becomes the anchor,
    /// label the text) and removes the mark. Returns the new block's id.
    @discardableResult
    func convertMark(markID: UUID, meetingID: UUID) -> UUID? {
        guard let index = detailIndex(meetingID),
              let mark = meetings[index].marks.first(where: { $0.id == markID }) else {
            return nil
        }
        let block = KeyNoteBlock(converting: mark)
        meetings[index].marks.removeAll { $0.id == markID }
        meetings[index].keyNoteBlocks.append(block)
        meetings[index].touch()
        return saveLibrary(changing: meetingID) ? block.id : nil
    }

    // MARK: - Key-point analysis

    private(set) var analyzingBlockIDs: Set<UUID> = []
    private(set) var blockAnalysisErrors: [UUID: String] = [:]

    /// Runs the LLM explanation for one block. Independent of the main
    /// pipeline: several blocks can analyze concurrently.
    func analyzeBlock(meetingID: UUID, blockID: UUID, settings: AppSettings) async {
        guard settings.isSummaryConfigured,
              await settings.cloudPermissions.authorize(destinations: { [settings.textDestination] }) else { return }
        guard let meeting = meetings.first(where: { $0.id == meetingID && !$0.isDeleted }),
              meeting.status == .completed,
              let block = meeting.keyNoteBlocks.first(where: { $0.id == blockID }),
              !block.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !analyzingBlockIDs.contains(blockID) else {
            return
        }
        let transcript = meeting.segments.map(\.attributedText).joined(separator: "\n")
        guard !transcript.isEmpty else {
            return
        }
        guard settings.isSummaryConfigured else {
            blockAnalysisErrors[blockID] = InterfaceLanguage.current.text(
                "error.configureProviders"
            )
            return
        }

        analyzingBlockIDs.insert(blockID)
        defer { analyzingBlockIDs.remove(blockID) }
        blockAnalysisErrors[blockID] = nil
        let serviceModel = settings.summaryProvider.rawValue + "/" + settings.summaryModel
        let service = CloudAIService(
            provider: settings.summaryProvider,
            configuration: settings.summaryConfiguration,
            promptTemplate: settings.promptTemplate
        )
        do {
            let analysis = try await service.analyzeKeyPoint(
                transcript: transcript,
                keyPoint: block.text,
                promptTemplate: settings.keyPointPromptTemplate
            )
            guard let latest = meetings.first(where: { $0.id == meetingID }),
                  latest.transcriptRevision == meeting.transcriptRevision,
                  latest.keyNoteBlocks.contains(block) else { return }
            setBlockAnalysis(analysis, blockID: blockID, meetingID: meetingID, model: serviceModel)
        } catch {
            blockAnalysisErrors[blockID] = error.localizedDescription
        }
    }

    // MARK: - Time-mark analysis

    private(set) var analyzingMarkIDs: Set<UUID> = []
    private(set) var markAnalysisErrors: [UUID: String] = [:]

    /// Summarizes the transcript window around a mark with the editable
    /// mark prompt; the label (if any) rides along as extra context.
    func analyzeMark(meetingID: UUID, markID: UUID, settings: AppSettings) async {
        guard settings.isSummaryConfigured,
              await settings.cloudPermissions.authorize(destinations: { [settings.textDestination] }) else { return }
        guard let meeting = meetings.first(where: { $0.id == meetingID && !$0.isDeleted }),
              meeting.status == .completed,
              let mark = meeting.marks.first(where: { $0.id == markID }),
              !analyzingMarkIDs.contains(markID) else {
            return
        }
        guard !meeting.segments.isEmpty else {
            return
        }
        guard settings.isSummaryConfigured else {
            markAnalysisErrors[markID] = InterfaceLanguage.current.text(
                "error.configureProviders"
            )
            return
        }

        analyzingMarkIDs.insert(markID)
        defer { analyzingMarkIDs.remove(markID) }
        markAnalysisErrors[markID] = nil
        let nearby = meeting.segments.filter { $0.start <= mark.time + 120 && $0.end >= mark.time - 120 }
        let window = (nearby.isEmpty ? meeting.segments : nearby).map(\.attributedText).joined(separator: "\n")
        let timeLabel = MeetingRowView.formatDuration(mark.time)
        let keyPoint = mark.label.isEmpty
            ? "[time point \(timeLabel)]"
            : "[time point \(timeLabel)] \(mark.label)"
        let serviceModel = settings.summaryProvider.rawValue + "/" + settings.summaryModel
        let service = CloudAIService(
            provider: settings.summaryProvider,
            configuration: settings.summaryConfiguration,
            promptTemplate: settings.promptTemplate
        )
        do {
            let analysis = try await service.analyzeKeyPoint(
                transcript: window,
                keyPoint: keyPoint,
                promptTemplate: settings.markPromptTemplate
            )
            guard let latest = meetings.first(where: { $0.id == meetingID }),
                  latest.transcriptRevision == meeting.transcriptRevision,
                  latest.marks.contains(mark) else { return }
            setMarkAnalysis(analysis, markID: markID, meetingID: meetingID, model: serviceModel)
        } catch {
            markAnalysisErrors[markID] = error.localizedDescription
        }
    }

    func setMarkAnalysis(_ analysis: String, markID: UUID, meetingID: UUID, model: String = "") {
        guard let index = detailIndex(meetingID),
              let markIndex = meetings[index].marks.firstIndex(
                  where: { $0.id == markID }
              ) else {
            return
        }
        meetings[index].marks[markIndex].analysis = analysis
        meetings[index].marks[markIndex].updatedAt = Date()
        meetings[index].touch()
        saveLibrary(changing: meetingID)
    }

    /// Default behavior: once the transcript is ready, summarize every mark
    /// that has no analysis yet, sequentially to keep request bursts small.
    func autoAnalyzeMarksIfNeeded(meetingID: UUID, settings: AppSettings) {
        guard settings.autoAnalyzeMarks,
              let meeting = meetings.first(where: { $0.id == meetingID }),
              meeting.status == .completed else {
            return
        }
        let pending = meeting.marks.filter { $0.analysis.isEmpty }.map(\.id)
        guard !pending.isEmpty else {
            return
        }
        Task { [weak self] in
            for markID in pending {
                // A reset or provider change must not start a series of new
                // permission prompts from an automatic background job.
                guard settings.cloudPermissions.allows(settings.textDestination) else { break }
                await self?.analyzeMark(
                    meetingID: meetingID,
                    markID: markID,
                    settings: settings
                )
            }
        }
    }

    /// Coalesce expensive search and sync notifications only. SQLite is already current.
    private func notifyLibraryChange(coalescing: Bool) {
        notificationTask?.cancel()
        notificationTask = nil
        if coalescing {
            notificationTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.flushPendingNotifications()
            }
        } else {
            searchRevision &+= 1
            libraryDidChange?()
        }
    }

    func flushPendingNotifications() {
        if notificationTask != nil { notifyLibraryChange(coalescing: false) }
    }

    func deleteMeeting(_ id: UUID) {
        guard id != recordingMeetingID, !isBusy else {
            lastError = InterfaceLanguage.current.text(
                "error.cannotDeleteDuringProcessing"
            )
            return
        }

        guard let index = meetings.firstIndex(where: { $0.id == id }) else {
            return
        }
        meetings[index].deletedAt = Date()
        meetings[index].touch()
        if let folderID = meetings[index].folderID {
            touchFolder(folderID)
        }

        if selectedMeetingID == id {
            selectedMeetingID = meetings(for: selectedLibrary).first?.id
        }
        saveLibrary(changing: id)
    }

    func restoreMeeting(_ id: UUID) {
        guard let index = meetings.firstIndex(where: { $0.id == id }) else {
            return
        }

        meetings[index].deletedAt = nil
        meetings[index].touch()
        // An unfiled meeting stays unfiled instead of falling back to the
        // first folder, matching how new recordings are stored.
        if let folderID = meetings[index].folderID {
            selectedLibrary = .folder(folderID)
            touchFolder(folderID)
        } else {
            selectedLibrary = .unfiled
        }
        selectedMeetingID = id
        saveLibrary(changing: id)
    }

    func permanentlyDeleteMeeting(_ id: UUID) {
        // A restore from another device can arrive while confirmation is open.
        guard let record = meetings.first(where: { $0.id == id && $0.isDeleted }) else { return }
        guard !isBusy, record.status != .pending else {
            lastError = InterfaceLanguage.current.text(
                "error.cannotDeleteDuringProcessing"
            )
            return
        }

        meetings.removeAll { $0.id == id }

        if selectedMeetingID == id {
            selectedMeetingID = meetings(for: selectedLibrary).first?.id
        }
        if saveLibrary() { removeMeetingFiles(id) }
    }

    func emptyTrash() {
        guard !isBusy, !meetings.contains(where: { $0.isDeleted && $0.status == .pending }) else {
            lastError = InterfaceLanguage.current.text(
                "error.cannotEmptyTrashDuringProcessing"
            )
            return
        }

        let deletedIDs = meetings.filter(\.isDeleted).map(\.id)
        meetings.removeAll(where: \.isDeleted)
        if selectedMeeting?.isDeleted != false {
            selectedMeetingID = nil
        }
        if saveLibrary() { deletedIDs.forEach { removeMeetingFiles($0) } }
    }

    func clearError() {
        lastError = nil
    }

    /// A crash between the SQLite delete and filesystem removal must not leave
    /// a permanent audio copy. Only tombstoned meetings are eligible for cleanup.
    private func retryFileCleanup(in library: LibraryDatabase) throws {
        let entries = try fileManager.contentsOfDirectory(atPath: meetingsDirectory.path)
        for name in entries {
            guard let id = UUID(uuidString: name), id.uuidString == name, library.meetings[id] == nil,
                  try library.removed(RecordKey("Meeting", id)) else { continue }
            removeMeetingFiles(id)
        }
    }

    private func removeMeetingFiles(_ id: UUID) {
        let directory = directoryURL(for: id)
        guard fileManager.fileExists(atPath: directory.path) else { return }
        do {
            try fileManager.removeItem(at: directory)
        } catch {
            lastError = error.localizedDescription
            pendingCleanup.insert(id)
        }
    }

    private var pendingCleanup = Set<UUID>()

    func audioVersion(for meeting: MeetingRecord) -> Date? {
        let url = audioURL(for: meeting)
        return try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    /// Downloading, pinning and eviction do not modify the synced meeting.
    private var audioRevision = 0

    func audioAvailabilityChanged() {
        audioRevision &+= 1
    }

    func hasLocalAudio(for meeting: MeetingRecord) -> Bool {
        _ = audioRevision
        return fileManager.isReadableFile(atPath: audioURL(for: meeting).path)
    }

    func playbackURL(for meeting: MeetingRecord) -> URL {
        do { try database?.accessed(meeting.id) }
        catch { lastError = error.localizedDescription }
        return audioURL(for: meeting)
    }

    func audioURL(for meeting: MeetingRecord) -> URL {
        directoryURL(for: meeting.id).appendingPathComponent(meeting.audioFileName)
    }

    func storeDownloadedAudio(_ source: URL, for meeting: MeetingRecord) async throws {
        guard meetings.contains(where: { $0.id == meeting.id && !$0.isDeleted && $0.audioFileName == meeting.audioFileName }) else {
            throw CancellationError()
        }
        if hasLocalAudio(for: meeting) { return }
        _ = try await AudioFileStore.install(source, at: audioURL(for: meeting))
        guard meetings.contains(where: { $0.id == meeting.id }) else {
            removeMeetingFiles(meeting.id)
            throw CancellationError()
        }
    }

    private func directoryURL(for id: UUID) -> URL {
        meetingsDirectory.appendingPathComponent(
            id.uuidString,
            isDirectory: true
        )
    }

    // MARK: - Remote sync

    func reloadRemote() throws {
        guard let database else { return }
        let old = Set(meetings.map(\.id))
        let loaded = Set(meetings.filter(\.detailsLoaded).map(\.id))
        try database.reload()
        let headers = Array(database.meetings.values)
        let list = try headers.map { item -> MeetingRecord in
            guard loaded.contains(item.id) else { return item }
            let full = try database.expanded(item)
            database.retainLoaded(full)
            return full
        }
        meetings = list.sorted { $0.createdAt > $1.createdAt }
        folders = database.folders.values.sorted { $0.createdAt < $1.createdAt }
        for id in old.subtracting(database.meetings.keys) { removeMeetingFiles(id) }
        if let selectedFolderID, database.folders[selectedFolderID] == nil { selectedLibrary = .all }
        if let selectedMeetingID, database.meetings[selectedMeetingID] == nil {
            self.selectedMeetingID = meetings(for:selectedLibrary).first?.id
        }
        searchRevision &+= 1
    }

    // MARK: - Persistence

    private func recoverMeetings(_ records: [MeetingRecord]) {
        meetings = records
            .sorted { $0.createdAt > $1.createdAt }
            .map { meeting in
                var recovered = meeting
                recovered.status = .failed

                switch meeting.status {
                case .processing:
                    recovered.errorMessage = InterfaceLanguage.current.text(
                        "error.previousProcessingInterrupted"
                    )
                case .pending:
                    recovered.errorMessage = InterfaceLanguage.current.text(
                        meeting.duration > 0 ? "error.previousProcessingInterrupted" : "error.recordingInterrupted"
                    )
                case .completed, .failed:
                    return meeting
                }

                recovered.touch()
                return recovered
            }
    }

    private func touchFolder(_ id: UUID) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else {
            return
        }
        folders[index].updatedAt = Date()
    }

    @discardableResult
    func saveLibrary(changing id: UUID? = nil, coalesceNotifications: Bool = false) -> Bool {
        guard let database else { return false }
        do {
            if let id {
                guard let index = meetings.firstIndex(where: { $0.id == id }) else { return false }
                try database.commit(folders: folders.filter { database.folders[$0.id] != $0 },
                                    meetings: [meetings[index]])
            } else {
                try database.save(folders: folders, meetings: meetings)
            }
            let cleanup = pendingCleanup
            pendingCleanup.removeAll()
            for id in cleanup where database.meetings[id] == nil { removeMeetingFiles(id) }
            notifyLibraryChange(coalescing: coalesceNotifications)
            return true
        } catch {
            folders = database.folders.values.sorted { $0.createdAt < $1.createdAt }
            meetings = database.meetings.values.sorted { $0.createdAt > $1.createdAt }
            loadSelectedDetails()
            lastError = InterfaceLanguage.current.format(
                "error.saveLibrary",
                error.localizedDescription
            )
            return false
        }
    }

    // MARK: - Helpers

    private static func formattedTitleDate(_ date: Date) -> String {
        date.formatted(
            .dateTime
                .year()
                .month(.twoDigits)
                .day(.twoDigits)
                .hour(.twoDigits(amPM: .omitted))
                .minute(.twoDigits)
                .locale(InterfaceLanguage.current.locale)
        )
    }
}
