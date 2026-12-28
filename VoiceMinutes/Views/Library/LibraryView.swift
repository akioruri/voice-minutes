import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import WidgetKit
#else
import AppKit
#endif

/// Root navigation container for folders, meeting lists, and meeting details.
struct LibraryView: View {
    @Environment(MeetingStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @Environment(CloudSyncController.self) private var sync

    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    @FocusedValue(\.meetingCommands) private var meetingCommands
    #endif

    private var recorder: AudioRecorder { store.recorder }
    @State private var isImporting = false
    @State private var isShowingSettings = false
    private var recordingMeetingID: UUID? { store.recordingMeetingID }
    @State private var importFolderID: UUID?

    #if os(iOS)
    private var recordingMarkCount: Int {
        guard let recordingMeetingID else { return 0 }
        return store.meetings.first { $0.id == recordingMeetingID }?.marks.count ?? 0
    }
    #endif

    private var importAction: (() -> Void)? {
        if recordingMeetingID != nil || store.selectedLibrary == .recentlyDeleted { return nil }
        return beginImport
    }

    private var showingCloudRequest: Binding<Bool> {
        let permissions = settings.cloudPermissions
        let request = permissions.pending
        return Binding(
            get: { request != nil && !isShowingSettings && !isImporting && store.lastError == nil },
            set: { presented in
                guard !presented, let request else { return }
                // Alert actions resolve synchronously. A system dismissal with
                // no action must also release the waiting processing queue.
                Task { @MainActor in permissions.resolve(request, allow: false) }
            }
        )
    }

    var body: some View {
        columns
            .navigationSplitViewStyle(.balanced)
            .onChange(of: recorder.interrupted, initial: true) { _, interrupted in
                guard interrupted, let id = recordingMeetingID else { return }
                Task {
                    guard recordingMeetingID == id, recorder.isRecording else { return }
                    await stopRecording()
                    if store.lastError == nil {
                        store.lastError = InterfaceLanguage.current.text("recording.interrupted")
                    }
                }
            }
            .alert(
                InterfaceLanguage.current.text("consent.title"),
                isPresented: showingCloudRequest,
                presenting: settings.cloudPermissions.pending
            ) { request in
                Button(InterfaceLanguage.current.text("common.cancel"), role: .cancel) {
                    settings.cloudPermissions.resolve(request, allow: false)
                }
                Button(InterfaceLanguage.current.text("consent.allow")) {
                    settings.cloudPermissions.resolve(request, allow: true)
                }
            } message: { request in
                Text(verbatim: request.message)
            }
            .focusedSceneValue(\.toggleRecordingAction, toggleRecording)
            .focusedSceneValue(\.importAudioAction, importAction)
            .focusedSceneValue(\.isRecording, recorder.isRecording)
    }

    private var columns: some View {
        NavigationSplitView {
            FolderSidebarView(
                isRecording: recorder.isRecording,
                onSettings: {
                    isShowingSettings = true
                }
            )
            .navigationSplitViewColumnWidth(min: 200, ideal: 230)
        } content: {
            MeetingListPane(
                selection: store.selectedLibrary,
                isRecording: recorder.isRecording,
                recordingDuration: recorder.duration,
                activeRecordingID: recordingMeetingID,
                onReturnToRecording: returnToRecording,
                onImport: beginImport,
                onSettings: { isShowingSettings = true },
                onToggleRecording: toggleRecording,
                onMark: markRecording
            )
            .navigationSplitViewColumnWidth(min: 280, ideal: 330, max: 420)
        } detail: {
            if let meeting = store.selectedMeeting {
                MeetingDetailView(
                    meetingID: meeting.id,
                    // Only the meeting being recorded shows the recording
                    // state; browsing another meeting stays neutral.
                    isRecording: recorder.isRecording
                        && meeting.id == recordingMeetingID,
                    returnToRecording: recordingShortcut(for: meeting.id),
                    recordingDuration: recorder.duration,
                    liveTranscript: recorder.liveTranscript,
                    onToggleRecording: toggleRecording,
                    onModelSettings: showModelSettings
                )
            } else if !store.meetings(for: store.selectedLibrary).isEmpty {
                ContentUnavailableView(
                    InterfaceLanguage.current.text("meeting.select.title"),
                    systemImage: "text.document",
                    description: Text(InterfaceLanguage.current.text("meeting.select.description"))
                )
            } else {
                // The list already presents the relevant empty state and its actions.
                Color.clear.accessibilityHidden(true)
            }
        }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: [.audio],
            allowsMultipleSelection: true
        ) { result in
            handleImport(result)
        }
        #if os(iOS)
        // macOS opens Settings from the App menu (Command-Comma) through the
        // `Settings` scene, so only the phone and tablet builds need a sheet.
        .sheet(isPresented: $isShowingSettings) {
            SettingsView()
                .environment(settings)
                .environment(sync)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        #endif
        .alert(
            InterfaceLanguage.current.text("error.operationFailed"),
            isPresented: Binding(
                get: { store.lastError != nil },
                set: { isPresented in
                    if !isPresented {
                        store.clearError()
                    }
                }
            )
        ) {
            Button(InterfaceLanguage.current.text("common.ok"), role: .cancel) {
                store.clearError()
            }
        } message: {
            Text(
                store.lastError
                    ?? InterfaceLanguage.current.text("error.unknown")
            )
        }
        #if os(iOS)
        .onChange(of: recordingMarkCount) { _, count in
            recorder.liveActivity.update(marks: count)
        }
        .onContinueUserActivity(NSUserActivityTypeLiveActivity) { _ in
            guard recorder.isRecording, recordingMeetingID != nil else { return }
            isShowingSettings = false
            returnToRecording()
        }
        #endif
        #if os(macOS)
        .focusedSceneValue(\.markRecording, recorder.isRecording ? WindowAction(perform: markRecording) : nil)
        .onKeyPress(.space, phases: .down) { press in
            guard press.modifiers.isEmpty, !(NSApp.keyWindow?.firstResponder is NSTextInputClient),
                  let toggle = meetingCommands?.togglePlayback else { return .ignored }
            toggle()
            return .handled
        }
        #endif
    }

    // MARK: - Recording and importing

    private func showModelSettings() {
        settings.openModelsRequested = true
        #if os(macOS)
        openSettings()
        #else
        isShowingSettings = true
        #endif
    }

    private func markRecording() {
        if let recordingMeetingID, let time = recorder.recordingTime {
            store.addMark(to: recordingMeetingID, time: time)
        }
    }

    private func recordingShortcut(for id: UUID) -> (() -> Void)? {
        #if os(iOS)
        if recorder.isRecording, id != recordingMeetingID { return returnToRecording }
        #endif
        return nil
    }

    private func returnToRecording() {
        guard let recordingMeetingID else { return }
        if !store.meetings(for: store.selectedLibrary).contains(where: { $0.id == recordingMeetingID }) {
            store.selectedLibrary = .all
        }
        store.selectedMeetingID = recordingMeetingID
    }

    private func beginImport() {
        importFolderID = store.selectedFolderID
        isImporting = true
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            store.importAudio(from: urls, folderID: importFolderID, settings: settings)
            importFolderID = nil
        case .failure(let error):
            importFolderID = nil
            store.lastError = error.localizedDescription
        }
    }

