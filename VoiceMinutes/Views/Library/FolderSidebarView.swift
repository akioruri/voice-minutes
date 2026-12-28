import SwiftUI

extension CloudSyncController {
    /// The preference takes effect before the first scheduled refresh updates the engine status.
    var displayStatus: Status {
        guard status == .disabled, settings.syncEnabled else { return status }
        return store.database == nil || container == nil ? .unavailable : .syncing
    }
}

struct FolderSidebarView: View {
    @Environment(MeetingStore.self) private var store
    @Environment(CloudSyncController.self) private var sync

    let isRecording: Bool
    let onSettings: () -> Void

    @State private var folderEditor: FolderEditorState?
    @State private var folderNameDraft = ""
    @State private var folderPendingDeletion: MeetingFolder?

    var body: some View {
        List(
            selection: Binding(
                get: { store.selectedLibrary },
                set: { store.selectLibrary($0) }
            )
        ) {
            Section {
                Label(InterfaceLanguage.current.text("library.allMinutes"), systemImage: "tray.full")
                    .badge(store.allMeetings.count)
                    .tag(LibrarySelection.all)

                Label(InterfaceLanguage.current.text("folder.uncategorized"), systemImage: "tray")
                    #if os(macOS)
                    .modifier(FolderDropAnchor(folderID: nil, count: store.meetings(for: .unfiled).count))
                    #else
                    .badge(store.meetings(for: .unfiled).count)
                    #endif
                    .tag(LibrarySelection.unfiled)
                Label(InterfaceLanguage.current.text("library.recentlyDeleted"), systemImage: "trash")
                    .badge(store.recentlyDeletedMeetings.count)
                    .tag(LibrarySelection.recentlyDeleted)
            }

            Section(InterfaceLanguage.current.text("folder.section")) {
                ForEach(store.folders) { folder in
                    FolderRow(
                        folder: folder,
                        count: store.meetingCount(in: folder.id),
                        onRename: { beginRenaming(folder) },
                        onDelete: { requestDelete(folder) }
                    )
                }
            }
        }
        .listStyle(.sidebar)
        #if os(macOS)
        .overlayPreferenceValue(FolderDropRows.self) { rows in
            GeometryReader { proxy in
                ForEach(rows) { row in
                    let frame = row.visibleFrame(in: proxy)
                    if !frame.isEmpty {
                        FolderDropTarget(isTargeted: row.isTargeted, folderID: row.id)
                            .frame(width: frame.width, height: frame.height)
                            .position(x: frame.midX, y: frame.midY)
                    }
                }
            }
            .allowsHitTesting(false)
        }
        .focusedSceneValue(\.createFolder, WindowAction(perform: beginCreating))
        #endif
        .safeAreaInset(edge: .bottom) {
            syncStatusBar
        }
        .navigationTitle(InterfaceLanguage.current.text("library.navigationTitle"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    beginCreating()
                } label: {
                    Label(InterfaceLanguage.current.text("folder.new"), systemImage: "folder.badge.plus")
                }
            }
        }
        .alert(
            InterfaceLanguage.current.text(folderEditor?.folderID == nil ? "folder.new" : "folder.renameTitle"),
            isPresented: Binding(
                get: { folderEditor != nil },
                set: { isPresented in
                    if !isPresented {
                        folderEditor = nil
                    }
                }
            )
        ) {
            TextField(InterfaceLanguage.current.text("folder.namePlaceholder"), text: $folderNameDraft)
            Button(InterfaceLanguage.current.text("common.cancel"), role: .cancel) {
                folderEditor = nil
            }
            Button(InterfaceLanguage.current.text("common.save")) {
                saveFolderEditor()
            }
            .disabled(folderEditor?.folderID != nil && folderNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .confirmationDialog(
            InterfaceLanguage.current.text("folder.deleteTitle"),
            isPresented: Binding(
                get: { folderPendingDeletion != nil },
                set: { isPresented in
                    if !isPresented {
                        folderPendingDeletion = nil
                    }
                }
            ),
            titleVisibility: .visible,
            presenting: folderPendingDeletion
        ) { folder in
            Button(InterfaceLanguage.current.text("folder.deleteAction"), role: .destructive) {
                store.deleteFolder(folder.id)
                folderPendingDeletion = nil
            }
            Button(InterfaceLanguage.current.text("common.cancel"), role: .cancel) {
                folderPendingDeletion = nil
            }
        } message: { folder in
            Text(
                InterfaceLanguage.current.format(
                    "folder.deleteMessage",
                    folder.name,
                    store.meetingCount(in: folder.id)
                )
            )
        }
    }

    // MARK: - Sync status

    private var syncStatusBar: some View {
        Group {
            #if os(macOS)
            SettingsLink {
                syncStatusContent
            }
            .buttonStyle(.plain)
            #else
            Button(action: onSettings) {
                syncStatusContent
            }
            .buttonStyle(.plain)
            #endif
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var syncStatusContent: some View {
        let language = InterfaceLanguage.current
        let symbol: String
        let text: String
        let needsAttention: Bool
        switch sync.displayStatus {
        case .unavailable, .noAccount, .error: needsAttention = true
        default: needsAttention = false
        }
        switch sync.displayStatus {
        case .disabled:
            symbol = "icloud.slash"
            text = language.text("sync.status.disabled")
        case .unavailable:
            symbol = "exclamationmark.icloud"
            text = language.text("sync.status.unavailable")
        case .noAccount:
            symbol = "person.crop.circle.badge.exclamationmark"
            text = language.text("sync.status.noAccount")
        case .idle:
            let summary = sync.libraryStatus
            symbol = summary == .complete ? "checkmark.icloud" : "icloud.slash"
            text = language.text(summary.rawValue)
        case .syncing:
            symbol = "arrow.triangle.2.circlepath"
            text = language.text("sync.status.syncing")
        case .error:
            symbol = "exclamationmark.icloud"
            text = language.text("sync.status.error")
        }
        return HStack(spacing: 6) {
            Image(systemName: symbol)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(needsAttention ? Color.orange : Color.secondary)
            Text(text)
                .lineLimit(needsAttention ? nil : 1)
            Spacer(minLength: 4)
            Label(language.text("settings.action"), systemImage: "gearshape")
                .font(.body)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: true, vertical: false)
        }
        .font(.callout)
        .foregroundStyle(needsAttention ? Color.primary : Color.secondary)
        #if os(iOS)
        .frame(minHeight: 44)
        #else
        .frame(minHeight: 28)
        .help(language.text("settings.action"))
        #endif
        .contentShape(Rectangle())
        .accessibilityLabel(language.text("settings.action"))
        .accessibilityValue(text)
    }

    // MARK: - Folder editing

    private func beginCreating() {
        folderNameDraft = ""
        folderEditor = FolderEditorState(folderID: nil)
    }

    private func beginRenaming(_ folder: MeetingFolder) {
        folderNameDraft = folder.name
        folderEditor = FolderEditorState(folderID: folder.id, original: folder.name)
    }

    private func saveFolderEditor() {
        guard let folderEditor else {
            return
        }

        if let folderID = folderEditor.folderID {
            store.renameFolder(folderID, name: folderNameDraft, original: folderEditor.original)
        } else {
            store.createFolder(name: folderNameDraft)
        }
        self.folderEditor = nil
    }

    private func requestDelete(_ folder: MeetingFolder) {
        guard !isRecording else {
            store.lastError = InterfaceLanguage.current.text(
                "error.cannotDeleteFolderWhileRecording"
            )
            return
        }
        folderPendingDeletion = folder
    }
}

// MARK: - Folder row

private struct FolderRow: View {
    @Environment(MeetingStore.self) private var store
    @Environment(AppSettings.self) private var settings

    let folder: MeetingFolder
    let count: Int
    let onRename: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Label(folder.name, systemImage: "folder.fill")
            #if os(macOS)
            .modifier(FolderDropAnchor(folderID: folder.id, count: count))
            #else
            .badge(count)
            #endif
            .tag(LibrarySelection.folder(folder.id))
            .contextMenu {
                Button(InterfaceLanguage.current.text("folder.rename"), action: onRename)
                Menu {
                    Button {
                        store.setFolderPrompt(folder.id, promptID: nil)
                    } label: {
                        if folder.promptID == nil {
                            Label(InterfaceLanguage.current.text("folder.useGlobalPrompt"), systemImage: "checkmark")
                        } else {
                            Text(InterfaceLanguage.current.text("folder.useGlobalPrompt"))
                        }
                    }
                    ForEach(settings.minutesPrompts) { prompt in
                        Button {
                            store.setFolderPrompt(folder.id, promptID: prompt.id)
                        } label: {
                            if folder.promptID == prompt.id {
                                Label(prompt.name, systemImage: "checkmark")
                            } else {
                                Text(prompt.name)
                            }
                        }
                    }
                } label: {
                    Label(InterfaceLanguage.current.text("folder.promptMenu"), systemImage: "text.quote")
                }
                Button(InterfaceLanguage.current.text("common.delete"), role: .destructive, action: onDelete)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(InterfaceLanguage.current.text("common.delete"), role: .destructive, action: onDelete)
            }
    }
}

private struct FolderEditorState {
    let folderID: UUID?
    var original: String?
}

#if os(macOS)
// MARK: - Meeting drops

// List insets its labels and lays out badges separately. Resolve the row centers
// in the sidebar so a single destination covers each row, including its badge.
private struct FolderDropRows: PreferenceKey {
    struct Row: Identifiable {
        let id: UUID?
        let center: Anchor<CGPoint>
        let height: CGFloat
        let isTargeted: Binding<Bool>

