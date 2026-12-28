import Foundation
import NaturalLanguage

nonisolated enum SentenceSplitter {
    @concurrent static func process(_ segments: [TranscriptSegment], duration: Double) async -> [TranscriptSegment] {
        split(segments, duration: duration)
    }

    static func split(_ segments: [TranscriptSegment], duration: Double) -> [TranscriptSegment] {
        let tokenizer = NLTokenizer(unit: .sentence)
        var result: [TranscriptSegment] = []
        for segment in segments where segment.start.isFinite && segment.end.isFinite {
            let start = max(0, segment.start)
            let end = duration > 0 ? min(duration, segment.end) : segment.end
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, end > start else { continue }
            tokenizer.string = text
            let ranges = tokenizer.tokens(for: text.startIndex..<text.endIndex)
            let boundaries = [text.startIndex] + ranges.dropFirst().map(\.lowerBound) + [text.endIndex]
            let length = Double(text.utf16.count)
            var time = start
            for (left, right) in zip(boundaries, boundaries.dropFirst()) {
                let next = start + (end - start) * Double(right.utf16Offset(in: text)) / length
                result.append(TranscriptSegment(
                    start: time, end: next,
                    text: String(text[left..<right]).trimmingCharacters(in: .whitespacesAndNewlines),
                    speakerID: segment.speakerID,
                    estimated: segment.estimated || boundaries.count > 2
                ))
                time = next
            }
        }
        // Splitting a long turn can put its later sentences after another speaker's interjection.
        return result.sorted { $0.start < $1.start }
    }
}
