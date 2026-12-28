import Foundation

/// Uploads chunks concurrently and restores timestamps on the recording timeline.
@MainActor
enum ChunkTranscriber {
    static func globalSegments(
        from response: CloudTranscriptionResponse,
        chunk: AudioChunk,
        distinguishSpeakers: Bool = true,
        multipleChunks: Bool = false
    ) -> [TranscriptSegment] {
        guard chunk.originalStart.isFinite, chunk.originalEnd.isFinite, chunk.duration > 0 else { return [] }
        let rawSegments = (response.segments ?? []).filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        var result: [TranscriptSegment] = []

        func interval(_ segment: CloudTranscriptionSegment) -> Range<Double>? {
            guard let start = segment.start, let end = segment.end,
                  start.isFinite, end.isFinite, end > max(0, start), start < chunk.duration else { return nil }
            return max(0, start)..<min(chunk.duration, end)
        }

        func append(_ segment: CloudTranscriptionSegment, _ range: Range<Double>, estimated: Bool) {
            result.append(TranscriptSegment(
                start: chunk.originalStart + range.lowerBound,
                end: chunk.originalStart + range.upperBound,
                text: segment.text.trimmingCharacters(in: .whitespacesAndNewlines),
                speakerID: distinguishSpeakers ? segment.speakerID.map {
                    // Independent requests can reuse the same label for different voices.
                    multipleChunks ? "\(chunk.index + 1)·\($0)" : $0
                } : nil,
                estimated: estimated
            ))
        }

        // Preserve untimed words and their speakers. Only interpolate the missing run.
        var index = 0
        var previousEnd = 0.0
        while index < rawSegments.count {
            if let range = interval(rawSegments[index]) {
                append(rawSegments[index], range, estimated: false)
                previousEnd = range.upperBound
                index += 1
                continue
            }
            let first = index
            while index < rawSegments.count, interval(rawSegments[index]) == nil { index += 1 }
            let next = index < rawSegments.count ? interval(rawSegments[index])?.lowerBound : nil
            let upper = next ?? chunk.duration
            // Adjacent or overlapping speakers leave no gap. Share the boundary
            // with the neighboring cue instead of moving a known timestamp.
            let lower = previousEnd < upper ? previousEnd : max(0, upper - 0.2)
            let end = upper > lower ? upper : min(chunk.duration, lower + 0.2)
            let run = rawSegments[first..<index]
            let length = Double(run.reduce(0) { $0 + $1.text.utf16.count })
            var cursor = lower
            for segment in run {
                let stop = min(end, cursor + (end - lower) * Double(segment.text.utf16.count) / length)
                append(segment, cursor..<stop, estimated: true)
                cursor = stop
            }
        }

        if result.isEmpty,
           let text = response.text?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            result.append(
                TranscriptSegment(
                    start: chunk.originalStart,
                    end: chunk.originalEnd,
                    text: text,
                    estimated: true
                )
            )
        }

        return result
    }

    /// Hold later chunks until every earlier chunk has finished.
    @MainActor
    private final class Preview {
        var parts: [Int: String] = [:]
        var finished = Set<Int>()
        var visible: String {
            var index = 0
            while finished.contains(index) { index += 1 }
            return (0...index).compactMap { parts[$0] }.joined(separator: "\n")
        }
    }

    static func transcribe(
        _ chunks: [AudioChunk],
        service: CloudAIService,
        maximumConcurrency: Int,
        onPreview: @escaping @MainActor @Sendable (String) -> Void,
        onProgress: (Int, Int) -> Void
    ) async throws -> [TranscriptSegment] {
        guard !chunks.isEmpty else {
            return []
        }

        // Keep a bounded number of uploads in flight for provider rate limits.
        let concurrency = max(1, min(maximumConcurrency, chunks.count))
        var responses: [Int: CloudTranscriptionResponse] = [:]
        let preview = Preview()
        let streaming = service.transcriptionFields["stream"] == "true"
        var nextChunkIndex = 0
        var completedCount = 0

        try await withThrowingTaskGroup(
            of: (Int, CloudTranscriptionResponse).self
        ) { group in
            func addNextTask() {
                guard nextChunkIndex < chunks.count else {
                    return
                }

                let index = nextChunkIndex
                let chunk = chunks[index]
                nextChunkIndex += 1

                group.addTask {
                    let response = try await service.transcribe(fileURL: chunk.fileURL) { text in
                        preview.parts[index] = text
                        onPreview(preview.visible)
                    }
                    return (index, response)
                }
            }

            for _ in 0..<concurrency {
                addNextTask()
            }

            while let (index, response) = try await group.next() {
                responses[index] = response
                if streaming {
                    preview.parts[index] = response.text ?? response.segments?.map(\.text).joined(separator: " ")
                    preview.finished.insert(index)
                    onPreview(preview.visible)
                }
                completedCount += 1
                onProgress(completedCount, chunks.count)
                addNextTask()
            }
        }

        return chunks.enumerated().flatMap { index, chunk -> [TranscriptSegment] in
            guard let response = responses[index] else {
                return []
            }
            return globalSegments(
                from: response, chunk: chunk,
                distinguishSpeakers: service.distinguishSpeakers,
                multipleChunks: chunks.count > 1
            )
        }
    }
}
