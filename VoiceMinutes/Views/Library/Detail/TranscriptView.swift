import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Line-by-line transcript that highlights the cue currently being played and
/// lets the listener tap a line to jump the audio to it.
struct TranscriptView: View {
    @Environment(MeetingStore.self) private var store
    @State private var editingSource: String?
    @State private var speakerDraft = ""
    @State private var finding = false
    @State private var destination: UUID?
    @State private var located: UUID?
    let meetingID: UUID
    let cues: [TranscriptSegment]
    let onTarget: (PlaybackCoordinator.Target) -> Void
    let onNote: (TimeInterval) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var followsPlayback = true
    let player: MeetingAudioPlayer
    let markers: [TranscriptMarker]
    let onConvertMark: ((UUID) -> Void)?
    let onDeleteMark: ((UUID) -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Cues and time markers merged into one chronological timeline.
    private enum Row: Identifiable {
        case cue(TranscriptSegment)
        case marker(TranscriptMarker)

        var id: UUID {
            switch self {
            case .cue(let cue):
                return cue.id
            case .marker(let marker):
                return marker.id
            }
        }

        var time: TimeInterval {
            switch self {
            case .cue(let cue):
                return cue.start
            case .marker(let marker):
                return marker.time
            }
        }
    }

    // Build the timeline when inputs change, outside the player's 5 Hz observation.
    private let rows: [Row]

    init(meetingID: UUID, cues: [TranscriptSegment],
         onTarget: @escaping (PlaybackCoordinator.Target) -> Void,
         onNote: @escaping (TimeInterval) -> Void, player: MeetingAudioPlayer,
         markers: [TranscriptMarker] = [], onConvertMark: ((UUID) -> Void)? = nil,
         onDeleteMark: ((UUID) -> Void)? = nil) {
        self.meetingID = meetingID
        self.cues = cues
        self.onTarget = onTarget
        self.onNote = onNote
        self.player = player
        self.markers = markers
        self.onConvertMark = onConvertMark
        self.onDeleteMark = onDeleteMark
        rows = (cues.map(Row.cue) + markers.map(Row.marker)).sorted { $0.time < $1.time }
    }

    private var activeCueID: UUID? {
        guard player.duration > 0 else {
            return nil
        }
        return TranscriptSegment.activeID(in: cues, at: player.currentTime, preferred: player.preferredSentenceID)
    }

    var body: some View {
        let playingID = activeCueID
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(rows) { row in
                        switch row {
                        case .cue(let cue):
                            cueRow(cue, isActive: cue.id == playingID)
                                .overlay { matchOutline(cue.id) }
                                .id(cue.id)
                        case .marker(let marker):
                            markerRow(marker)
                                .overlay { matchOutline(marker.id) }
                                .id(marker.id)
                        }
                    }
                }
                .frame(maxWidth: 820, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 20)
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .safeAreaInset(edge: .top, spacing: 0) {
                if !cues.isEmpty || !markers.isEmpty {
                    Button { finding = true } label: {
                        Label(InterfaceLanguage.current.text("transcript.find"), systemImage: "magnifyingglass")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            #if os(iOS)
                            .frame(minHeight: 44)
                            #else
                            .frame(minHeight: 30)
                            #endif
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .background(.quaternary, in: .rect(cornerRadius: 10))
                    .frame(maxWidth: 820)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 6)
                    #if os(macOS)
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                    #endif
                }
            }
            .sheet(isPresented: $finding, onDismiss: {
                guard let destination else { return }
                self.destination = nil
                followsPlayback = false
                located = destination
                proxy.scrollTo(destination, anchor: .center)
            }) {
                TranscriptFinder(cues: cues, markers: markers) { id in
                    destination = id
                    finding = false
                }
            }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { followsPlayback = false }
            }
            .safeAreaInset(edge: .bottom) {
                if !followsPlayback, player.isPlaying || player.currentTime > 0, !cues.isEmpty {
                    Button {
                        located = nil
                        followsPlayback = true
                        let nearest = cues.last { $0.start <= player.currentTime } ?? cues.first
                        if let id = activeCueID ?? nearest?.id {
                            withAnimation(reduceMotion ? nil : .snappy) { proxy.scrollTo(id, anchor: .center) }
                        }
                    } label: {
                        Label(InterfaceLanguage.current.text("audio.follow"), systemImage: "scope")
                    }
                    .buttonStyle(.glass)
                    #if os(iOS)
                    .controlSize(.large)
                    #endif
                    .padding(8)
                }
            }
            .onAppear {
                if followsPlayback, let activeCueID { proxy.scrollTo(activeCueID, anchor: .center) }
            }
            .onChange(of: playingID) { _, newValue in
                if followsPlayback, let newValue {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
                        proxy.scrollTo(newValue, anchor: .center)
                    }
                }
            }
        }
        .overlay {
            if cues.isEmpty && markers.isEmpty {
                ContentUnavailableView(
                    InterfaceLanguage.current.text("meeting.transcriptEmptyTitle"),
                    systemImage: "captions.bubble",
                    description: Text(InterfaceLanguage.current.text("meeting.transcriptEmptyDescription"))
                )
            }
        }
        .alert(InterfaceLanguage.current.text("speaker.rename"), isPresented: Binding(
            get: { editingSource != nil }, set: { if !$0 { editingSource = nil } }
        ), presenting: editingSource) { source in
            TextField(source, text: $speakerDraft)
            Button(InterfaceLanguage.current.text("common.cancel"), role: .cancel) {}
            Button(InterfaceLanguage.current.text("common.save")) {
                store.renameSpeaker(source, to: speakerDraft, meetingID: meetingID)
            }
        }
    }

    @ViewBuilder
    private func matchOutline(_ id: UUID) -> some View {
        if located == id {
            RoundedRectangle(cornerRadius: 8).strokeBorder(.tint, lineWidth: 2)
                .allowsHitTesting(false)
        }
    }

    private func timelineRow<Content: View>(
        time: TimeInterval, target: PlaybackCoordinator.Target, estimated: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        return Button {
            located = nil
            followsPlayback = true
            onTarget(target)
        } label: {
            layout {
                let stamp = MeetingRowView.formatDuration(time)
                Text(verbatim: (estimated ? "≈ " : "") + stamp)
                    .accessibilityLabel(estimated ? InterfaceLanguage.current.format("transcript.approximate", stamp) : stamp)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.primary.opacity(0.78))
                    .fixedSize()
                    .frame(minWidth: stacked ? nil : 60, alignment: .trailing)
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            #if os(iOS)
            .frame(minHeight: 44)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(InterfaceLanguage.current.text("audio.playFromHere"))
    }

    private func markerRow(_ marker: TranscriptMarker) -> some View {
        timelineRow(time: marker.time, target: .time(marker.time)) {
            Label {
                Text(marker.text.isEmpty ? InterfaceLanguage.current.text("mark.emptyLabel") : marker.text)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
            } icon: {
                Image(systemName: "bookmark.fill").foregroundStyle(.tint)
            }
        }
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .contextMenu {
            if marker.isMark {
                Button {
                    onConvertMark?(marker.id)
                } label: {
                    Label(InterfaceLanguage.current.text("mark.convert"), systemImage: "square.and.pencil")
                }
                Button(role: .destructive) {
                    onDeleteMark?(marker.id)
                } label: {
                    Label(InterfaceLanguage.current.text("mark.delete"), systemImage: "trash")
                }
            }
        }
    }

    private func cueRow(_ cue: TranscriptSegment, isActive: Bool) -> some View {
        return timelineRow(time: cue.start, target: .sentence(cue.id), estimated: cue.estimated) {
            VStack(alignment: .leading, spacing: 3) {
                if let speaker = cue.displaySpeaker {
                    Label(speaker, systemImage: "person.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary.opacity(0.78))
                }
                Text(verbatim: cue.text)
                    .font(.body)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .background(
            isActive ? Color.accentColor.opacity(0.12) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay(alignment: .leading) {
            if isActive {
                Capsule().fill(.tint).frame(width: 3).padding(.vertical, 6)
            }
        }
        .contextMenu {
            Button {
                #if os(macOS)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(cue.text, forType: .string)
                #else
                UIPasteboard.general.string = cue.text
                #endif
            } label: {
                Label(InterfaceLanguage.current.text("transcript.copy"), systemImage: "doc.on.doc")
            }
            Button { onNote(cue.start) } label: {
                Label(InterfaceLanguage.current.text("notes.atSentence"), systemImage: "square.and.pencil")
            }
            if let source = cue.speakerID {
                Button(InterfaceLanguage.current.text("speaker.rename")) {
                    speakerDraft = cue.displaySpeaker ?? source
                    editingSource = source
                }
            }
        }
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

/// Search a snapshot so playback ticks never reset the results or the keyboard.
private struct TranscriptFinder: View {
    let cues: [TranscriptSegment]
    let markers: [TranscriptMarker]
    let select: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    private var language: InterfaceLanguage { .current }

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let hits = term.isEmpty ? cues : cues.filter { $0.attributedText.localizedStandardContains(term) }
        let marks = markers.filter { term.isEmpty || title($0).localizedStandardContains(term) }
            .sorted { $0.time < $1.time }
        NavigationStack {
            List {
                if !marks.isEmpty {
                    Section(language.text("transcript.anchors")) {
                        ForEach(marks) { mark in
                            result(mark.id, time: mark.time, text: title(mark))
                        }
                    }
                }
                if !hits.isEmpty {
                    Section(DetailContent.transcript.title) {
                        ForEach(hits) { cue in
                            result(cue.id, time: cue.start, text: cue.attributedText, estimated: cue.estimated)
                        }
                    }
                }
            }
            .overlay {
                if hits.isEmpty && marks.isEmpty {
                    ContentUnavailableView.search(text: term)
                }
            }
            .searchable(text: $query, prompt: Text(language.text("transcript.prompt")))
            .searchFocused($searchFocused)
            .onAppear { searchFocused = true }
            .navigationTitle(language.text("transcript.find"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(language.text("common.cancel")) { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 420)
        #endif
    }

    private func title(_ marker: TranscriptMarker) -> String {
        marker.text.isEmpty ? language.text("mark.emptyLabel") : marker.text
    }

    private func result(_ id: UUID, time: TimeInterval, text: String, estimated: Bool = false) -> some View {
        Button { select(id) } label: {
            VStack(alignment: .leading, spacing: 4) {
                let stamp = MeetingRowView.formatDuration(time)
                Text(verbatim: (estimated ? "≈ " : "") + stamp)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.tint)
                    .accessibilityLabel(estimated ? language.format("transcript.approximate", stamp) : stamp)
                Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
