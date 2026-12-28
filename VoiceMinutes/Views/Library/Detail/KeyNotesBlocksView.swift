import Foundation
import SwiftUI

/// Block-based key-notes editor: independent blocks with optional time
/// anchors, per-block LLM analysis, and a marks section for unconverted
/// recording marks. Each text field keeps a local draft so Chinese IME
/// composition is never cancelled by store round-trips.
struct KeyNotesBlocksView: View {
    let meeting: MeetingRecord
    @Binding var focusRequest: UUID?
    let insertNote: (UUID?) -> UUID?
    let onSeek: (TimeInterval) -> Void

    @Environment(MeetingStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState.Binding var focusedBlock: UUID?
    @State private var blockPendingDeletion: KeyNoteBlock?

    @ScaledMetric(relativeTo: .subheadline) private var columnWidth: CGFloat = 44

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if !meeting.marks.isEmpty {
                        marksSection
                    }

                    if meeting.keyNoteBlocks.isEmpty {
                        ContentUnavailableView {
                            Label(InterfaceLanguage.current.text("content.notes"), systemImage: "square.and.pencil")
                        } description: {
                            Text(InterfaceLanguage.current.text(meeting.duration > 0 ? "notes.reviewHint" : "notes.placeholder"))
                        } actions: {
                            Button(action: addBlock) {
                                Label(InterfaceLanguage.current.text("notes.block.add"), systemImage: "plus")
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(.vertical, 24)
                    } else {
                        if !meeting.marks.isEmpty {
                            sectionTitle("content.notes", count: meeting.keyNoteBlocks.count)
                        }
                        ForEach(meeting.keyNoteBlocks) { block in
                            KeyNoteBlockCard(
                                meeting: meeting,
                                block: block,
                                insertNote: insertNote,
                                focusedBlock: $focusedBlock,
                                onSeek: onSeek,
                                onDelete: { requestDelete(block) }
                            )
                            .id(block.id)
                        }
                        appendButton
                    }
                }
                .frame(maxWidth: 820, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: focusedBlock) { _, id in
                if let id {
                    proxy.scrollTo(id)
                }
            }
        }
        .onAppear {
            if let focusRequest {
                focusedBlock = focusRequest
                self.focusRequest = nil
            }
        }
        .onChange(of: focusRequest) { _, newValue in
            if let newValue {
                focusedBlock = newValue
                focusRequest = nil
            }
        }
        #if os(iOS)
        .toolbar {
            if let focusedBlock {
                ToolbarItemGroup(placement: .keyboard) {
                    Button {
                        let after = meeting.keyNoteBlocks.contains { $0.id == focusedBlock } ? focusedBlock : nil
                        if let id = insertNote(after) {
                            self.focusedBlock = id
                        }
                    } label: {
                        Label(InterfaceLanguage.current.text("notes.block.add"), systemImage: "plus")
                    }
                    Spacer()
                    Button(InterfaceLanguage.current.text("common.done")) {
                        self.focusedBlock = nil
                    }
                }
            }
        }
        #endif
        .confirmationDialog(
            InterfaceLanguage.current.text("notes.block.deleteTitle"),
            isPresented: Binding(
                get: { blockPendingDeletion != nil },
                set: { isPresented in
                    if !isPresented {
                        blockPendingDeletion = nil
                    }
                }
            ),
            titleVisibility: .visible,
            presenting: blockPendingDeletion
        ) { block in
            Button(InterfaceLanguage.current.text("notes.block.delete"), role: .destructive) {
                store.deleteBlock(blockID: block.id, meetingID: meeting.id)
                blockPendingDeletion = nil
            }
            Button(InterfaceLanguage.current.text("common.cancel"), role: .cancel) {
                blockPendingDeletion = nil
            }
        } message: { _ in
            Text(InterfaceLanguage.current.text("notes.block.deleteMessage"))
        }
        .onDisappear {
            store.flushPendingNotifications()
        }
    }

