import Foundation

/// Serializes ordered transcript segments as SubRip text.
enum SRTBuilder {
    static func make(from segments: [TranscriptSegment]) -> String {
        let ordered = segments
            .filter {
                $0.start.isFinite && $0.end.isFinite && $0.end > max(0, $0.start)
                    && $0.end < Double(Int.max / 2_000)
                    && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            .sorted { $0.start < $1.start }

        var output: [String] = []
        var previousEnd = 0

        for (index, segment) in ordered.enumerated() {
            // Keep cues monotonic because providers may return slightly overlapping times.
            let start = max(previousEnd, Int((max(0, segment.start) * 1_000).rounded()))
            let end = max(start + 1, Int((segment.end * 1_000).rounded()))
            let text = segment.attributedText
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")

            output.append(String(index + 1))
            output.append("\(timestamp(start)) --> \(timestamp(end))")
            output.append(text)
            output.append("")
            previousEnd = end
        }

        return output.joined(separator: "\n")
    }

    private static func timestamp(_ totalMilliseconds: Int) -> String {
        let milliseconds = totalMilliseconds % 1_000
        let totalSeconds = totalMilliseconds / 1_000
        let secondsPart = totalSeconds % 60
        let totalMinutes = totalSeconds / 60
        let minutes = totalMinutes % 60
        let hours = totalMinutes / 60

        return String(
            format: "%02lld:%02lld:%02lld,%03lld",
            hours,
            minutes,
            secondsPart,
            milliseconds
        )
    }
}

/// A time-anchored overlay row in the transcript: an unconverted recording
/// mark (`isMark`) or a key-note block that inherited a mark's anchor.
/// View-only: never written into exported SRT.
struct TranscriptMarker: Identifiable, Hashable, Sendable {
    let id: UUID
    let time: TimeInterval
    let text: String
    let isMark: Bool
}
