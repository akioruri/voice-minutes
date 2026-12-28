import SwiftUI
import UniformTypeIdentifiers

struct MeetingListPane: View {
    @Environment(CloudSyncController.self) private var sync
    @Environment(MeetingStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize

    #if os(iOS)
    @Environment(\.undoManager) private var undoManager
    @Environment(\.horizontalSizeClass) private var widthClass
    @State private var moveTarget: UUID?
    #endif

    let selection: LibrarySelection?
    let isRecording: Bool
    let recordingDuration: TimeInterval
    let activeRecordingID: UUID?
    let onReturnToRecording: () -> Void
    let onImport: () -> Void
    let onSettings: () -> Void
    let onToggleRecording: () -> Void
    let onMark: () -> Void
    @State private var pendingPurge: MeetingRecord?
    @State private var meetingPendingRename: MeetingRecord?
    @State private var renameDraft = ""
    private var search = MeetingSearch()
    @State private var searchText = ""
    @State private var isConfirmingEmptyTrash = false
    @State private var recordingBarHeight: CGFloat = 0

    private var query: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var visibleMeetings: [MeetingRecord] {
        search.rows(query, in: selection)
    }

    private var isShowingTrash: Bool {
        selection == .recentlyDeleted
    }

    private var showsLibraryRecovery: Bool {
        query.isEmpty && selection == .all && store.meetings.isEmpty && store.folders.isEmpty && activeRecordingID == nil
    }

    private var pageTitle: String {
        let language = InterfaceLanguage.current

        switch selection {
        case .all:
            return language.text("library.allMinutes")
        case .unfiled:
            return language.text("folder.uncategorized")
        case .recentlyDeleted:
            return language.text("library.recentlyDeleted")
        case .folder:
            return store.selectedFolder?.name ?? language.text("meeting.tasks")
        case nil:
            return language.text("meeting.tasks")
        }
    }

    @ViewBuilder
    private func rowContextMenu(for meeting: MeetingRecord) -> some View {
        if meeting.isDeleted {
            Button(InterfaceLanguage.current.text("meeting.restore")) {
                store.restoreMeeting(meeting.id)
            }

            Button(InterfaceLanguage.current.text("meeting.deletePermanently"), role: .destructive) {
                pendingPurge = meeting
            }
            .disabled(store.isBusy)
        } else {
            Button(InterfaceLanguage.current.text("meeting.rename")) {
                renameDraft = meeting.title
                meetingPendingRename = meeting
            }

            MeetingMoveMenu(meeting: meeting)

            RecordingStorageActions(meeting: meeting)

            Button(InterfaceLanguage.current.text("common.delete"), role: .destructive) {
                delete(meeting)
            }
            .disabled(meeting.id == activeRecordingID || store.isBusy)
        }
    }

    private func delete(_ meeting: MeetingRecord) {
        guard meeting.id != activeRecordingID else { return }
        if meeting.isDeleted {
            pendingPurge = meeting
        } else {
            store.deleteMeeting(meeting.id)
        }
    }

    var body: some View {
        @Bindable var store = store
        let rows = visibleMeetings

        List(selection: $store.selectedMeetingID) {
            ForEach(rows) { meeting in
                MeetingRowView(meeting: meeting, isRecording: isRecording && meeting.id == activeRecordingID)
                    .tag(meeting.id)
                    .task { await search.advance(after: meeting.id) }
                    .contentShape(Rectangle())
                    #if os(macOS)
                    .modifier(MeetingDraggable(id: meeting.isDeleted ? nil : MeetingDrag(id: meeting.id)))
                    #else
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        if meeting.isDeleted {
                            Button {
                                store.restoreMeeting(meeting.id)
                            } label: {
                                Label(InterfaceLanguage.current.text("meeting.restore"), systemImage: "arrow.uturn.backward")
                            }
                            .tint(.green)
                        } else if meeting.folderID != nil || !store.folders.isEmpty {
                            Button { moveTarget = meeting.id } label: {
                                Label(InterfaceLanguage.current.text("meeting.moveToFolder"), systemImage: "folder")
                            }
                            .tint(.blue)
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: !meeting.isDeleted && meeting.id != activeRecordingID) {
                        Button(role: .destructive) { delete(meeting) } label: {
                            Label(InterfaceLanguage.current.text(meeting.isDeleted ? "meeting.deletePermanently" : "common.delete"),
                                  systemImage: "trash")
                        }
                        .disabled(meeting.id == activeRecordingID || store.isBusy)
                    }
                    #endif
                    .contextMenu { rowContextMenu(for: meeting) }
            }
            #if os(macOS)
            .onDelete { offsets in
                for offset in offsets where rows.indices.contains(offset) {
                    delete(rows[offset])
                }
            }
            #endif
        }
        // Native inset list: the system draws the selection highlight
        // and the row separators. Swipe-to-delete stays on both
        // platforms; the Delete key works via onDeleteCommand below.
        .listStyle(.inset)
        #if os(macOS)
        .dragContainer(for: MeetingDrag.self, itemID: \.self) { (items: [MeetingDrag]) in items }
        .dragConfiguration(.init(
            operationsWithinApp: .init(allowCopy: false, allowMove: true),
            operationsOutsideApp: .init(allowCopy: false)
        ))
        .onDeleteCommand {
            if let id = store.selectedMeetingID,
               let meeting = rows.first(where: { $0.id == id }) {
                delete(meeting)
            }
        }
        #endif
        // Keep the list and search field mounted while a database query is in flight.
        .overlay {
            if selection == nil {
                ContentUnavailableView(
                    InterfaceLanguage.current.text("list.selectContentTitle"),
                    systemImage: "tray.full",
                    description: Text(InterfaceLanguage.current.text("list.selectContentDescription"))
                )
            } else if rows.isEmpty && search.isLoading(query, in: selection) {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty {
                emptyState
                    // The accessible recovery scroll view already respects the bottom bar.
                    .padding(.bottom, isShowingTrash || (showsLibraryRecovery && typeSize.isAccessibilitySize)
                             ? 0 : recordingBarHeight)
            }
        }
        .task(id: search.request(query, selection)) {
            await search.update(search.request(query, selection))
        }
        .onChange(of: activeRecordingID) { _, id in
            if id != nil { searchText = "" }
        }
        .onChange(of: store.selectedMeetingID) { _, id in
            if let id, id == activeRecordingID { searchText = "" }
        }
        .navigationTitle(pageTitle)
        .safeAreaInset(edge: .top) {
            if let restoring = sync.restoringTitle {
                ProgressView(InterfaceLanguage.current.format("sync.restoringMeeting", restoring))
                    .controlSize(.small)
                    .lineLimit(1)
                    .padding(.vertical, 6)
            } else if store.importingCount > 0 || store.waitingCount > 0 {
                Label(
                    InterfaceLanguage.current.format("queue.counts", store.importingCount, store.waitingCount),
                    systemImage: "list.number"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 6)
            }
        }
        #if os(iOS)
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: Text(verbatim: InterfaceLanguage.current.text("list.searchPrompt"))
        )
        .scrollDismissesKeyboard(.immediately)
        .confirmationDialog(
            InterfaceLanguage.current.text("meeting.moveToFolder"),
            isPresented: Binding(get: { moveTarget != nil }, set: { if !$0 { moveTarget = nil } }),
            titleVisibility: .visible,
            presenting: moveTarget
        ) { id in
            if store.canMoveMeeting(id, to: nil) {
                Button(InterfaceLanguage.current.text("folder.uncategorized")) {
                    store.moveMeeting(id, to: nil, undoManager: undoManager)
                }
            }
            ForEach(store.folders) { folder in
                if store.canMoveMeeting(id, to: folder.id) {
                    Button(folder.name) { store.moveMeeting(id, to: folder.id, undoManager: undoManager) }
                }
            }
            Button(InterfaceLanguage.current.text("common.cancel"), role: .cancel) {}
        }
        #else
        .focusedSceneValue(\.emptyTrash, isShowingTrash && !store.recentlyDeletedMeetings.isEmpty && !store.isBusy
                           ? WindowAction { isConfirmingEmptyTrash = true } : nil)
        .searchable(
            text: $searchText,
            placement: .toolbar,
            prompt: Text(verbatim: InterfaceLanguage.current.text("list.searchPrompt"))
        )
        #endif
        .alert(
            InterfaceLanguage.current.text("meeting.renameTitle"),
            isPresented: Binding(
                get: { meetingPendingRename != nil },
                set: { isPresented in
                    if !isPresented {
                        meetingPendingRename = nil
                    }
                }
            )
        ) {
            TextField(InterfaceLanguage.current.text("meeting.renamePlaceholder"), text: $renameDraft)
            Button(InterfaceLanguage.current.text("common.cancel"), role: .cancel) {
                meetingPendingRename = nil
            }
            Button(InterfaceLanguage.current.text("common.save")) {
                if let meetingPendingRename {
                    store.renameMeeting(meetingPendingRename.id, title: renameDraft, original: meetingPendingRename.title)
                }
                meetingPendingRename = nil
            }
            .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                #if os(iOS)
                if widthClass == .compact, !isShowingTrash {
                    Button(action: onSettings) {
                        Label(InterfaceLanguage.current.text("settings.action"), systemImage: "gearshape")
                    }
                }
                #endif
                if isShowingTrash {
                    Button(InterfaceLanguage.current.text("trash.emptyAction"), role: .destructive) {
                        isConfirmingEmptyTrash = true
                    }
                    .disabled(store.recentlyDeletedMeetings.isEmpty || store.isBusy)
                }

                if !isShowingTrash {
                    Button(action: onImport) {
                        Label(InterfaceLanguage.current.text("meeting.importAudio"), systemImage: "doc.badge.plus")
                    }
                    .disabled(activeRecordingID != nil)
                    .help(InterfaceLanguage.current.text("meeting.importAudio"))
                }
            }
        }
        .alert(
            InterfaceLanguage.current.format("trash.purgeTitle", pendingPurge?.title ?? ""),
            isPresented: Binding(get: { pendingPurge != nil }, set: { if !$0 { pendingPurge = nil } }),
            presenting: pendingPurge
        ) { meeting in
            Button(InterfaceLanguage.current.text("meeting.deletePermanently"), role: .destructive) {
                store.permanentlyDeleteMeeting(meeting.id)
            }
            Button(InterfaceLanguage.current.text("common.cancel"), role: .cancel) {}
        } message: { _ in
            Text(InterfaceLanguage.current.text("trash.purgeMessage"))
        }
        .confirmationDialog(
            InterfaceLanguage.current.text("trash.emptyConfirmTitle"),
            isPresented: $isConfirmingEmptyTrash,
            titleVisibility: .visible
        ) {
            Button(InterfaceLanguage.current.text("trash.emptyAction"), role: .destructive) {
                store.emptyTrash()
            }

            Button(InterfaceLanguage.current.text("common.cancel"), role: .cancel) {}
        } message: {
            Text(verbatim: InterfaceLanguage.current.text("trash.emptyConfirmMessage"))
        }
        .safeAreaBar(edge: .bottom, spacing: 0) {
            if !isShowingTrash || isRecording {
                RecordingBar(
                    isRecording: isRecording,
                    recordingDuration: recordingDuration,
                    onToggleRecording: onToggleRecording,
                    onMark: onMark,
                    onReturn: store.selectedMeetingID == activeRecordingID && query.isEmpty ? nil : {
                        searchText = ""
                        onReturnToRecording()
                    }
                )
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { recordingBarHeight = $0 }
            }
        }
    }

