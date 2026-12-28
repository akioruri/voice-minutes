import SwiftUI

struct RecordingBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isRecording: Bool
    let recordingDuration: TimeInterval
    let onToggleRecording: () -> Void
    let onMark: () -> Void
    var onReturn: (() -> Void)? = nil

    private var elapsed: some View {
        Text(MeetingRowView.formatDuration(recordingDuration))
            .font(.headline.monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.85)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                HStack(spacing: 0) {
                    if isRecording { timer.fixedSize(horizontal: true, vertical: false) }
                    recordButton
                }
                .glassEffect(.regular, in: .capsule)
                if isRecording { markButton }
            }
            if isRecording {
                VStack(spacing: 8) {
                    timer
                    HStack(spacing: 20) {
                        recordButton.glassEffect(.regular, in: .circle)
                        markButton
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.28), value: isRecording)
        .padding(.horizontal, 12)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var timer: some View {
        if let onReturn {
            Button(action: onReturn) {
                HStack(spacing: 4) {
                    elapsed
                    Image(systemName: "chevron.forward").font(.caption.bold())
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(InterfaceLanguage.current.text("recording.return"))
            .accessibilityLabel(InterfaceLanguage.current.text("recording.return"))
            .accessibilityValue(MeetingRowView.formatDuration(recordingDuration))
        } else {
            elapsed.padding(.horizontal, 10).accessibilityHidden(true)
        }
    }

    private var recordButton: some View {
        RecordButton(
            isRecording: isRecording,
            duration: recordingDuration,
            action: onToggleRecording
        )
    }

    private var markButton: some View {
        Button(action: onMark) {
            Label(InterfaceLanguage.current.text("recording.mark"), systemImage: "bookmark.fill")
                .labelStyle(.iconOnly)
                .font(.title3.weight(.medium))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(.black)
                .frame(width: 52, height: 52)
                .background(.yellow, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(InterfaceLanguage.current.text("recording.mark"))
    }
}

/// A stable recording target with a separate, expandable elapsed-time label.
private struct RecordButton: View {
    let isRecording: Bool
    let duration: TimeInterval
    let action: () -> Void

    var body: some View {
        let label = InterfaceLanguage.current.text(isRecording ? "recording.stop" : "recording.start")
        Button(action: action) {
            RoundedRectangle(cornerRadius: isRecording ? 5 : 17, style: .circular)
                .fill(.red)
                .frame(width: isRecording ? 22 : 34, height: isRecording ? 22 : 34)
                .frame(width: 52, height: 52)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(isRecording ? MeetingRowView.formatDuration(duration) : "")
        .help(label)
    }
}

#Preview("Recording controls") {
    VStack {
        RecordingBar(isRecording: false, recordingDuration: 0, onToggleRecording: {}, onMark: {})
        RecordingBar(isRecording: true, recordingDuration: 3723, onToggleRecording: {}, onMark: {})
        RecordingBar(isRecording: true, recordingDuration: 43842, onToggleRecording: {}, onMark: {})
            .dynamicTypeSize(.accessibility5)
    }
    .frame(width: 280)
}