    private var appendButton: some View {
        Button(action: addBlock) {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle.fill")
                    .frame(width: typeSize.isAccessibilitySize ? nil : columnWidth, alignment: .leading)
                Text(InterfaceLanguage.current.text("notes.block.add"))
                    .fontWeight(.medium)
            }
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            #if os(iOS)
            .frame(minHeight: 44)
            #else
            .frame(minHeight: 34)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func addBlock() {
        if let id = insertNote(nil) {
            focusedBlock = id
        }
    }

    private func sectionTitle(_ key: String, count: Int) -> some View {
        HStack {
            Text(InterfaceLanguage.current.text(key))
                .font(.headline)
            Text(count, format: .number)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .padding(.vertical, 8)
    }

    private var marksSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle("mark.section", count: meeting.marks.count)

            ForEach(meeting.marks) { mark in
                MarkRow(
                    meeting: meeting,
                    mark: mark,
                    focusedBlock: $focusedBlock,
                    onSeek: onSeek,
                    onConvert: {
                        if let blockID = store.convertMark(
                            markID: mark.id,
                            meetingID: meeting.id
                        ) {
                            focusedBlock = blockID
                        }
                    }
                )
            }
        }
        .padding(.bottom, 10)
    }

    private func requestDelete(_ block: KeyNoteBlock) {
        let isEmpty = block.text
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && block.analysis.isEmpty
        if isEmpty {
            store.deleteBlock(blockID: block.id, meetingID: meeting.id)
        } else {
            blockPendingDeletion = block
        }
    }
}

/// Share the compact reading layout while keeping the editors' drafts independent.
private struct NoteRow<Editor: View, Actions: View>: View {
    let time: TimeInterval?
    let canPlay: Bool
    let onSeek: (TimeInterval) -> Void
    let analysis: String
    let isAnalyzing: Bool
    let error: String?
    let canAnalyze: Bool
    let isMark: Bool
    let regenerateKey: String
    let analyze: () -> Void
    @ViewBuilder let editor: Editor
    @ViewBuilder let actions: Actions

    @State private var expanded = true
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var columnWidth: CGFloat = 44

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var widthClass
    #endif

    private var stacked: Bool {
        #if os(iOS)
        widthClass == .compact || typeSize.isAccessibilitySize
        #else
        typeSize.isAccessibilitySize
        #endif
    }