    private func startRecording() {
        guard recordingMeetingID == nil else { return }
        // New recordings default to no folder unless the user is already
        // browsing inside a specific folder. The meeting is created up front
        // so its detail view opens immediately and accepts key notes while
        // the recording is still running.
        guard let meetingID = store.beginRecording(folderID: store.selectedFolderID) else { return }
        store.recordingMeetingID = meetingID

        Task {
            do {
                @MainActor func wantsPreview() -> Bool {
                    !settings.useLocalTranscription && settings.transcriptionProvider == .openAI
                        && UserDefaults.standard.bool(forKey: RecordingTranscript.preference)
                }
                let allowed = await settings.cloudPermissions.authorize {
                    wantsPreview() ? [settings.liveAudioDestination] : []
                }
                try await recorder.start(at: store.draftURL(for: meetingID)) {
                    guard allowed, wantsPreview(),
                          settings.cloudPermissions.allows(settings.liveAudioDestination) else { return nil }
                    return settings.transcriptionConfiguration
                }
                #if os(iOS)
                recorder.liveActivity.start {
                    guard recordingMeetingID == meetingID, let time = recorder.recordingTime else {
                        return recordingMarkCount
                    }
                    store.addMark(to: meetingID, time: time)
                    return recordingMarkCount
                } onStop: {
                    guard recordingMeetingID == meetingID, recorder.isRecording else { return }
                    await stopRecording()
                }
                recorder.liveActivity.update(marks: recordingMarkCount)
                #endif
            } catch {
                store.cancelRecording(meetingID: meetingID)
                store.recordingMeetingID = nil
                store.lastError = error.localizedDescription
            }
        }
    }

    private func stopRecording() async {
        let meetingID = recordingMeetingID
        store.recordingMeetingID = nil

        guard let meetingID, let url = recorder.stop() else {
            // Recording never produced audio; drop the placeholder meeting.
            if let meetingID {
                store.cancelRecording(meetingID: meetingID)
            }
            return
        }

        await store.finishRecording(
            meetingID: meetingID,
            recordingURL: url,
            settings: settings,
            waitForProcessing: false
        )
    }

    private func toggleRecording() {
        if recorder.isRecording {
            Task { await stopRecording() }
        } else {
            startRecording()
        }
    }
}