    /// A filtered trash view can have no matches even when it contains records.
    @ViewBuilder
    private var emptyState: some View {
        let language = InterfaceLanguage.current
        if !query.isEmpty {
            ContentUnavailableView {
                Label(language.text("list.noResultsTitle"), systemImage: "magnifyingglass")
            } description: {
                Text(language.format("list.noResultsDescription", query))
            } actions: {
                Button(language.text("list.clearSearch")) { searchText = "" }
            }
        } else if isShowingTrash {
            ContentUnavailableView(
                InterfaceLanguage.current.text("trash.emptyTitle"),
                systemImage: "trash",
                description: Text(InterfaceLanguage.current.text("trash.emptyDescription"))
            )
        } else if showsLibraryRecovery {
            EmptyLibraryView(onImport: onImport)
        } else {
            ContentUnavailableView {
                Label(language.text("meeting.emptyTitle"), systemImage: "waveform")
            } description: {
                Text(language.text("meeting.emptyDescription"))
            } actions: {
                if activeRecordingID == nil {
                    Button(action: onImport) {
                        Label(language.text("meeting.importAudio"), systemImage: "doc.badge.plus")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }
}

/// Offer recovery only for an empty library, never in search, trash or an empty folder.
struct EmptyLibraryView: View {
    @Environment(CloudSyncController.self) private var sync
    @Environment(AppSettings.self) private var settings
    @Environment(\.dynamicTypeSize) private var typeSize
    let onImport: () -> Void

    private var description: String {
        let language = InterfaceLanguage.current
        switch sync.displayStatus {
        case .disabled: return language.text("sync.restoreHint")
        case .syncing: return language.text("sync.restoreProgress")
        case .noAccount: return language.text("sync.status.noAccount")
        case .unavailable: return language.text("sync.status.unavailable")
        case .error(let message): return message
        case .idle: return language.text("meeting.emptyDescription")
        }
    }

    var body: some View {
        let language = InterfaceLanguage.current
        let restoring = settings.syncEnabled && sync.displayStatus == .syncing
        if typeSize.isAccessibilitySize {
            // Import is always in the toolbar. Put recovery first so the
            // explanation can wrap or scroll without covering either action.
            ScrollView {
                VStack(spacing: 14) {
                    if restoring {
                        ProgressView()
                    } else {
                        Text(language.text("meeting.emptyTitle")).font(.headline)
                        recoveryButton
                    }
                    Text(description).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .padding()
                .frame(maxWidth: .infinity)
            }
        } else {
            ContentUnavailableView {
                if restoring {
                    ProgressView().controlSize(.regular)
                } else {
                    Label(language.text("meeting.emptyTitle"), systemImage: "waveform")
                }
            } description: {
                Text(settings.syncEnabled ? description : language.text("meeting.emptyDescription"))
            } actions: {
                VStack(spacing: 10) {
                    Button(action: onImport) {
                        Label(language.text("meeting.importAudio"), systemImage: "doc.badge.plus")
                            #if os(iOS)
                            .frame(minHeight: 34)
                            #endif
                    }
                    .buttonStyle(.bordered)
                    if !restoring {
                        recoveryButton
                        if !settings.syncEnabled {
                            Text(description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }

    private var recoveryButton: some View {
        Button {
            if settings.syncEnabled {
                Task { await sync.refresh() }
            } else {
                settings.syncEnabled = true
            }
        } label: {
            Label(InterfaceLanguage.current.text(settings.syncEnabled ? "sync.now" : "sync.restore"),
                  systemImage: settings.syncEnabled ? "arrow.clockwise" : "icloud.and.arrow.down")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                #if os(iOS)
                .frame(minHeight: 44)
                #else
                .frame(minHeight: 28)
                #endif
                .contentShape(Rectangle())
        }
    }
}

#if os(macOS)
/// Only the local drag session can transfer a meeting reference.
nonisolated struct MeetingDrag: Codable, Hashable, Transferable, Sendable {
    let id: UUID

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .json).visibility(.ownProcess)
    }
}

private struct MeetingDraggable: ViewModifier {
    let id: MeetingDrag?

    func body(content: Content) -> some View {
        if let id {
            content.draggable(containerItemID: id)
        } else {
            content
        }
    }
}
#endif

struct MeetingMoveMenu: View {
    @Environment(MeetingStore.self) private var store
    @Environment(\.undoManager) private var undoManager
    let meeting: MeetingRecord

    var body: some View {
        Menu {
            Button {
                store.moveMeeting(meeting.id, to: nil, undoManager: undoManager)
            } label: {
                Label(InterfaceLanguage.current.text("folder.uncategorized"),
                      systemImage: meeting.folderID == nil ? "checkmark" : "tray")
            }
            .disabled(meeting.folderID == nil)
            ForEach(store.folders) { folder in
                Button {
                    store.moveMeeting(meeting.id, to: folder.id, undoManager: undoManager)
                } label: {
                    Label(folder.name, systemImage: meeting.folderID == folder.id ? "checkmark" : "folder")
                }
                .disabled(meeting.folderID == folder.id)
            }
        } label: {
            Label(InterfaceLanguage.current.text("meeting.moveToFolder"), systemImage: "folder")
        }
        .disabled(meeting.folderID == nil && store.folders.isEmpty)
    }
}

#Preview("Empty library") {
    let store = MeetingStore(rootURL: URL.temporaryDirectory.appending(path: UUID().uuidString))
    let settings = AppSettings()
    LibraryView()
        #if os(macOS)
        .frame(width: 1100, height: 660)
        #endif
        .environment(store)
        .environment(settings)
        .environment(CloudSyncController(store: store, settings: settings))
}
