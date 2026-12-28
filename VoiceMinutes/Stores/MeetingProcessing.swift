import Foundation

extension MeetingStore {
    // MARK: - Regeneration

    /// Manually regenerates the minutes: either re-summarizing the existing
    /// transcript or re-running the full transcription pipeline.
    func regenerateMinutes(
        meetingID: UUID,
        retranscribe: Bool,
        settings: AppSettings,
        downloader: RecordingDownloader
    ) async {
        guard !isBusy else {
            lastError = InterfaceLanguage.current.text("error.busy")
            return
        }
        guard let index = meetings.firstIndex(where: { $0.id == meetingID }),
              meetings[index].status == .completed else {
            return
        }

        if retranscribe {
            guard await ensureAudio(meetings[index], downloader: downloader) else { return }
            await enqueueProcessing(id: meetingID, settings: settings).value
        } else {
            await processing.enqueue(id: meetingID) { [self] in
                await resummarize(meetingID: meetingID, settings: settings)
            }.value
        }
    }

    private func recordProcessingFailure(_ id: UUID, message: String) {
        guard let index = meetings.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        // Declining regeneration leaves the completed version intact.
        guard meetings[index].status != .completed else { return }
        mutateMeeting(at: index) {
            $0.status = .failed
            $0.errorMessage = message
            $0.touch()
        }
        saveLibrary(changing: id)
    }

    private func resummarize(meetingID: UUID, settings: AppSettings) async {
        guard settings.isSummaryConfigured else {
            recordProcessingFailure(meetingID, message: InterfaceLanguage.current.text("error.configureProviders"))
            if meetings.first(where: { $0.id == meetingID })?.status == .completed {
                lastError = InterfaceLanguage.current.text("error.configureProviders")
            }
            return
        }
        let local = meetings.first { $0.id == meetingID }?.transcriptRevision.model.hasPrefix("Speech/") == true
        guard await settings.cloudPermissions.authorize(
            localTranscription: local, destinations: { [settings.textDestination] }
        ) else {
            recordProcessingFailure(meetingID, message: InterfaceLanguage.current.text("consent.declined"))
            return
        }
        guard loadForProcessing(meetingID) != nil,
              let index = meetings.firstIndex(where: { $0.id == meetingID }) else { return }
        let transcript = meetings[index].segments.map(\.attributedText).joined(separator: "\n")
        guard !transcript.isEmpty else {
            return
        }

        transcriptPreview = transcript
        processingMessage = InterfaceLanguage.current.text("progress.generatingMinutes")
        processingMeetingID = meetingID
        mutateMeeting(at: index) {
            $0.status = .processing
            $0.stage = .minutes
            $0.errorMessage = nil
            $0.touch()
        }
        defer {
            transcriptPreview = ""
            processingMessage = ""
            processingMeetingID = nil
        }

        do {
            guard saveLibrary(changing: meetingID) else { return }
            let serviceModel = settings.summaryProvider.rawValue + "/" + settings.summaryModel
            let service = CloudAIService(
                provider: settings.summaryProvider,
                configuration: settings.summaryConfiguration,
                promptTemplate: minutesPromptBody(
                    for: meetings[index],
                    settings: settings
                )
            )
            let markdown = try await service.summarize(
                transcript: transcript,
                notes: notesInput(for: meetings[index])
            )
            guard let refreshedIndex = meetings.firstIndex(
                where: { $0.id == meetingID }
            ) else {
                return
            }
            mutateMeeting(at: refreshedIndex) {
                $0.replaceMinutes(markdown, model: serviceModel)
                $0.status = .completed
                $0.errorMessage = nil
                $0.touch()
            }
            processingMessage = InterfaceLanguage.current.text("progress.completed")
            if saveLibrary(changing: meetingID) { autoAnalyzeMarksIfNeeded(meetingID: meetingID, settings: settings) }
        } catch {
            if let refreshedIndex = meetings.firstIndex(
                where: { $0.id == meetingID }
            ) {
                mutateMeeting(at: refreshedIndex) {
                    $0.status = .failed
                    $0.errorMessage = error.localizedDescription
                    $0.touch()
                }
            }
            saveLibrary(changing: meetingID)
        }
    }

