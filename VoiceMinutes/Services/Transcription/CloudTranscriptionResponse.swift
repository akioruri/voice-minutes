import Foundation

struct CloudTranscriptionResponse: Decodable, Sendable {
    let model: String?
    let text: String?
    let language: String?
    let duration: Double?
    let segments: [CloudTranscriptionSegment]?
}

struct CloudTranscriptionSegment: Decodable, Sendable {
    let text: String
    let start: Double?
    let end: Double?
    let speakerID: String?

    init(
        text: String,
        start: Double?,
        end: Double?,
        speakerID: String? = nil
    ) {
        self.text = text
        self.start = start
        self.end = end
        self.speakerID = speakerID
    }

    enum CodingKeys: String, CodingKey {
        case text
        case start
        case end
        case speaker
        case speakerID = "speaker_id"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        start = try container.decodeIfPresent(Double.self, forKey: .start)
        end = try container.decodeIfPresent(Double.self, forKey: .end)
        func label(_ key: CodingKeys) -> String? {
            if let value = try? container.decode(Int.self, forKey: key) { return String(value) }
            let value = try? container.decode(String.self, forKey: key)
            return value?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        speakerID = [label(.speaker), label(.speakerID)].compactMap { $0 }.first { !$0.isEmpty }
    }
}

/// Only the done event commits a transcript. Deltas are provisional.
struct TranscriptStream {
    private struct Event: Decodable {
        let type: String
        let delta: String?
        let message: String?
    }

    private(set) var preview = ""
    private var segments: [CloudTranscriptionSegment] = []

    mutating func consume(_ data: Data) throws -> CloudTranscriptionResponse? {
        let decoder = JSONDecoder()
        let event = try decoder.decode(Event.self, from: data)
        switch event.type {
        case "transcript.text.delta":
            preview += event.delta ?? ""
        case "transcript.text.segment":
            segments.append(try decoder.decode(CloudTranscriptionSegment.self, from: data))
        case "transcript.text.done":
            let result = try decoder.decode(CloudTranscriptionResponse.self, from: data)
            return CloudTranscriptionResponse(
                model: result.model, text: result.text, language: result.language,
                duration: result.duration,
                segments: result.segments?.isEmpty == false ? result.segments : segments
            )
        case "error", "transcript.text.failed":
            throw CloudAIError.invalidResponse(event.message ?? event.type)
        default:
            break
        }
        return nil
    }
}

// MARK: - SRT parsing

enum CloudSRTParser {
    static func parse(_ raw: String) -> [CloudTranscriptionSegment] {
        let lines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var segments: [CloudTranscriptionSegment] = []
        var index = 0

        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            guard line.contains("-->") else {
                index += 1
                continue
            }

            let parts = line.components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = parseTimestamp(parts[0]),
                  let end = parseTimestamp(parts[1]), end > start else {
                index += 1
                continue
            }

            index += 1
            var textLines: [String] = []
            while index < lines.count,
                  !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                textLines.append(
                    lines[index].trimmingCharacters(in: .whitespaces)
                )
                index += 1
            }

            let text = textLines.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                segments.append(
                    CloudTranscriptionSegment(
                        text: text,
                        start: start,
                        end: end
                    )
                )
            }
        }

        return segments
    }

    private static func parseTimestamp(_ value: String) -> Double? {
        let normalized = value
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        let components = normalized.split(separator: ":", omittingEmptySubsequences: false)
        guard components.count == 3,
              let hours = Double(components[0]),
              let minutes = Double(components[1]),
              let seconds = Double(components[2]),
              hours.isFinite, hours >= 0, hours.rounded() == hours,
              (0..<60).contains(minutes), minutes.rounded() == minutes,
              (0..<60).contains(seconds) else {
            return nil
        }
        let time = hours * 3_600 + minutes * 60 + seconds
        return time.isFinite ? time : nil
    }
}