    @ViewBuilder
    private var timestamp: some View {
        if let time {
            Button { onSeek(time) } label: {
                Text(MeetingRowView.formatDuration(time))
                    .font(.subheadline.monospacedDigit())
                    #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44)
                    #endif
                    .contentShape(Rectangle())
            }
            .accessibilityHint(canPlay ? InterfaceLanguage.current.text("audio.playFromHere") : "")
            .buttonStyle(.borderless)
            .foregroundStyle(canPlay ? Color.accentColor : Color.secondary)
            .fixedSize()
            .frame(minWidth: columnWidth, alignment: .leading)
            .disabled(!canPlay)
        } else if !stacked {
            Image(systemName: analysis.isEmpty ? "pencil" : "text.bubble")
                .foregroundStyle(.secondary)
                .frame(width: columnWidth, alignment: .leading)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var rowActions: some View {
        if !isMark && canAnalyze && analysis.isEmpty && !isAnalyzing && error == nil {
            Button(action: analyze) {
                Text(InterfaceLanguage.current.text("analysis.action"))
                    .font(.subheadline.weight(.medium))
                    #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    #endif
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Color.accentColor)
            .fixedSize(horizontal: false, vertical: true)
        }
        Menu {
            if canAnalyze && !isAnalyzing && (isMark || !analysis.isEmpty) {
                Button(action: analyze) {
                    Label(
                        InterfaceLanguage.current.text(analysis.isEmpty ? "analysis.markAction" : regenerateKey),
                        systemImage: analysis.isEmpty ? "sparkles" : "arrow.clockwise"
                    )
                }
            }
            actions
        } label: {
            Label(InterfaceLanguage.current.text("notes.more"), systemImage: "ellipsis")
                .labelStyle(.iconOnly)
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 44)
                #else
                .frame(minWidth: 28, minHeight: 28)
                #endif
                .contentShape(Rectangle())
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        #endif
        .fixedSize()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // Keep the editor mounted as the window changes size to preserve focus and IME input.
            let layout = stacked
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
            layout {
                if !stacked { timestamp }
                editor
                    .frame(maxWidth: .infinity, alignment: .leading)
                    #if os(iOS)
                    .frame(minHeight: 44)
                    #endif
                let controls = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                    : AnyLayout(HStackLayout(spacing: 8))
                controls {
                    if stacked {
                        timestamp
                        if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                    }
                    rowActions
                }
            }
            if isAnalyzing {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(InterfaceLanguage.current.text("analysis.running"))
                }
                .foregroundStyle(.secondary)
            } else if let error {
                layout {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                    Button(InterfaceLanguage.current.text("common.retry"), action: analyze)
                        .disabled(!canAnalyze)
                }
            } else if !analysis.isEmpty {
                layout {
                    Button {
                        expanded.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: expanded ? "chevron.down" : "chevron.forward")
                                .font(.caption2)
                            if expanded {
                                Text(verbatim: "AI").font(.subheadline.bold())
                            } else {
                                Text(InterfaceLanguage.current.text("analysis.generatedLabel"))
                            }
                        }
                        .frame(minWidth: columnWidth, alignment: .leading)
                        #if os(iOS)
                        .frame(minHeight: 44)
                        #endif
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityLabel(InterfaceLanguage.current.text("analysis.generatedLabel"))
                    if expanded {
                        MarkdownView(markdown: analysis, compact: true)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, analysis.isEmpty ? 7 : 10)
        .onChange(of: analysis) { _, _ in expanded = true }
        .overlay(alignment: .bottom) { Divider() }
    }
}

/// Reflect remote changes in open rows without interrupting active IME input.
private struct SyncedDraft: ViewModifier {
    @Binding var draft: String
    let saved: String
    let focused: Bool

    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            content
                .onChange(of: saved) { _, value in
                    if !focused, draft != value { draft = value }
                }
                .onChange(of: focused) { _, active in
                    if !active, draft != saved { draft = saved }
                }
            if focused, draft != saved {
                Label(InterfaceLanguage.current.text("sync.editChanged"), systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// One unconverted time mark: seek chip, editable label, convert and delete.
private struct MarkRow: View {
    let meeting: MeetingRecord
    let mark: MeetingMark
    let focusedBlock: FocusState<UUID?>.Binding
    let onSeek: (TimeInterval) -> Void
    let onConvert: () -> Void

    @Environment(MeetingStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @State private var draft: String

    init(
        meeting: MeetingRecord,
        mark: MeetingMark,
        focusedBlock: FocusState<UUID?>.Binding,
        onSeek: @escaping (TimeInterval) -> Void,
        onConvert: @escaping () -> Void
    ) {
        self.meeting = meeting
        self.mark = mark
        self.focusedBlock = focusedBlock
        self.onSeek = onSeek
        self.onConvert = onConvert
        _draft = State(initialValue: mark.label)
    }

    private var isAnalyzing: Bool {
        store.analyzingMarkIDs.contains(mark.id)
    }

    private var canAnalyze: Bool {
        meeting.status == .completed
            && !meeting.segments.isEmpty
            && settings.isSummaryConfigured
    }

    var body: some View {
        NoteRow(
            time: mark.time,
            canPlay: meeting.duration > 0 && !meeting.isDeleted,
            onSeek: onSeek,
            analysis: mark.analysis,
            isAnalyzing: isAnalyzing,
            error: store.markAnalysisErrors[mark.id],
            canAnalyze: canAnalyze,
            isMark: true,
            regenerateKey: "analysis.markRegenerate",
            analyze: analyze
        ) {
            labelEditor
        } actions: {
            Button(action: onConvert) {
                Label(InterfaceLanguage.current.text("mark.convert"), systemImage: "square.and.pencil")
            }
            Button(role: .destructive) {
                store.deleteMark(markID: mark.id, meetingID: meeting.id)
            } label: {
                Label(InterfaceLanguage.current.text("mark.delete"), systemImage: "trash")
            }
        }
    }

    private var labelEditor: some View {
        TextField(InterfaceLanguage.current.text("mark.labelPlaceholder"), text: Binding(
            get: { draft },
            set: { newValue in
                if store.updateMarkLabel(newValue, markID: mark.id, meetingID: meeting.id, replacing: draft) {
                    draft = newValue
                }
            }
        ), axis: .vertical)
        .textFieldStyle(.plain)
        .focused(focusedBlock, equals: mark.id)
        .modifier(SyncedDraft(draft: $draft, saved: mark.label, focused: focusedBlock.wrappedValue == mark.id))
    }

    private func analyze() {
        Task {
            await store.analyzeMark(
                meetingID: meeting.id,
                markID: mark.id,
                settings: settings
            )
        }
    }
}

/// One key-note block: anchor chip, auto-growing IME-safe editor, LLM
/// analysis with regenerate, and delete. Cmd+Enter inserts a sibling block.
private struct KeyNoteBlockCard: View {
    let meeting: MeetingRecord
    let block: KeyNoteBlock
    let insertNote: (UUID?) -> UUID?
    let focusedBlock: FocusState<UUID?>.Binding
    let onSeek: (TimeInterval) -> Void
    let onDelete: () -> Void

    @Environment(MeetingStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @State private var draft: String

    init(
        meeting: MeetingRecord,
        block: KeyNoteBlock,
        insertNote: @escaping (UUID?) -> UUID?,
        focusedBlock: FocusState<UUID?>.Binding,
        onSeek: @escaping (TimeInterval) -> Void,
        onDelete: @escaping () -> Void
    ) {
        self.meeting = meeting
        self.block = block
        self.insertNote = insertNote
        self.focusedBlock = focusedBlock
        self.onSeek = onSeek
        self.onDelete = onDelete
        _draft = State(initialValue: block.text)
    }

    private var isAnalyzing: Bool {
        store.analyzingBlockIDs.contains(block.id)
    }

    private var canAnalyze: Bool {
        meeting.status == .completed
            && !meeting.segments.isEmpty
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && settings.isSummaryConfigured
    }

    var body: some View {
        NoteRow(
            time: block.anchorTime,
            canPlay: meeting.duration > 0 && !meeting.isDeleted,
            onSeek: onSeek,
            analysis: block.analysis,
            isAnalyzing: isAnalyzing,
            error: store.blockAnalysisErrors[block.id],
            canAnalyze: canAnalyze,
            isMark: false,
            regenerateKey: "analysis.regenerate",
            analyze: analyze
        ) {
            editor
        } actions: {
            deleteAction
        }
        .background(Color.accentColor.opacity(focusedBlock.wrappedValue == block.id ? 0.06 : 0))
        .contextMenu { deleteAction }
    }

    private var deleteAction: some View {
        Button(role: .destructive, action: onDelete) {
            Label(InterfaceLanguage.current.text("notes.block.delete"), systemImage: "trash")
        }
    }

    private var editor: some View {
        // Vertical-axis TextField sizes itself to its content exactly, so a
        // one-line note takes one line — no fixed box, no measuring twin.
        TextField(
            InterfaceLanguage.current.text("notes.block.placeholder"),
            text: Binding(
                get: { draft },
                set: { newValue in
                    if store.updateBlockText(newValue, blockID: block.id, meetingID: meeting.id, replacing: draft) {
                        draft = newValue
                    }
                }
            ),
            axis: .vertical
        )
        .textFieldStyle(.plain)
        .font(block.analysis.isEmpty ? .body : .body.weight(.semibold))
        .focused(focusedBlock, equals: block.id)
        .modifier(SyncedDraft(draft: $draft, saved: block.text, focused: focusedBlock.wrappedValue == block.id))
        .onKeyPress(phases: .down) { press in
            guard press.key == .return, press.modifiers.contains(.command) else {
                return .ignored
            }
            if let newID = insertNote(block.id) {
                focusedBlock.wrappedValue = newID
            }
            return .handled
        }
    }

    private func analyze() {
        Task {
            await store.analyzeBlock(
                meetingID: meeting.id,
                blockID: block.id,
                settings: settings
            )
        }
    }
}

#Preview("Timed note") {
    @Previewable @State var draft = "Confirm the delivery schedule with the design team."
    NoteRow(
        time: 3723, canPlay: true, onSeek: { _ in }, analysis: "", isAnalyzing: false,
        error: nil, canAnalyze: true, isMark: false, regenerateKey: "analysis.regenerate", analyze: {}
    ) {
        TextField("", text: $draft, axis: .vertical).textFieldStyle(.plain)
    } actions: {
        Button(InterfaceLanguage.current.text("notes.block.delete"), role: .destructive) {}
    }
    .padding(.horizontal, 20)
}