    /// Resolves the minutes prompt for a meeting: folder override → global
    /// default → localized built-in.
    private func minutesPromptBody(
        for meeting: MeetingRecord,
        settings: AppSettings
    ) -> String {
        MinutesPromptResolver.body(
            folderPromptID: folders.first { $0.id == meeting.folderID }?.promptID,
            defaultPromptID: settings.defaultMinutesPromptID,
            library: settings.minutesPrompts,
            builtIn: AppSettings.defaultPrompt
        )
    }

    /// Include each key point and its analysis in the summary prompt.
    private func notesInput(for meeting: MeetingRecord) -> String {
        meeting.keyNoteBlocks.compactMap { block in
            let text = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let analysis = block.analysis
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty || !analysis.isEmpty else {
                return nil
            }
            if analysis.isEmpty {
                return text
            }
            if text.isEmpty {
                return "[Key point analysis]\n\(analysis)"
            }
            return "\(text)\n[Key point analysis]\n\(analysis)"
        }
        .joined(separator: "\n\n")
    }

    private func loadForProcessing(_ id: UUID) -> MeetingRecord? {
        guard let index = meetings.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return nil }
        do {
            let record = try completeRecord(meetings[index])
            if !meetings[index].detailsLoaded { mutateMeeting(at: index) { $0 = record } }
            return record
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func ensureAudio(_ record: MeetingRecord, downloader: RecordingDownloader) async -> Bool {
        if !hasLocalAudio(for: record) {
            do { try await downloader.downloadAudio(for: record) }
            catch { lastError = error.localizedDescription; return false }
        }
        return !processing.ids.contains(record.id) && hasLocalAudio(for: record)
            && meetings.contains { $0.id == record.id && !$0.isDeleted &&
                $0.transcriptRevision == record.transcriptRevision && $0.minutesRevision == record.minutesRevision }
    }

    func retry(
        meetingID: UUID,
        settings: AppSettings,
        downloader: RecordingDownloader
    ) async {
        guard !processing.ids.contains(meetingID),
              let record = meetings.first(where: { $0.id == meetingID && !$0.isDeleted && $0.status == .failed }) else { return }
        guard let full = loadForProcessing(meetingID) else { return }
        if full.needsMinutesOnly {
            await processing.enqueue(id: meetingID) { [self] in
                await resummarize(meetingID: meetingID, settings: settings)
            }.value
            return
        }
        if record.duration > 0 {
            guard await ensureAudio(record, downloader: downloader) else { return }
        }
        let draft = draftURL(for: meetingID)
        if record.duration == 0 {
            guard hasLocalAudio(for: record) || FileManager.default.fileExists(atPath: draft.path) else {
                lastError = InterfaceLanguage.current.text("regen.needAudio")
                return
            }
            await finishRecording(
                meetingID: meetingID, recordingURL: hasLocalAudio(for: record) ? audioURL(for: record) : draft,
                settings: settings
            )
            return
        }
        await enqueueProcessing(id: meetingID, settings: settings).value
    }

    // MARK: - Processing

    @discardableResult
    func enqueueProcessing(id: UUID, settings: AppSettings) -> Task<Void, Never> {
        processing.enqueue(id: id) { [self] in
            await processMeeting(id: id, settings: settings)
        }
    }

    func processMeeting(id: UUID, settings: AppSettings) async {
        guard loadForProcessing(id) != nil else { return }
        guard settings.isTranscriptionConfigured else {
            recordProcessingFailure(id, message: InterfaceLanguage.current.text("error.configureProviders"))
            if meetings.first(where: { $0.id == id })?.status == .completed {
                lastError = InterfaceLanguage.current.text("error.configureProviders")
            }
            return
        }
        if !settings.useLocalTranscription {
            guard await settings.cloudPermissions.authorize(destinations: { settings.processingDestinations }) else {
                recordProcessingFailure(id, message: InterfaceLanguage.current.text("consent.declined"))
                return
            }
        }
        guard let initialIndex = meetings.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }

        processingMessage = InterfaceLanguage.current.text("progress.prepareAudio")
        processingMeetingID = id
        mutateMeeting(at: initialIndex) {
            $0.stage = .transcription
            $0.status = .processing
            $0.errorMessage = nil
            $0.touch()
        }
        guard saveLibrary(changing: id) else {
            processingMessage = ""
            processingMeetingID = nil
            return
        }

        let workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Processing", isDirectory: true)
            .appendingPathComponent("\(id)-\(UUID().uuidString)", isDirectory: true)

        defer {
            chunkProgress = nil
            transcriptPreview = ""
            try? FileManager.default.removeItem(at: workDirectory)
            processingMessage = ""
            processingMeetingID = nil
        }

        do {
            guard let meeting = meetings.first(where: { $0.id == id }) else { return }
            let sourceURL = audioURL(for: meeting)
            let segments: [TranscriptSegment]

            let model = settings.useLocalTranscription ? "Speech/" + settings.localTranscriptionLocaleIdentifier
                : settings.transcriptionProvider.rawValue + "/" + settings.transcriptionModel
            if settings.useLocalTranscription {
                processingMessage = InterfaceLanguage.current.text(
                    "progress.localTranscription"
                )
                segments = try await LocalSpeechTranscriber().transcribe(
                    fileURL: sourceURL,
                    localeIdentifier: settings.localTranscriptionLocaleIdentifier
                )
            } else {
                let provider = settings.transcriptionProvider
                let transcriptionService = CloudAIService(
                    provider: provider,
                    configuration: settings.transcriptionConfiguration,
                    distinguishSpeakers: settings.distinguishSpeakers
                )
                let chunks = try await chunker.split(
                    sourceURL: sourceURL,
                    outputDirectory: workDirectory,
                    targetChunkDuration: provider.maximumChunkDuration
                )

                chunkProgress = chunks.isEmpty ? nil : (0, chunks.count)
                processingMessage = InterfaceLanguage.current.format("progress.chunks", 0, chunks.count)
                segments = try await ChunkTranscriber.transcribe(
                    chunks,
                    service: transcriptionService,
                    maximumConcurrency: provider.maximumConcurrentRequests,
                    onPreview: { self.transcriptPreview = $0 }
                ) { completedCount, totalCount in
                    self.chunkProgress = (completedCount, totalCount)
                    self.processingMessage = InterfaceLanguage.current.format(
                        "progress.chunks",
                        completedCount,
                        totalCount
                    )
                }
            }

            chunkProgress = nil
            let sortedSegments = await SentenceSplitter.process(segments, duration: meeting.duration)
            guard !sortedSegments.isEmpty else {
                throw MeetingProcessingError.emptyTranscript
            }

            let summarize = settings.isSummaryConfigured
            try saveTranscript(sortedSegments, for: id, model: model, summarize: summarize)
            if summarize {
                await resummarize(meetingID: id, settings: settings)
            }
        } catch {
            if let index = meetings.firstIndex(where: { $0.id == id }) {
                mutateMeeting(at: index) {
                    $0.status = .failed
                    $0.errorMessage = error.localizedDescription
                    $0.touch()
                }
            }
            saveLibrary(changing: id)
        }
    }

    /// Commit the transcript before summary generation so a failed summary keeps the audio edits.
    private func saveTranscript(_ segments: [TranscriptSegment], for id: UUID, model: String, summarize: Bool) throws {
        guard let index = meetings.firstIndex(where: { $0.id == id }), let database else { return }
        var next = meetings[index]
        next.replaceTranscript(segments, model: model, summarize: summarize)
        next.touch()
        try database.commit(meetings: [next])
        mutateMeeting(at: index) { $0 = next }
    }

}

enum MeetingProcessingError: LocalizedError {
    case emptyTranscript

    var errorDescription: String? {
        switch self {
        case .emptyTranscript:
            return InterfaceLanguage.current.text("error.emptyTranscript")
        }
    }
}