        func visibleFrame(in proxy: GeometryProxy) -> CGRect {
            let viewport = CGRect(origin: .zero, size: proxy.size)
            let row = CGRect(x: 0, y: proxy[center].y - height / 2, width: viewport.width, height: height)
            return row.intersection(viewport)
        }
    }

    static let defaultValue: [Row] = []

    static func reduce(value: inout [Row], nextValue: () -> [Row]) {
        value.append(contentsOf: nextValue())
    }
}

private struct FolderDropAnchor: ViewModifier {
    @Environment(\.defaultMinListRowHeight) private var rowHeight
    @State private var isTargeted = false
    let folderID: UUID?
    let count: Int

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .badge(count)
            .transformEnvironment(\.backgroundProminence) { prominence in
                if isTargeted { prominence = .increased }
            }
            .tint(isTargeted ? .white : nil)
            .background(FolderDropHighlight(isTargeted: isTargeted))
            .anchorPreference(key: FolderDropRows.self, value: .center) {
                [.init(id: folderID, center: $0, height: rowHeight, isTargeted: $isTargeted)]
            }
    }
}

// Let AppKit highlight the actual sidebar row, including its icon and badge,
// without changing the user's library selection.
private struct FolderDropHighlight: NSViewRepresentable {
    let isTargeted: Bool

