import SwiftUI

struct ProcessingProgressView: View {
    @Environment(MeetingStore.self) private var store
    let meeting: MeetingRecord

    var body: some View {
        let language = InterfaceLanguage.current
        let summarizing = meeting.stage == .minutes
        let preview = store.transcriptPreview
        VStack(alignment: .leading, spacing: 12) {
            Label(language.text(summarizing ? "content.tab.minutes" : "content.tab.transcript"),
                  systemImage: summarizing ? "doc.text" : "waveform")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            if let chunks = store.chunkProgress, !summarizing {
                ProgressView(value: Double(chunks.completed), total: Double(chunks.total)) {
                    Text(store.processingMessage)
                }
            } else {
                HStack(alignment: .top, spacing: 10) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(store.processingMessage)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(.secondary)
            }
            if !preview.isEmpty {
                Divider()
                Text(language.text(summarizing ? "content.tab.transcript" : "progress.preview"))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                ScrollView {
                    Text(verbatim: preview)
                        .lineSpacing(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(.vertical, 4)
                }
                .defaultScrollAnchor(summarizing ? .top : .bottom)
                .id(summarizing)
                .defaultScrollAnchor(.top, for: .alignment)
            }
        }
        .frame(maxWidth: 820, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }
}
