import CryptoKit
import Foundation

nonisolated enum ProcessingStage: String, Codable, Sendable {
    case transcription, minutes
}

/// Each complete generation has its own identity, independent of meeting edits.
nonisolated struct Generation: Codable, Hashable, Sendable {
    let id: UUID
    let created: Date
    let model: String

    init(id: UUID = UUID(), created: Date = Date(), model: String = "") {
        self.id = id
        self.created = created
        self.model = model
    }

    /// A provider label belongs to one transcript. Display names can change independently.
    func speakerID(_ source: String) -> UUID {
        let hash = SHA256.hash(data: Data((id.uuidString + ":" + source).utf8))
        return hash.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

nonisolated extension MeetingRecord {
    mutating func replaceTranscript(_ sentences: [TranscriptSegment], model: String, summarize: Bool) {
        transcriptRevision = Generation(model: model)
        minutesRevision = Generation()
        segments = sentences
        minutesMarkdown = ""
        stage = .minutes
        status = summarize ? .processing : .completed
        errorMessage = nil
    }

    mutating func replaceMinutes(_ text: String, model: String) {
        minutesRevision = Generation(model: model)
        minutesMarkdown = text
    }

    var needsMinutesOnly: Bool { stage == .minutes && !segments.isEmpty }

}
