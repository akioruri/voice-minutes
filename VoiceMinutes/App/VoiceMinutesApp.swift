import CloudKit
import SwiftUI

@main
struct VoiceMinutesApp: App {
    @State private var store: MeetingStore
    @State private var settings: AppSettings
    @State private var sync: CloudSyncController
    @Environment(\.scenePhase) private var scenePhase

    init() {
        #if os(iOS)
        RecordingLiveActivity.clearPreviousSessions()
        #endif
        let account = UserDefaults.standard.string(forKey: CloudEntitlements.activeAccountKey)
        let store = MeetingStore(rootURL: MeetingStore.accountRoot(account))
        let settings = AppSettings()
        _store = State(initialValue: store)
        _settings = State(initialValue: settings)
        _sync = State(initialValue: CloudSyncController(store: store, settings: settings))
    }

    private func switchLibraryIfNeeded(_ controller: CloudSyncController) {
        guard controller === sync, settings.syncEnabled, store.canSwitchAccount,
              let hash = controller.requestedAccount else { return }
        store.flushPendingNotifications()
        guard let current = store.database else { return }
        let next: MeetingStore
        do {
            let accounts = LibraryAccounts(current: current.url.deletingLastPathComponent())
            let target = try accounts.destination(for: hash, from: current)
            guard target.path != current.url.deletingLastPathComponent().path else { throw SyncError.accountMismatch }
            next = MeetingStore(rootURL: target)
            guard let database = next.database else {
                store.lastError = next.lastError
                controller.reportFailure("open account library", CocoaError(.fileReadUnknown))
                return
            }
            try accounts.bind(hash, to: database)
        } catch {
            controller.reportFailure("open account library", error)
            store.lastError = error.localizedDescription
            return
        }
        controller.retire()
        store = next
        sync = CloudSyncController(store: next, settings: settings)
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if store.isLibraryAvailable {
                    LibraryView()
                } else {
                    ContentUnavailableView {
                        Label(store.lastError ?? "", systemImage: "externaldrive.badge.exclamationmark")
                    }
                }
            }
            .id(ObjectIdentifier(store))
            .environment(store)
            .environment(settings)
            .environment(sync)
            .environment(\.locale, settings.interfaceLanguage.locale)
        }
        // Observe the shared session once, even with only the Mac Settings window open.
        .onChange(of: ObjectIdentifier(sync), initial: true) { _, _ in
            sync.preferenceChanged()
        }
        .onChange(of: sync.requestedAccount) { _, _ in
            switchLibraryIfNeeded(sync)
        }
        .onChange(of: store.canSwitchAccount) { _, ready in
            guard ready, sync.requestedAccount != nil else { return }
            // The account may have changed again while recording or processing.
            let controller = sync
            CloudSyncController.scheduleEngineWork {
                await controller.refresh()
                switchLibraryIfNeeded(controller)
            }
        }
        .onChange(of: settings.syncEnabled) { _, _ in
            sync.preferenceChanged()
        }
        .onChange(of: settings.syncAudioEnabled) { _, _ in
            sync.audioSyncPreferenceChanged()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { store.flushPendingNotifications() }
            if phase == .active, settings.syncEnabled {
                let controller = sync
                CloudSyncController.scheduleEngineWork { await controller.refresh() }
            }
        }

        #if os(macOS)
        .defaultSize(width: 1_100, height: 760)
        .commands {
            LibraryCommands()
        }
        #endif

        // A settings window, opened from the App menu with Command-Comma,
        // instead of a modal sheet with its own Save and Cancel buttons.
        #if os(macOS)
        Settings {
            SettingsView()
                .environment(settings)
                .environment(sync)
                .environment(\.locale, settings.interfaceLanguage.locale)
        }
        #endif
    }
}

// MARK: - Menu bar commands

/// Recording and import are window-level commands, so they are also listed in
/// the menu bar where they can be reached with the keyboard alone.
struct LibraryCommands: Commands {
    @FocusedValue(\.toggleRecordingAction) private var toggleRecording
    @FocusedValue(\.importAudioAction) private var importAudio
    @FocusedValue(\.isRecording) private var isRecording

