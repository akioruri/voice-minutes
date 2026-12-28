import Foundation

// MARK: - Meeting state

nonisolated enum MeetingStatus: String, Codable, Sendable {
    case pending
    case processing
    case completed
    case failed

    @MainActor var title: String {
        let language = InterfaceLanguage.current

        switch self {
        case .pending:
            return language.text("status.pending")
        case .processing:
            return language.text("status.processing")
        case .completed:
            return language.text("status.completed")
        case .failed:
            return language.text("status.failed")
        }
    }
}

// MARK: - Library models

nonisolated struct MeetingFolder: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    let createdAt: Date
    var updatedAt: Date
    /// Optional minutes-prompt override from the prompt library; nil means
    /// the global default applies.
    var promptID: UUID?

    init(
        id: UUID = UUID(),
        name: String,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        promptID: UUID? = nil
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.promptID = promptID
    }
}

/// Identifies the collection currently shown in the meeting list.
nonisolated enum LibrarySelection: Hashable, Sendable {
    case all
    case unfiled
    case recentlyDeleted
    case folder(UUID)
}

/// A time mark dropped while recording. Independent from key-note blocks:
/// it shows in the transcript overlay and can be converted into a block,
/// which then inherits the mark's time as its optional anchor.
nonisolated struct MeetingMark: Identifiable, Codable, Hashable, Sendable, AnalyzableAnnotation {
    let id: UUID
    var time: TimeInterval
    var label: String
    /// LLM summary of the transcript around this time point.
    var analysis = ""
    let createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        time: TimeInterval,
        label: String = "",
        analysis: String = "",
        createdAt: Date = Date(),
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.time = time
        self.label = label
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.analysis = analysis
    }
}

/// One independent key-note block. Blocks created directly carry no anchor;
/// blocks converted from a mark inherit its time. `analysis` holds the LLM
/// explanation of the block against the transcript.
nonisolated struct KeyNoteBlock: Identifiable, Codable, Hashable, Sendable, AnalyzableAnnotation {
    let id: UUID
    var text: String
    var analysis = ""
    var anchorTime: TimeInterval?
    let createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        text: String = "",
        analysis: String = "",
        anchorTime: TimeInterval? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.text = text
        self.anchorTime = anchorTime
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.analysis = analysis
    }

    /// The block a mark converts into: time becomes the anchor, label the text.
    init(converting mark: MeetingMark) {
        self.init(id: mark.id, text: mark.label, anchorTime: mark.time, createdAt: mark.createdAt)
        analysis = mark.analysis
    }

    mutating func touch() {
        updatedAt = Date()
    }
}

nonisolated struct MeetingRecord: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var folderID: UUID?
    var title: String
    let createdAt: Date
    /// Last local mutation time. The iCloud sync layer merges records by it
    /// (last writer wins), so every mutation must call `touch()`.
    var updatedAt: Date
    var duration: TimeInterval
    var audioFileName: String
    var audioPath: String { "Meetings/\(id.uuidString)/\(audioFileName)" }
    var status: MeetingStatus
    var stage: ProcessingStage = .transcription
    var transcriptRevision = Generation()
    var minutesRevision = Generation()
    /// A list row has no children until detail, export or sync requests them.
    var detailsLoaded = true
    var segments: [TranscriptSegment]
    @MainActor var transcriptSRT: String { SRTBuilder.make(from: segments) }
    var minutesMarkdown: String
    /// Time marks dropped while recording, not yet converted into blocks.
    var marks: [MeetingMark]
    /// Independent key-note blocks; anchors are optional.
    var keyNoteBlocks: [KeyNoteBlock]
    var errorMessage: String?
    var deletedAt: Date?

    init(
        id: UUID = UUID(),
        folderID: UUID? = nil,
        title: String,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        duration: TimeInterval = 0,
        audioFileName: String,
        status: MeetingStatus = .pending,
        segments: [TranscriptSegment] = [],
        minutesMarkdown: String = "",
        marks: [MeetingMark] = [],
        keyNoteBlocks: [KeyNoteBlock] = [],
        errorMessage: String? = nil,
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.folderID = folderID
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.duration = duration
        self.audioFileName = audioFileName
        self.status = status
        self.segments = segments
        self.stage = segments.isEmpty ? .transcription : .minutes
        self.minutesMarkdown = minutesMarkdown
        self.marks = marks
        self.keyNoteBlocks = keyNoteBlocks
        self.errorMessage = errorMessage
        self.deletedAt = deletedAt
    }

    var isDeleted: Bool {
        deletedAt != nil
    }

    /// Marks the record as changed so the sync layer picks it up.
    mutating func touch() {
        updatedAt = Date()
    }
}

nonisolated struct TranscriptSegment: Identifiable, Codable, Hashable, Sendable {
    /// The half-open interval keeps pauses unhighlighted, including between speakers.
    static func activeID(in sentences: [Self], at time: TimeInterval, preferred: UUID?) -> UUID? {
        let active = { (sentence: Self) in sentence.start <= time && time < sentence.end }
        if let preferred, sentences.contains(where: { $0.id == preferred && active($0) }) {
            return preferred
        }
        return sentences.last(where: active)?.id
    }

    let id: UUID
    let start: TimeInterval
    let end: TimeInterval
    let text: String
    var attributedText: String {
        guard let speakerID = displaySpeaker else { return text }
        return "[\(speakerID)] \(text)"
    }

    let speakerID: String?
    var speakerName: String?
    var displaySpeaker: String? { speakerName ?? speakerID }
    let estimated: Bool

    nonisolated init(
        id: UUID = UUID(),
        start: TimeInterval,
        end: TimeInterval,
        text: String,
        speakerID: String? = nil,
        estimated: Bool = false
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.text = text
        self.speakerID = speakerID
        self.estimated = estimated
    }
}

// MARK: - Transcription models

nonisolated struct AudioChunk: Codable, Sendable {
    let index: Int
    let fileURL: URL
    let originalStart: TimeInterval
    let duration: TimeInterval

    var originalEnd: TimeInterval {
        originalStart + duration
    }
}
