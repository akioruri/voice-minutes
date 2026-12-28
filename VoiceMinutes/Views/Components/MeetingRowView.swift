import SwiftUI

struct MeetingRowView: View {
    @Environment(MeetingStore.self) private var store

    @Environment(\.dynamicTypeSize) private var typeSize
    let meeting: MeetingRecord
    var isRecording = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(meeting.title)
                .font(.headline)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                .frame(maxWidth: .infinity, alignment: .leading)

            let metadata = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
                : AnyLayout(HStackLayout(spacing: 8))
            metadata {
                Text(meeting.createdAt, format: .dateTime.month().day().hour().minute())
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                if meeting.duration > 0 {
                    if !store.hasLocalAudio(for: meeting) {
                        Image(systemName: "icloud.and.arrow.down")
                            .accessibilityLabel(InterfaceLanguage.current.text("sync.audioNotOnDevice"))
                            .help(InterfaceLanguage.current.text("sync.audioNotOnDevice"))
                    } else if (try? store.database?.pinned(meeting.id)) == true {
                        Image(systemName: "pin.fill")
                            .accessibilityLabel(InterfaceLanguage.current.text("sync.keptOffline"))
                            .help(InterfaceLanguage.current.text("sync.keptOffline"))
                    }
                    Text(Self.formatDuration(meeting.duration))
                        .monospacedDigit()
                        .fixedSize()
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)

            if let position = store.queuePosition(for: meeting.id) {
                Label(InterfaceLanguage.current.format("queue.position", position), systemImage: "clock")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if store.processingMeetingID == meeting.id {
                Label(store.processingMessage, systemImage: meeting.stage == .minutes ? "doc.text" : "waveform")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                if let chunks = store.chunkProgress {
                    ProgressView(value: Double(chunks.completed), total: Double(chunks.total))
                        .accessibilityHidden(true)
                }
            } else if isRecording || meeting.status != .completed {
                let title = isRecording ? InterfaceLanguage.current.text("recording.inProgress") : meeting.status.title
                Label(title, systemImage: isRecording ? "waveform" : statusIcon)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(isRecording || meeting.status == .failed ? Color.red : Color.secondary)
            } else if !meeting.isDeleted, store.selectedFolderID == nil, let folderName {
                Label(folderName, systemImage: "folder")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private var folderName: String? {
        guard let folderID = meeting.folderID else {
            return nil
        }
        return store.folders.first { $0.id == folderID }?.name
    }

    private var statusIcon: String {
        switch meeting.status {
        case .pending:
            return "clock"
        case .processing:
            return "waveform"
        case .completed:
            return "checkmark.circle"
        case .failed:
            return "exclamationmark.triangle"
        }
    }

    static func formatDuration(_ duration: TimeInterval) -> String {
        guard duration.isFinite, duration >= 0, duration < Double(Int.max) else { return "–:––" }
        let totalSeconds = Int(duration.rounded())
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60

        if hours > 0 {
            return String(format: "%lld:%02lld:%02lld", hours, minutes, seconds)
        }
        return String(format: "%lld:%02lld", minutes, seconds)
    }
}