    #if os(macOS)
    @FocusedValue(\.meetingCommands) private var meeting
    @FocusedValue(\.markRecording) private var mark
    @FocusedValue(\.createFolder) private var createFolder
    @FocusedValue(\.emptyTrash) private var emptyTrash
    #endif

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(InterfaceLanguage.current.text("menu.importAudio")) {
                importAudio?()
            }
            .keyboardShortcut("o")
            .disabled(importAudio == nil)

            #if os(macOS)
            Button(InterfaceLanguage.current.text("folder.new")) { createFolder?.perform() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(createFolder == nil)
            Button(InterfaceLanguage.current.text("common.export")) { meeting?.export?() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(meeting?.export == nil)
            #endif
        }

        #if os(macOS)
        CommandGroup(after: .sidebar) {
            ForEach(DetailContent.allCases) { page in
                Button(page.title) { meeting?.select?(page) }
                    .keyboardShortcut(page.shortcut)
                    .disabled(meeting?.select == nil)
            }
        }
        CommandMenu(InterfaceLanguage.current.text("menu.meeting")) {
            Button(InterfaceLanguage.current.text(isRecording == true ? "menu.stopRecording" : "menu.startRecording")) {
                toggleRecording?()
            }
            .keyboardShortcut("r")
            .disabled(toggleRecording == nil)
            Button(InterfaceLanguage.current.text("recording.mark")) { mark?.perform() }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(mark == nil)
            Button(InterfaceLanguage.current.text("notes.block.add")) { meeting?.addNote?() }
                .keyboardShortcut("n")
                .disabled(meeting?.addNote == nil)
            Divider()
            Button(InterfaceLanguage.current.text(meeting?.isPlaying == true ? "audio.pause" : "audio.play")) {
                meeting?.togglePlayback?()
            }
            .disabled(meeting?.togglePlayback == nil)
            Button(InterfaceLanguage.current.text("regen.summarizeOnly")) { meeting?.summarize?() }
                .disabled(meeting?.summarize == nil)
            Button(InterfaceLanguage.current.text("regen.full")) { meeting?.retranscribe?() }
                .disabled(meeting?.retranscribe == nil)
            Divider()
            Button(InterfaceLanguage.current.text("trash.emptyAction"), role: .destructive) { emptyTrash?.perform() }
                .disabled(emptyTrash == nil)
        }
        #endif
    }
}

#if os(macOS)
struct WindowAction {
    let perform: () -> Void
}

struct MeetingCommands {
    let isPlaying: Bool
    var togglePlayback: (() -> Void)?
    var select: ((DetailContent) -> Void)?
    var export: (() -> Void)?
    var addNote: (() -> Void)?
    var summarize: (() -> Void)?
    var retranscribe: (() -> Void)?
}

private extension DetailContent {
    var shortcut: KeyEquivalent {
        switch self {
        case .minutes: "1"
        case .transcript: "2"
        case .notes: "3"
        }
    }
}

extension FocusedValues {
    @Entry var meetingCommands: MeetingCommands?
    @Entry var markRecording: WindowAction?
    @Entry var createFolder: WindowAction?
    @Entry var emptyTrash: WindowAction?
}
#endif

// MARK: - Focused values

private struct ToggleRecordingActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

private struct ImportAudioActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

private struct IsRecordingKey: FocusedValueKey {
    typealias Value = Bool
}

extension FocusedValues {
    var toggleRecordingAction: (() -> Void)? {
        get { self[ToggleRecordingActionKey.self] }
        set { self[ToggleRecordingActionKey.self] = newValue }
    }

    var importAudioAction: (() -> Void)? {
        get { self[ImportAudioActionKey.self] }
        set { self[ImportAudioActionKey.self] = newValue }
    }

    var isRecording: Bool? {
        get { self[IsRecordingKey.self] }
        set { self[IsRecordingKey.self] = newValue }
    }
}
