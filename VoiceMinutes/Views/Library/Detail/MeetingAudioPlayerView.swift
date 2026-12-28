import SwiftUI

/// Keeps the primary playback action visible without displacing meeting content.
struct MeetingAudioPlayerView: View {
    let player: MeetingAudioPlayer
    var recordDuration: TimeInterval = 0
    var isDownloading = false
    @Environment(\.dynamicTypeSize) private var typeSize
    var onPlay: (() -> Void)?

    private var duration: TimeInterval { player.duration > 0 ? player.duration : recordDuration }
    private var canSeek: Bool { player.duration > 0 && !isDownloading }
    private var language: InterfaceLanguage { .current }

    var body: some View {
        if duration > 0 {
            #if os(macOS)
            HStack(spacing: 4) {
                transport
                time(player.currentTime)
                    .frame(minWidth: duration >= 3600 ? 54 : 36, alignment: .trailing)
                progress.padding(.horizontal, 6)
                time(duration).foregroundStyle(.primary)
            }
            .padding(.leading, 4)
            .padding(.trailing, 12)
            .padding(.vertical, 2)
            .glassEffect(.regular, in: .capsule)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(language.text("audio.controls"))
            #else
            ViewThatFits(in: .horizontal) {
                if !typeSize.isAccessibilitySize {
                    HStack(spacing: 0) {
                        transport
                        progress.frame(minWidth: 84).padding(.horizontal, 8)
                        compactTime
                    }
                    .padding(.leading, 4)
                    .padding(.trailing, 14)
                    .glassEffect(.regular, in: .capsule)
                }
                VStack(spacing: 4) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            progress.frame(minWidth: 72)
                            compactTime
                        }
                        VStack(spacing: 2) {
                            compactTime
                            progress
                        }
                    }
                    HStack(spacing: 16) { transport }
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .glassEffect(.regular, in: .rect(cornerRadius: 26))
            }
            #endif
        }
    }

    @ViewBuilder
    private var transport: some View {
        skipButton(forward: false)
        playButton
        skipButton(forward: true)
    }

    // Reserve enough space for the longest timestamp to keep the slider stable.
    private var compactTime: some View {
        time(duration)
            .hidden()
            .overlay(alignment: .trailing) {
                time(player.currentTime)
            }
            .accessibilityHidden(true)
    }

    private var position: String {
        MeetingRowView.formatDuration(player.currentTime) + " / " + MeetingRowView.formatDuration(duration)
    }

    private var progress: some View {
        Slider(
            value: Binding(
                get: { min(player.currentTime, duration) },
                set: { player.seek(to: $0) }
            ),
            in: 0...duration
        ) {
            Text(language.text("audio.progress"))
        }
        .labelsHidden()
        .accessibilityLabel(language.text("audio.progress"))
        .accessibilityValue(position)
        .disabled(!canSeek)
    }

    private func time(_ value: TimeInterval) -> some View {
        Text(MeetingRowView.formatDuration(value))
            .font(.subheadline.monospacedDigit())
            .fixedSize()
    }

    private var playButton: some View {
        let key = isDownloading ? "common.cancel" : (player.isPlaying ? "audio.pause" : "audio.play")
        return transportButton(key, isDownloading ? "xmark" : (player.isPlaying ? "pause.fill" : "play.fill")) {
            if let onPlay { onPlay() } else { player.togglePlayback() }
        }
    }

    private func skipButton(forward: Bool) -> some View {
        transportButton(forward ? "audio.skipForward" : "audio.skipBackward",
                        forward ? "goforward.15" : "gobackward.15") {
            player.skip(by: forward ? 15 : -15)
        }
        .disabled(!canSeek)
    }

    private func transportButton(_ key: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(language.text(key), systemImage: symbol)
                .labelStyle(.iconOnly)
                .font(.body.weight(.medium))
                .foregroundStyle(symbol == "play.fill" || symbol == "pause.fill" ? Color.accentColor : Color.primary)
                .imageScale(.medium)
                #if os(macOS)
                .frame(width: 32, height: 32)
                #else
                .frame(minWidth: 44, minHeight: 44)
                #endif
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(language.text(key))
    }
}
