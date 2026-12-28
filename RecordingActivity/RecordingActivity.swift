import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

struct RecordingActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingAttributes.self) { context in
            RecordingBanner(context: context)
                .activitySystemActionForegroundColor(.primary)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    RecordingStatus(context: context)
                        .padding(.leading, 6)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    MarkCount(context: context)
                        .padding(.trailing, 6)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack(spacing: 12) {
                        RecordingClock(context: context)
                            .font(.system(.title, design: .rounded, weight: .semibold))
                        RecordingControls(context: context)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
                }
            } compactLeading: {
                RecordingSymbol(stale: context.isStale)
                    .accessibilityLabel(context.isStale ? context.attributes.staleLabel : context.attributes.statusLabel)
            } compactTrailing: {
                RecordingClock(context: context)
                    .font(.system(.caption, design: .rounded, weight: .semibold))
                    .multilineTextAlignment(.trailing)
                    .frame(width: 54)
            } minimal: {
                RecordingSymbol(stale: context.isStale)
                    .accessibilityLabel(context.isStale ? context.attributes.staleLabel : context.attributes.statusLabel)
            }
            .keylineTint(context.isStale ? .orange : .red)
        }
    }
}

private struct RecordingBanner: View {
    let context: ActivityViewContext<RecordingAttributes>

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                RecordingStatus(context: context)
                RecordingClock(context: context)
                    .font(.system(.title, design: .rounded, weight: .semibold))
            }
            RecordingControls(context: context, showCount: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}

private struct RecordingControls: View {
    let context: ActivityViewContext<RecordingAttributes>
    var showCount = false

    @ViewBuilder
    var body: some View {
        let labels = context.attributes
        if !context.isStale {
            HStack(spacing: 10) {
                if let confirmation = context.state.confirmation {
                    Button(intent: intent("cancel")) {
                        Image(systemName: "xmark")
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(labels.cancelLabel)
                    .buttonStyle(.plain)
                    Button(intent: intent(confirmation)) {
                        Text(labels.confirmLabel)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .padding(.horizontal, 4)
                            .frame(minHeight: 32)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else {
                    Button(intent: intent("mark")) {
                        HStack(spacing: 5) {
                            Image(systemName: "bookmark.fill")
                            if showCount {
                                Text(context.state.markCount, format: .number)
                                    .monospacedDigit()
                                    .contentTransition(.numericText())
                            }
                        }
                        .frame(minWidth: 32, minHeight: 32)
                    }
                    .buttonBorderShape(showCount ? .capsule : .circle)
                    .accessibilityLabel(labels.markLabel)
                    .accessibilityValue(Text(context.state.markCount, format: .number))
                    .buttonStyle(.bordered)
                    Button(intent: intent("stop")) {
                        Image(systemName: "stop.fill")
                            .frame(width: 28, height: 28)
                    }
                    .buttonBorderShape(.circle)
                    .accessibilityLabel(labels.stopLabel)
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
            }
            .font(.headline)
            .buttonBorderShape(.capsule)
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func intent(_ action: String) -> RecordingAction {
        RecordingAction(sessionID: context.attributes.sessionID, action: action)
    }
}

private struct RecordingStatus: View {
    let context: ActivityViewContext<RecordingAttributes>

    var body: some View {
        HStack(spacing: 6) {
            RecordingSymbol(stale: context.isStale)
                .accessibilityHidden(true)
            Text(context.isStale ? context.attributes.staleLabel : context.attributes.statusLabel)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .font(.subheadline.weight(.semibold))
    }
}

private struct RecordingSymbol: View {
    let stale: Bool

    var body: some View {
        Image(systemName: stale ? "exclamationmark.circle" : "waveform")
            .foregroundStyle(stale ? Color.orange : Color.red)
    }
}

private struct RecordingClock: View {
    let context: ActivityViewContext<RecordingAttributes>

    var body: some View {
        if context.isStale {
            Text(verbatim: "–:––")
                .accessibilityLabel(context.attributes.staleLabel)
        } else {
            Text(timerInterval: context.attributes.startedAt...Date.distantFuture, countsDown: false)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }
}

private struct MarkCount: View {
    let context: ActivityViewContext<RecordingAttributes>

    var body: some View {
        if !context.isStale {
            Label {
                Text(context.state.markCount, format: .number)
                    .monospacedDigit()
            } icon: {
                Image(systemName: "bookmark.fill")
                    .font(.subheadline)
            }
            .font(.headline)
            .accessibilityLabel(context.attributes.marksLabel)
            .accessibilityValue(Text(context.state.markCount, format: .number))
        }
    }
}

#if DEBUG
private extension RecordingAttributes {
    static var sample: Self {
        Self(sessionID: "preview", markLabel: "Mark", stopLabel: "Stop",
             confirmLabel: "Confirm stop", cancelLabel: "Cancel",
             startedAt: .now.addingTimeInterval(-4825), statusLabel: "Recording",
             marksLabel: "Time Marks", staleLabel: "Check recording")
    }
}

#Preview("Lock Screen", as: .content, using: RecordingAttributes.sample) {
    RecordingActivity()
} contentStates: {
    RecordingAttributes.ContentState(markCount: 3)
}

#Preview("Confirm stop", as: .content, using: RecordingAttributes.sample) {
    RecordingActivity()
} contentStates: {
    RecordingAttributes.ContentState(markCount: 3, confirmation: "preview-confirmation")
}

#Preview("Dynamic Island", as: .dynamicIsland(.expanded), using: RecordingAttributes.sample) {
    RecordingActivity()
} contentStates: {
    RecordingAttributes.ContentState(markCount: 3)
}

#Preview("Compact", as: .dynamicIsland(.compact), using: RecordingAttributes.sample) {
    RecordingActivity()
} contentStates: {
    RecordingAttributes.ContentState(markCount: 3)
}

#Preview("Minimal", as: .dynamicIsland(.minimal), using: RecordingAttributes.sample) {
    RecordingActivity()
} contentStates: {
    RecordingAttributes.ContentState(markCount: 3)
}
#endif