    final class Marker: NSView {
        weak var highlightedRow: NSTableRowView?
        var wasEmphasized = false
        var previousFeedbackStyle: NSTableView.DraggingDestinationFeedbackStyle = .regular

        func clearHighlight() {
            highlightedRow?.isTargetForDropOperation = false
            highlightedRow?.draggingDestinationFeedbackStyle = previousFeedbackStyle
            highlightedRow?.isEmphasized = wasEmphasized
            highlightedRow = nil
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Marker { Marker() }

    static func dismantleNSView(_ view: Marker, coordinator: ()) {
        view.clearHighlight()
    }

    func updateNSView(_ view: Marker, context: Context) {
        guard isTargeted else {
            view.clearHighlight()
            return
        }
        var parent = view.superview
        while let current = parent {
            if let row = current as? NSTableRowView {
                if view.highlightedRow !== row {
                    view.clearHighlight()
                    view.highlightedRow = row
                    view.wasEmphasized = row.isEmphasized
                    view.previousFeedbackStyle = row.draggingDestinationFeedbackStyle
                }
                // The sidebar already draws a rounded highlight. Suppress the
                // table's additional rectangular drop indicator underneath.
                row.draggingDestinationFeedbackStyle = .none
                row.isEmphasized = true
                row.isTargetForDropOperation = true
                return
            }
            parent = current.superview
        }
    }
}

private struct FolderDropTarget: View {
    @Environment(MeetingStore.self) private var store
    @Environment(\.undoManager) private var undoManager
    @Binding var isTargeted: Bool
    let folderID: UUID?

    private func accepts(_ session: DropSession) -> Bool {
        guard let items = session.localSession?.draggedItemIDs(for: MeetingDrag.self),
              !items.isEmpty else { return false }
        return items.allSatisfy { store.canMoveMeeting($0.id, to: folderID) }
    }

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .dropDestination(for: MeetingDrag.self) { items, _ in
                for item in items {
                    store.moveMeeting(item.id, to: folderID, undoManager: undoManager)
                }
            }
            .dropConfiguration { session in
                DropConfiguration(operation: accepts(session) ? .move : .forbidden)
            }
            .onDropSessionUpdated { session in
                isTargeted = (session.phase == .entering || session.phase == .active) && accepts(session)
            }
    }
}
#endif
