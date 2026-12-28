import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct MeetingDetailView: View {
    @Environment(MeetingStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @Environment(CloudSyncController.self) private var sync

    let meetingID: UUID
    let isRecording: Bool
    let returnToRecording: (() -> Void)?
    let recordingDuration: TimeInterval
    let liveTranscript: RecordingTranscript?
    let onToggleRecording: () -> Void
    let onModelSettings: () -> Void

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.verticalSizeClass) private var heightClass

    private var usesRecordingBar: Bool {
        isRecording && widthClass == .compact && heightClass != .compact && focusedNote == nil
    }
    #endif

    @State private var audioExport: Task<Void, Never>?
    @State private var showingInfo = false
    @State private var renamingID: UUID?
    @State private var showingErrorDetails = false
    #if os(macOS)
    @State private var choosingExport = false
    #endif
    @State private var selectedContent: DetailContent = .minutes
    @State private var audioPlayer = MeetingAudioPlayer()
    @State private var playback = PlaybackCoordinator()
    @State private var noteFocusRequest: UUID?
    @State private var renameDraft = ""
    @State private var originalTitle = ""
    @State private var isRenaming = false
    @FocusState private var isTitleFocused: Bool
    @FocusState private var focusedNote: UUID?

    private var meeting: MeetingRecord? {
        store.meetings.first { $0.id == meetingID }
    }

    var body: some View {
        Group {
            if let meeting {
                VStack(spacing: 0) {
                    header(for: meeting)
                    if isRecording, let liveTranscript {
                        LiveTranscriptView(session: liveTranscript, editing: focusedNote != nil)
                        Divider()
                    }
                    #if os(iOS)
                    if let returnToRecording {
                        Button(action: returnToRecording) {
                            Label(InterfaceLanguage.current.text("recording.return"), systemImage: "record.circle")
                                .frame(minHeight: 44)
                        }
                        .tint(.red)
                    }
                    #endif
                    content(for: meeting)
                        .disabled(meeting.isDeleted && !meeting.hasDetailNavigation)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                #if os(macOS)
                .safeAreaBar(edge: .bottom, spacing: 0) {
                    if meeting.hasDetailNavigation, store.queuePosition(for: meeting.id) == nil {
                        MeetingContentTabs(selection: $selectedContent)
                    }
                }
                #else
                .safeAreaBar(edge: .bottom, spacing: 0) {
                    if usesRecordingBar {
                        RecordingBar(isRecording: true, recordingDuration: recordingDuration,
                                     onToggleRecording: onToggleRecording, onMark: dropMark)
                    }
                }
                #endif
            } else {
                ContentUnavailableView(
                    InterfaceLanguage.current.text("meeting.deletedTitle"),
                    systemImage: "trash",
                    description: Text(InterfaceLanguage.current.text("meeting.deletedDescription"))
                )
            }
        }
        #if os(macOS)
        // Titles the window with the meeting, like Notes titles its window
        // with the note, so multiple windows stay distinguishable.
        .navigationTitle(meeting?.title ?? "")
        .focusedSceneValue(\.meetingCommands, meetingCommands)
        .confirmationDialog(InterfaceLanguage.current.text("common.export"),
                            isPresented: $choosingExport, titleVisibility: .visible) {
            if let meeting {
                ForEach(exportFormats) { kind in
                    Button(kind.title) { prepareExport(kind, meeting: meeting) }
                }
            }
            Button(InterfaceLanguage.current.text("common.cancel"), role: .cancel) {}
        }
        #else
        .navigationTitle(meeting?.title ?? "")
        .toolbarTitleDisplayMode(.inline)
        .alert(InterfaceLanguage.current.text("meeting.renameTitle"), isPresented: $isRenaming) {
            TextField(InterfaceLanguage.current.text("meeting.renamePlaceholder"), text: $renameDraft)
            Button(InterfaceLanguage.current.text("common.cancel"), role: .cancel) {}
            Button(InterfaceLanguage.current.text("common.save")) {
                if renamingID == meetingID, meeting?.isDeleted == false {
                    store.renameMeeting(meetingID, title: renameDraft, original: originalTitle)
                }
            }
            .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        // Metadata rides under the title as the navigation subtitle (small
        // secondary text), so it costs no content space on iPhone.
        .navigationSubtitle(
            Text(verbatim: meeting.map { metadataLine(for: $0) } ?? "")
        )
        #endif
        .sheet(isPresented: $showingInfo) {
            if let meeting {
                meetingInfo(meeting)
            }
        }
        .toolbar {
            #if os(macOS)
            if !isRecording, meeting?.isDeleted == false, selectedContent == .notes,
               meeting?.hasDetailNavigation == true, store.queuePosition(for: meetingID) == nil {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: addNote) {
                        Label(InterfaceLanguage.current.text("notes.block.add"), systemImage: "plus")
                    }
                    .help(InterfaceLanguage.current.text("notes.block.add"))
                }
            }
            if isRecording {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        addNote()
                    } label: {
                        Label(
                            InterfaceLanguage.current.text("recording.addNote"),
                            systemImage: "square.and.pencil"
                        )
                    }
                    .help(InterfaceLanguage.current.text("recording.addNote"))
                }
            }
            #else
            if isRecording {
                if !usesRecordingBar {
                    ToolbarItem(placement: .primaryAction) {
                        Button(action: dropMark) {
                            Label(InterfaceLanguage.current.text("recording.mark"), systemImage: "bookmark.fill")
                                .labelStyle(.iconOnly)
                                .foregroundStyle(.black)
                        }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.circle)
                        .tint(.yellow)
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(action: addNote) {
                        Label(InterfaceLanguage.current.text("recording.addNote"), systemImage: "square.and.pencil")
                            .labelStyle(.iconOnly)
                    }
                }
                if !usesRecordingBar {
                    ToolbarSpacer(.fixed, placement: .primaryAction)
                    ToolbarItem(placement: .primaryAction) {
                        Button(action: onToggleRecording) {
                            Label(InterfaceLanguage.current.text("recording.stop"), systemImage: "stop.fill")
                                .labelStyle(.iconOnly)
                        }
                        .tint(.red)
                        .buttonStyle(.glassProminent)
                    }
                }
            } else {
                // Keep play/pause in reach when the keyboard occupies the player area.
                if returnToRecording == nil, let meeting, !meeting.isDeleted, meeting.duration > 0,
                   (meeting.status == .failed && meeting.segments.isEmpty) ||
                    (selectedContent == .notes && focusedNote != nil) {
                    playbackToolbarItem
                }
            }
            #endif
            if let meeting, !isRecording {
                if meeting.isDeleted {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            store.restoreMeeting(meeting.id)
                        } label: {
                            Label(InterfaceLanguage.current.text("meeting.restore"), systemImage: "arrow.uturn.backward")
                        }
                        .help(InterfaceLanguage.current.text("meeting.restore"))
                    }
                } else {
                    if !exportFormats.isEmpty { detailToolbar }
                    ToolbarItem(placement: .primaryAction) {
                        meetingMenu(meeting)
                    }
                }
            }
        }
        // Key on the meeting ID, not the audio file name: every meeting stores
        // its audio as "audio.m4a", so the file name never changes when the
        // selection switches and this task would not reload the player.
        .task(id: meetingID) {
            playback.cancel()
            audioPlayer.stop()
            if let meeting, !meeting.isDeleted, meeting.duration > 0 {
                audioPlayer.load(url: store.playbackURL(for: meeting))
            }
        }
        .onChange(of: failedTranscriptID, initial: true) { _, id in
            if id != nil, selectedContent == .minutes { selectedContent = .transcript }
        }
        .onChange(of: meeting?.duration) { _, duration in
            // A recording in progress has no audio file yet. Once it is
            // saved the duration lands on the record, so load the bar then.
            if let meeting, !meeting.isDeleted, (duration ?? 0) > 0 {
                audioPlayer.load(url: store.playbackURL(for: meeting))
            }
        }
        .onChange(of: meeting?.isDeleted) { _, deleted in
            if deleted != false {
                audioExport?.cancel()
                playback.cancel()
                audioPlayer.stop()
            }
        }
        .onDisappear {
            audioExport?.cancel()
            playback.cancel()
            audioPlayer.stop()
            cancelRename()
            store.flushPendingNotifications()
        }
        #if os(macOS)
        // The inline title field owns focus while it is open, so losing focus
        // commits the rename exactly like pressing Return.
        .onChange(of: isTitleFocused) { _, isFocused in
            if !isFocused, isRenaming {
                commitRename()
            }
        }
        .onChange(of: isRenaming) { _, isActive in
            isTitleFocused = isActive
        }
        #endif
        .onChange(of: meetingID) { _, _ in
            focusedNote = nil
            noteFocusRequest = nil
            showingInfo = false
            audioExport?.cancel()
            #if os(macOS)
            choosingExport = false
            #endif
            showingErrorDetails = false
            playback.cancel()
            cancelRename()
        }
    }

    // MARK: - Content picker

    private var failedTranscriptID: UUID? {
        guard let meeting, meeting.status == .failed, !meeting.segments.isEmpty,
              meeting.minutesMarkdown.isEmpty else { return nil }
        return meeting.id
    }

    private var exportFormats: [MeetingExportKind] {
        guard let meeting, !isRecording else { return [] }
        return meeting.availableExports
    }

    private var detailToolbar: some ToolbarContent {
        DetailToolbar(
            formats: exportFormats,
            exporting: audioExport != nil,
            onExport: { kind in
                if let meeting {
                    prepareExport(kind, meeting: meeting)
                }
            }
        )
    }

    #if os(macOS)
    private var meetingCommands: MeetingCommands? {
        guard let meeting, !meeting.isDeleted else { return nil }
        let ready = meeting.status == .completed
        var commands = MeetingCommands(isPlaying: audioPlayer.isPlaying)
        if meeting.duration > 0 { commands.togglePlayback = { togglePlayback(for: meeting) } }
        let canNavigate = meeting.hasDetailNavigation && store.queuePosition(for: meeting.id) == nil
        if canNavigate { commands.select = { selectedContent = $0 } }
        if isRecording || canNavigate { commands.addNote = addNote }
        if !exportFormats.isEmpty && audioExport == nil { commands.export = { choosingExport = true } }
        if ready && !store.isBusy {
            if !meeting.segments.isEmpty { commands.summarize = { regenerate(retranscribe: false) } }
            if canRetranscribe { commands.retranscribe = { regenerate(retranscribe: true) } }
        }
        return commands
    }

    #endif

    // MARK: - Renaming

    /// Swaps the header title for an inline field so a meeting is renamed by
    /// clicking its name, without a separate rename button.
    private func beginRenaming(_ meeting: MeetingRecord) {
        renamingID = meeting.id
        originalTitle = meeting.title
        renameDraft = meeting.title
        isRenaming = true
    }

    private func commitRename() {
        guard isRenaming else {
            return
        }

        if let meeting, !meeting.isDeleted, renamingID == meeting.id {
            store.renameMeeting(meeting.id, title: renameDraft, original: originalTitle)
        }
        isRenaming = false
        isTitleFocused = false
    }

    private func cancelRename() {
        renamingID = nil
        isRenaming = false
        isTitleFocused = false
    }

    @ViewBuilder
    private func titleField(for meeting: MeetingRecord) -> some View {
        let label = InterfaceLanguage.current.text("meeting.rename")
        if isRenaming {
            TextField(InterfaceLanguage.current.text("meeting.renamePlaceholder"), text: $renameDraft, axis: .vertical)
                .font(.title2.bold())
                .textFieldStyle(.plain)
                .lineLimit(3)
                .focused($isTitleFocused)
                .onSubmit(commitRename)
                #if os(macOS)
                .onExitCommand(perform: cancelRename)
                #endif
                .accessibilityLabel(label)
        } else {
            Button { beginRenaming(meeting) } label: {
                Text(verbatim: meeting.title)
                    .font(.title2.bold())
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(label)
            .accessibilityHint(label)
        }
    }

    private func header(for meeting: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            #if os(macOS)
            MeetingHeading {
                titleBlock(for: meeting)
                    .disabled(meeting.isDeleted)
            } playback: {
                if !meeting.isDeleted && !isRecording && meeting.duration > 0 {
                    playerControls(for: meeting)
                }
            }
            Divider()
            #endif
            if let error = audioPlayer.errorMessage, playback.failure == nil {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if sync.downloadingMeetingIDs.contains(meeting.id) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(InterfaceLanguage.current.text("audio.downloadingSource"))
                        Spacer(minLength: 4)
                        if let fraction = sync.downloadProgress[meeting.id] {
                            Text(fraction, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                        }
                        if playback.isWaiting {
                            Button { playback.cancel() } label: {
                                Label(InterfaceLanguage.current.text("common.cancel"), systemImage: "xmark.circle.fill")
                                    .labelStyle(.iconOnly)
                                    .font(.body)
                                    #if os(iOS)
                                    .frame(minWidth: 44, minHeight: 44)
                                    #endif
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if let fraction = sync.downloadProgress[meeting.id] {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
                .font(.subheadline)
            }
            if let failure = playback.failure {
                HStack {
                    Text(failure)
                    Button(InterfaceLanguage.current.text("audio.retryDownload")) {
                        play(meeting, target: playback.retryTarget)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(maxWidth: 820, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 8)
        #else
        .padding(.horizontal, 20)
        // On iPhone the title and metadata live in the navigation bar; the
        // header only surfaces errors and otherwise collapses to zero height
        // so the content starts immediately.
        .padding(.vertical, playback.failure == nil ? 0 : 8)
        #endif
    }

    /// Title plus metadata for the macOS header; iPhone carries both in the
    /// navigation bar (title + subtitle) instead.
    private func titleBlock(for meeting: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            titleField(for: meeting)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    metadataItems(for: meeting)
                }

                VStack(alignment: .leading, spacing: 4) {
                    metadataItems(for: meeting)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func metadataItems(for meeting: MeetingRecord) -> some View {
        Label(
            meeting.createdAt.formatted(
                .dateTime.year().month().day().hour().minute()
            ),
            systemImage: "calendar"
        )

        if let folder = store.folders.first(where: { $0.id == meeting.folderID }) {
            Label(folder.name, systemImage: "folder")
        }

        if isRecording {
            Label(InterfaceLanguage.current.text("recording.inProgress"), systemImage: "record.circle.fill")
                .foregroundStyle(.red)
        } else if let position = store.queuePosition(for: meeting.id) {
            Label(InterfaceLanguage.current.format("queue.position", position), systemImage: "clock")
        } else if meeting.status != .completed && meeting.status != .processing {
            Label(meeting.status.title, systemImage: statusSymbol(for: meeting))
                .foregroundStyle(statusColor(for: meeting))
        }
    }

    private func metadataLine(for meeting: MeetingRecord) -> String {
        if isRecording {
            let status = InterfaceLanguage.current.text("recording.inProgress")
            #if os(iOS)
            if usesRecordingBar {
                return status + " · " + InterfaceLanguage.current.format("recording.marksCount", meeting.marks.count)
            }
            #endif
            return status + " · " + MeetingRowView.formatDuration(recordingDuration)
        }
        var parts = [meeting.createdAt.formatted(.dateTime.month().day().hour().minute())]
        if meeting.isDeleted {
            parts.append(InterfaceLanguage.current.text("library.recentlyDeleted"))
        } else if let position = store.queuePosition(for: meeting.id) {
            parts.append(InterfaceLanguage.current.format("queue.position", position))
        } else if meeting.status != .completed {
            parts.append(meeting.status.title)
        } else if meeting.duration > 0 {
            parts.append(MeetingRowView.formatDuration(meeting.duration))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func content(for meeting: MeetingRecord) -> some View {
        if let position = store.queuePosition(for: meeting.id) {
            ContentUnavailableView {
                Label(InterfaceLanguage.current.format("queue.position", position), systemImage: "clock")
            } description: {
                Text(InterfaceLanguage.current.text("queue.automatic"))
            }
        } else {
            detailBody(for: meeting)
        }
    }

    @ViewBuilder
    private func detailBody(for meeting: MeetingRecord) -> some View {
        switch meeting.status {
        case .pending, .processing:
            if store.processingMeetingID == meeting.id {
                ProcessingProgressView(meeting: meeting)
            } else {
                notesState(for: meeting)
            }
        case .failed:
            if meeting.segments.isEmpty && meeting.marks.isEmpty && meeting.keyNoteBlocks.isEmpty {
                ContentUnavailableView {
                    Label(InterfaceLanguage.current.text("meeting.processingFailedTitle"),
                          systemImage: "exclamationmark.triangle")
                } description: {
                    failureDescription(meeting)
                } actions: {
                    recoveryButton(meeting)
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 8) {
                    VStack(spacing: 6) {
                        failureDescription(meeting)
                        recoveryButton(meeting).disabled(meeting.isDeleted)
                    }
                    .padding(.horizontal)
                    if meeting.segments.isEmpty {
                        notesState(for: meeting)
                    } else {
                        completedContent(for: meeting)
                    }
                }
            }
        case .completed:
            completedContent(for: meeting)
        }
    }

    private func needsConfiguration(_ meeting: MeetingRecord) -> Bool {
        guard meeting.duration > 0 || meeting.needsMinutesOnly else { return false }
        return meeting.needsMinutesOnly ? !settings.isSummaryConfigured : !settings.isTranscriptionConfigured
    }

    private func failureDescription(_ meeting: MeetingRecord) -> some View {
        let language = InterfaceLanguage.current
        let configMessage = language.text("error.configureProviders")
        let reason = meeting.errorMessage ?? ""
        let showDetails = reason.count > 100 || reason.contains("\n")
        let message: String
        if needsConfiguration(meeting) {
            message = configMessage
        } else if showDetails || reason.isEmpty || reason == configMessage {
            message = language.text("meeting.processingFailedDescription")
        } else {
            message = reason
        }
        return VStack(spacing: 6) {
            Text(verbatim: message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if showDetails || (needsConfiguration(meeting) && !reason.isEmpty && reason != configMessage) {
                Button(language.text("meeting.errorDetails")) { showingErrorDetails = true }
                    .popover(isPresented: $showingErrorDetails) {
                        ScrollView {
                            Text(verbatim: reason)
                                .font(.callout)
                                .textSelection(.enabled)
                                .padding()
                        }
                        #if os(macOS)
                        .frame(width: 400, height: 240)
                        #else
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.visible)
                        #endif
                    }
            }
        }
    }

    @ViewBuilder
    private func recoveryButton(_ meeting: MeetingRecord) -> some View {
        if needsConfiguration(meeting) {
            Button(InterfaceLanguage.current.text("settings.openModels"), action: onModelSettings)
        } else {
            Button(InterfaceLanguage.current.text(meeting.needsMinutesOnly ? "meeting.retryMinutes" : "common.retry")) {
                Task { await store.retry(meetingID: meeting.id, settings: settings, downloader: sync) }
            }
            .disabled(store.processing.ids.contains(meeting.id) || sync.downloadingMeetingIDs.contains(meeting.id) || meeting.isDeleted)
        }
    }

    /// Manually typed key points. They live on the meeting record and are sent
    /// to the summary model together with the transcript.
    @ViewBuilder
    private func notesState(for meeting: MeetingRecord) -> some View {
        // Keyed by meeting so block drafts reload whenever the selection
        // switches.
        KeyNotesBlocksView(
            meeting: meeting,
            focusRequest: $noteFocusRequest,
            insertNote: { insertNote(after: $0) },
            onSeek: { time in play(meeting, target: .time(time)) },
            focusedBlock: $focusedNote
        )
        .id(meeting.id)
        .disabled(meeting.isDeleted)
    }

    // MARK: - Recording marks & quick notes

    /// Drops a time mark at the current recording position without leaving
    /// the current tab; the mark shows in the transcript and the notes page.
    private func dropMark() {
        guard let meeting else {
            return
        }
        guard let time = store.recorder.recordingTime else { return }
        store.addMark(to: meeting.id, time: time)
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    /// Capture time at insertion, including keyboard and inline additions.
    private func insertNote(after id: UUID?, at time: TimeInterval? = nil) -> UUID? {
        guard let meeting, !meeting.isDeleted else { return nil }
        let anchor = isRecording ? store.recorder.recordingTime : time
        return store.addBlock(to: meeting.id, after: id, anchorTime: anchor)
    }

    private func addNote() {
        focusNewNote(at: nil)
    }

    private func focusNewNote(at time: TimeInterval?) {
        if let blockID = insertNote(after: nil, at: time) {
            selectedContent = .notes
            noteFocusRequest = blockID
        }
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    private func transcriptMarkers(for meeting: MeetingRecord) -> [TranscriptMarker] {
        let marks = meeting.marks.map {
            TranscriptMarker(id: $0.id, time: $0.time, text: $0.label, isMark: true)
        }
        let anchors = meeting.keyNoteBlocks.compactMap { block in
            block.anchorTime.map {
                TranscriptMarker(id: block.id, time: $0, text: block.text, isMark: false)
            }
        }
        return marks + anchors
    }

    // MARK: - Regeneration

    private var canRetranscribe: Bool {
        guard let meeting, meeting.duration > 0 else {
            return false
        }
        return store.hasLocalAudio(for: meeting) || settings.syncEnabled
    }

    private func meetingInfo(_ meeting: MeetingRecord) -> some View {
        let language = InterfaceLanguage.current
        let folder = store.folders.first { $0.id == meeting.folderID }
        return NavigationStack {
            Form {
                Section {
                    Text(verbatim: meeting.title)
                        .font(.headline)
                        .textSelection(.enabled)
                    Label(meeting.createdAt.formatted(date: .long, time: .shortened), systemImage: "calendar")
                    Label(folder?.name ?? language.text("folder.uncategorized"), systemImage: "folder")
                    if meeting.duration > 0 {
                        Label(MeetingRowView.formatDuration(meeting.duration), systemImage: "waveform")
                            .monospacedDigit()
                    }
                    Label(meeting.status.title, systemImage: statusSymbol(for: meeting))
                }
            }
            .formStyle(.grouped)
            .navigationTitle(language.text("meeting.info"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(language.text("common.done")) { showingInfo = false }
                }
            }
        }
        #if os(macOS)
        .frame(width: 420, height: 320)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }

    private func meetingMenu(_ meeting: MeetingRecord) -> some View {
        let language = InterfaceLanguage.current
        return Menu {
            Button { showingInfo = true } label: {
                Label(language.text("meeting.info"), systemImage: "info.circle")
            }
            if meeting.hasDetailNavigation, store.queuePosition(for: meeting.id) == nil {
                if audioPlayer.currentTime > 0, audioPlayer.currentTime < audioPlayer.duration {
                    Button { focusNewNote(at: audioPlayer.currentTime) } label: {
                        Label(language.text("notes.atPlayback"), systemImage: "bookmark")
                    }
                }
                Button(action: addNote) {
                    Label(language.text("notes.block.add"), systemImage: "square.and.pencil")
                }
            }
            Button { beginRenaming(meeting) } label: {
                Label(language.text("meeting.rename"), systemImage: "pencil")
            }
            MeetingMoveMenu(meeting: meeting)
            RecordingStorageActions(meeting: meeting)
            if meeting.status == .completed {
                Section(language.text("regen.title")) {
                    Button {
                        regenerate(retranscribe: false)
                    } label: {
                        Label(
                            InterfaceLanguage.current.text("regen.summarizeOnly"),
                            systemImage: "doc.text"
                        )
                    }
                    .disabled(meeting.segments.isEmpty)

                    Button {
                        regenerate(retranscribe: true)
                    } label: {
                        Label(
                            InterfaceLanguage.current.text("regen.full"),
                            systemImage: "waveform"
                        )
                    }
                    .disabled(!canRetranscribe)
                }
                .disabled(store.isBusy)
            }
        } label: {
            Label(language.text("meeting.more"), systemImage: "ellipsis.circle")
        }
        .help(language.text("meeting.more"))
    }

    private func regenerate(retranscribe: Bool) {
        guard let meeting, !meeting.isDeleted else { return }
        guard retranscribe ? settings.isTranscriptionConfigured : settings.isSummaryConfigured else {
            onModelSettings()
            return
        }
        Task {
            await store.regenerateMinutes(
                meetingID: meeting.id,
                retranscribe: retranscribe,
                settings: settings, downloader: sync
            )
        }
    }

    @ViewBuilder
    private func completedContent(for meeting: MeetingRecord) -> some View {
        #if os(iOS)
        // iPad's system tab strip can move to the top. Keep these local controls below the document.
        if UIDevice.current.userInterfaceIdiom == .pad {
            selectedPage(for: meeting)
                .safeAreaBar(edge: .bottom, spacing: 0) {
                    let showPlayer = (selectedContent != .notes || focusedNote == nil) &&
                        returnToRecording == nil && !meeting.isDeleted && meeting.duration > 0
                    ViewThatFits(in: .horizontal) {
                        if showPlayer {
                            HStack(spacing: 14) {
                                MeetingContentTabs(selection: $selectedContent)
                                playerControls(for: meeting).frame(width: 360)
                            }
                            .padding(.horizontal, 16)
                        }
                        VStack(spacing: 0) {
                            if showPlayer { playbackBar(for: meeting) }
                            MeetingContentTabs(selection: $selectedContent)
                        }
                    }
                }
        } else {
            // Use the same transport position on every page so switching never moves playback controls.
            TabView(selection: $selectedContent) {
                Tab(DetailContent.minutes.title, systemImage: DetailContent.minutes.systemImage, value: DetailContent.minutes) {
                    minutesScroll(for: meeting)
                        .safeAreaBar(edge: .bottom) { playbackBar(for: meeting) }
                }
                Tab(DetailContent.transcript.title, systemImage: DetailContent.transcript.systemImage, value: DetailContent.transcript) {
                    transcript(for: meeting)
                        .safeAreaBar(edge: .bottom) { playbackBar(for: meeting) }
                }
                Tab(DetailContent.notes.title, systemImage: DetailContent.notes.systemImage, value: DetailContent.notes) {
                    notesState(for: meeting)
                        .safeAreaBar(edge: .bottom) {
                            if focusedNote == nil { playbackBar(for: meeting) }
                        }
                }
            }
        }
        #else
        selectedPage(for: meeting)
        #endif
    }

    @ViewBuilder
    private func selectedPage(for meeting: MeetingRecord) -> some View {
        switch selectedContent {
        case .minutes:
            minutesScroll(for: meeting)
        case .transcript:
            transcript(for: meeting)
        case .notes:
            notesState(for: meeting)
        }
    }

    #if os(iOS)
    @ViewBuilder
    private func playbackBar(for meeting: MeetingRecord) -> some View {
        if returnToRecording == nil && !meeting.isDeleted && meeting.duration > 0 {
            playerControls(for: meeting)
                .frame(maxWidth: 540)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
        }
    }
    #endif

    private func playerControls(for meeting: MeetingRecord) -> some View {
        MeetingAudioPlayerView(
            player: audioPlayer, recordDuration: meeting.duration, isDownloading: playback.isWaiting,
            onPlay: { togglePlayback(for: meeting) }
        )
        .id(meeting.id)
    }

    private func transcript(for meeting: MeetingRecord) -> some View {
        TranscriptView(
            meetingID: meeting.id, cues: meeting.segments,
            onTarget: { play(meeting, target: $0) },
            onNote: { focusNewNote(at: $0) },
            player: audioPlayer,
            markers: transcriptMarkers(for: meeting),
            onConvertMark: { store.convertMark(markID: $0, meetingID: meeting.id) },
            onDeleteMark: { store.deleteMark(markID: $0, meetingID: meeting.id) }
        )
        .id(meeting.id)
        .disabled(meeting.isDeleted)
    }

    /// Compact transport for keyboard editing and failures without a transcript.
    private var playbackToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                if let meeting {
                    togglePlayback(for: meeting)
                }
            } label: {
                if playback.isWaiting {
                    Image(systemName: "xmark")
                } else {
                    Image(systemName: audioPlayer.isPlaying ? "pause.fill" : "play.fill")
                        .symbolRenderingMode(.hierarchical)
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .disabled((meeting?.duration ?? 0) <= 0)
            .accessibilityLabel(
                Text(verbatim: InterfaceLanguage.current.text(
                    playback.isWaiting ? "common.cancel" : (audioPlayer.isPlaying ? "audio.pause" : "audio.play")
                ))
            )
        }
    }

    /// Loads the audio on demand (the player may have been stopped) and toggles
    /// play/pause. Shared by the toolbar and the inline player.
    private func togglePlayback(for meeting: MeetingRecord) {
        if playback.isWaiting {
            playback.cancel()
            return
        }
        if audioPlayer.duration <= 0 || playback.failure != nil {
            play(meeting, target: playback.failure == nil ? .time(0) : playback.retryTarget)
        } else {
            audioPlayer.togglePlayback()
        }
    }

    private func play(_ meeting: MeetingRecord, target: PlaybackCoordinator.Target = .time(0)) {
        #if os(iOS)
        if returnToRecording != nil {
            store.lastError = InterfaceLanguage.current.text("audio.recordingActive")
            return
        }
        #endif
        guard !meeting.isDeleted, meeting.duration > 0 else { return }
        playback.play(meeting, target: target, store: store, sync: sync, player: audioPlayer)
    }

    private func minutesScroll(for meeting: MeetingRecord) -> some View {
        ScrollView {
            if meeting.minutesMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView {
                    Label(InterfaceLanguage.current.text("minutes.empty"), systemImage: "doc.text")
                } actions: {
                    if !meeting.segments.isEmpty {
                        Button(DetailContent.transcript.title) { selectedContent = .transcript }
                            .buttonStyle(.bordered)
                    }
                }
            }
            MarkdownView(markdown: meeting.minutesMarkdown)
                .textSelection(.enabled)
                .frame(maxWidth: 820, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            if !meeting.minutesMarkdown.isEmpty {
                Label(InterfaceLanguage.current.text("minutes.aiNotice"), systemImage: "sparkles")
                    .font(.footnote)
                    .foregroundStyle(.primary.opacity(0.72))
                    .padding(.horizontal, 20)
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
    }

    private func prepareExport(
        _ kind: MeetingExportKind,
        meeting: MeetingRecord
    ) {
        guard audioExport == nil, meeting.availableExports.contains(kind) else { return }
        let filename = sanitizedFilename(kind.filename(for: meeting.title))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fileURL = directory.appendingPathComponent(filename)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let data: Data
            switch kind {
            case .m4a:
                audioExport = Task {
                    defer { audioExport = nil }
                    do {
                        if !store.hasLocalAudio(for: meeting) {
                            try await sync.downloadAudio(for: meeting)
                        }
                        try Task.checkCancellation()
                        try await AudioFileStore.writeM4A(source: store.playbackURL(for: meeting), destination: fileURL)
                        try Task.checkCancellation()
                        saveExport(fileURL)
                    } catch {
                        try? FileManager.default.removeItem(at: directory)
                        if !Task.isCancelled { store.lastError = error.localizedDescription }
                    }
                }
                return
            case .markdown:
                data = Data(meeting.minutesMarkdown.utf8)
            case .srt:
                data = Data(meeting.transcriptSRT.utf8)
            case .pdf:
                let date = meeting.createdAt.formatted(
                    date: .abbreviated,
                    time: .shortened
                )
                let duration = MeetingRowView.formatDuration(meeting.duration)
                data = try MeetingPDFExporter.makePDF(
                    title: meeting.title,
                    metadata: "\(date)  ·  \(duration)",
                    markdown: meeting.minutesMarkdown
                )
            }

            try data.write(to: fileURL, options: .atomic)
            saveExport(fileURL)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            store.lastError = error.localizedDescription
        }
    }

    private func saveExport(_ fileURL: URL) {
        SystemFileExporter.save(fileURL: fileURL, suggestedFilename: fileURL.lastPathComponent) { result in
            if case .failure(let error) = result {
                store.lastError = error.localizedDescription
            }
        }
    }

    private func sanitizedFilename(_ filename: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\\\?%*|\"<>")
            .union(.controlCharacters)
        let cleaned = filename
            .components(separatedBy: invalid)
            .filter { !$0.isEmpty }
            .joined(separator: "-")

        return cleaned.isEmpty
            ? InterfaceLanguage.current.text("content.minutes")
            : cleaned
    }
}

private extension MeetingDetailView {
    func statusSymbol(for meeting: MeetingRecord) -> String {
        switch meeting.status {
        case .pending:
            return "clock"
        case .processing:
            return "waveform"
        case .completed:
            return "checkmark.circle.fill"
        case .failed:
            return "exclamationmark.triangle.fill"
        }
    }

    func statusColor(for meeting: MeetingRecord) -> Color {
        switch meeting.status {
        case .pending:
            return .secondary
        case .processing:
            return .accentColor
        case .completed:
            return .green
        case .failed:
            return .red
        }
    }
}

extension MeetingRecord {
    var availableExports: [MeetingExportKind] {
        guard !isDeleted else { return [] }
        var formats: [MeetingExportKind] = []
        if status == .completed || status == .failed {
            if !minutesMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                formats += [.pdf, .markdown]
            }
            if !segments.isEmpty { formats.append(.srt) }
        }
        if duration > 0 { formats.append(.m4a) }
        return formats
    }

    var hasDetailNavigation: Bool {
        status == .completed || (status == .failed && !segments.isEmpty)
    }
}

enum DetailContent: String, CaseIterable, Identifiable {
    case minutes
    case transcript
    case notes

    var id: Self { self }

    var title: String {
        InterfaceLanguage.current.text("content.tab.\(rawValue)")
    }

    var systemImage: String {
        switch self {
        case .minutes:
            return "doc.text.fill"
        case .transcript:
            return "captions.bubble.fill"
        case .notes:
            return "note.text"
        }
    }
}

#if os(macOS)
private struct MeetingHeading<Title: View, Playback: View>: View {
    @ViewBuilder let title: Title
    @ViewBuilder let playback: Playback
    @State private var inline = false

    var body: some View {
        let layout = inline
            ? AnyLayout(HStackLayout(spacing: 16))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
        layout {
            title.frame(maxWidth: .infinity, alignment: .leading)
            playback.frame(width: inline ? 340 : nil)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Bool.self) { $0.size.width >= 580 } action: { inline = $0 }
    }
}
#endif

private struct MeetingContentTabs: View {
    @Binding var selection: DetailContent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var indicator

    var body: some View {
        HStack(spacing: 0) {
            ForEach(DetailContent.allCases) { tab in
                let selected = selection == tab
                Button { selection = tab } label: {
                    Text(tab.title)
                        .font(.body.weight(selected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        #if os(macOS)
                        .frame(minWidth: 76, minHeight: 32)
                        #else
                        .frame(minWidth: 80, minHeight: 44)
                        #endif
                        .background {
                            if selected {
                                Capsule().fill(Color.accentColor.opacity(0.20))
                                    .matchedGeometryEffect(id: "selection", in: indicator)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(4)
        .glassEffect(.regular, in: .capsule)
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: selection)
        .padding(.vertical, 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(InterfaceLanguage.current.text("content.picker"))
    }
}

#if os(macOS)
#Preview("Meeting controls") {
    @Previewable @State var selection = DetailContent.minutes
    VStack(spacing: 8) {
        MeetingHeading {
            VStack(alignment: .leading, spacing: 4) {
                Text("Weekly review").font(.title2.bold())
                Label("12月25日 10:30", systemImage: "calendar").font(.caption).foregroundStyle(.secondary)
            }
        } playback: {
            MeetingAudioPlayerView(player: MeetingAudioPlayer(), recordDuration: 3723)
        }
        Divider()
        ScrollView {
            Text(AppSettings.defaultPrompt)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
        }
    }
    .padding(.horizontal, 20)
    .padding(.top, 8)
    .safeAreaBar(edge: .bottom, spacing: 0) { MeetingContentTabs(selection: $selection) }
    .frame(width: 680, height: 380)
}

#Preview("Narrow meeting") {
    @Previewable @State var selection = DetailContent.transcript
    VStack(spacing: 8) {
        MeetingHeading {
            Text("Weekly review").font(.title2.bold())
        } playback: {
            MeetingAudioPlayerView(player: MeetingAudioPlayer(), recordDuration: 3723)
        }
        Divider()
        Spacer()
        MeetingContentTabs(selection: $selection)
    }
    .padding(.horizontal, 20)
    .frame(width: 360, height: 240)
}
#endif

private struct LiveTranscriptView: View {
    let session: RecordingTranscript
    let editing: Bool
    @State private var expanded = true

    var body: some View {
        let value = session.transcript.value
        VStack(alignment: .leading, spacing: 6) {
            if value.isEmpty {
                status
            } else {
                DisclosureGroup(isExpanded: $expanded) {
                    ScrollView {
                        Text(verbatim: value)
                            .lineSpacing(3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .defaultScrollAnchor(.bottom)
                    .defaultScrollAnchor(.top, for: .alignment)
                    .frame(maxHeight: editing ? 76 : 180)
                } label: {
                    status
                }
            }
        }
        .frame(maxWidth: 820, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    private var status: some View {
        Label(InterfaceLanguage.current.text(session.status), systemImage: "waveform")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
    }
}
