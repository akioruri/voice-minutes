import Foundation
import SQLite3

extension LibraryDatabase {
    /// Negative positions distinguish marks from notes that also have a time anchor.
    func writeDetails(_ item: MeetingRecord, previous: MeetingRecord?) throws {
        let id = item.id
        let name = id.uuidString
        if previous?.minutesMarkdown != item.minutesMarkdown {
            let key = RecordKey("Minutes", RecordKey.minutesID(id))
            if item.minutesMarkdown.isEmpty {
                if try row(key) != nil { try erase(key) }
            } else {
                try write(
                    RecordRow(
                        Minutes(
                            recordName: key.id, meeting: id, markdown: item.minutesMarkdown,
                            createdAt: item.minutesRevision.created, updatedAt: item.updatedAt)))
            }
            try index(id, source: "minutes", body: item.minutesMarkdown)
        }
        if previous?.segments != item.segments {
            let existing = try rows("Speaker", where: "meeting=?", [name]).map { try $0.decode(Speaker.self) }
            let known = Dictionary(uniqueKeysWithValues: existing.map { ($0.sourceLabel, $0.recordName) })
            var people = [String: Speaker]()
            var sentences = [RecordRow]()
            for (i, segment) in item.segments.enumerated() {
                var person: UUID?
                if let source = segment.speakerID {
                    let speaker = Speaker(
                        recordName: known[source] ?? Generation(id: id).speakerID("speaker:" + source),
                        meeting: id, sourceLabel: source, displayName: segment.speakerName)
                    guard people[source] == nil || people[source] == speaker else {
                        throw DatabaseError(code: SQLITE_CONSTRAINT)
                    }
                    people[source] = speaker
                    person = speaker.recordName
                }
                sentences.append(
                    try RecordRow(
                        Sentence(
                            recordName: segment.id, meeting: id, speaker: person,
                            position: Int64(i), startTime: segment.start, endTime: segment.end, text: segment.text)))
            }
            for speaker in people.values { try write(RecordRow(speaker)) }
            try replaceOrdered("Sentence", id, sentences)
            for old in existing where people[old.sourceLabel] == nil { try erase(RecordKey("Speaker", old.recordName)) }
            try indexTranscript(item, previous: previous?.segments ?? [])
        }
        if previous?.marks != item.marks || previous?.keyNoteBlocks != item.keyNoteBlocks {
            var entries = [RecordRow]()
            for (i, mark) in item.marks.enumerated() {
                entries.append(
                    try RecordRow(
                        Annotation(
                            recordName: mark.id, meeting: id, content: mark.label,
                            aiContent: mark.analysis.isEmpty ? nil : mark.analysis, timestamp: mark.time,
                            position: -Int64(i) - 1, createdAt: mark.createdAt, updatedAt: mark.updatedAt)))
            }
            for (i, block) in item.keyNoteBlocks.enumerated() {
                entries.append(
                    try RecordRow(
                        Annotation(
                            recordName: block.id, meeting: id, content: block.text,
                            aiContent: block.analysis.isEmpty ? nil : block.analysis, timestamp: block.anchorTime,
                            position: Int64(i), createdAt: block.createdAt, updatedAt: block.updatedAt)))
            }
            try replaceOrdered("Annotation", id, entries)
            try indexNotes(item)
        }
    }

    private func replaceOrdered(_ type: String, _ owner: UUID, _ items: [RecordRow]) throws {
        let ids = Set(items.map(\.key.id))
        guard ids.count == items.count else { throw DatabaseError(code: SQLITE_CONSTRAINT) }
        var old = [UUID: Int64]()
        try run("SELECT recordName,position FROM \(type) WHERE meeting=?", [owner.uuidString]) {
            old[try uuid($0, 0)] = sqlite3_column_int64($0, 1)
        }
        for id in old.keys where !ids.contains(id) { try erase(RecordKey(type, id)) }
        for item in items
        where old[item.key.id] != nil && old[item.key.id] != (item.values["position"] as? NSNumber)?.int64Value {
            try run("UPDATE \(type) SET position=position+1000000000 WHERE recordName=?", [item.key.id.uuidString])
        }
        for item in items { try write(item) }
    }

    func expanded(_ source: MeetingRecord) throws -> MeetingRecord {
        guard !source.detailsLoaded else { return source }
        var item = source
        let args = [source.id.uuidString]
        try run(
            """
            SELECT s.recordName,startTime,endTime,text,p.sourceLabel,p.displayName FROM Sentence s
            LEFT JOIN Speaker p ON s.speaker=p.recordName WHERE s.meeting=? ORDER BY position
            """, args
        ) { r in
            var segment = TranscriptSegment(
                id: try uuid(r, 0), start: sqlite3_column_double(r, 1),
                end: sqlite3_column_double(r, 2), text: text(r, 3),
                speakerID: sqlite3_column_type(r, 4) == SQLITE_NULL ? nil : text(r, 4))
            if sqlite3_column_type(r, 5) != SQLITE_NULL { segment.speakerName = text(r, 5) }
            item.segments.append(segment)
        }
        try run("SELECT markdown FROM Minutes WHERE meeting=?", args) { item.minutesMarkdown = text($0, 0) }
        for row in try rows("Annotation", where: "meeting=? ORDER BY position", [source.id.uuidString]) {
            let a = try row.decode(Annotation.self)
            if a.position < 0, let time = a.timestamp {
                item.marks.append(
                    MeetingMark(
                        id: a.recordName, time: time, label: a.content, analysis: a.aiContent ?? "",
                        createdAt: a.createdAt, updatedAt: a.updatedAt))
            } else {
                item.keyNoteBlocks.append(
                    KeyNoteBlock(
                        id: a.recordName, text: a.content, analysis: a.aiContent ?? "",
                        anchorTime: a.timestamp, createdAt: a.createdAt, updatedAt: a.updatedAt))
            }
        }
        item.marks.reverse()
        item.detailsLoaded = true
        return item
    }
}

extension LibraryDatabase {
    func savePrompts(_ prompts: [MinutesPrompt]) throws {
        try transaction {
            let existing = try rows("Prompt").map { try $0.decode(Prompt.self) }
            let ids = Set(prompts.map(\.id))
            for old in existing where !ids.contains(old.recordName) {
                try erase(RecordKey("Prompt", old.recordName))
            }
            for (i, p) in prompts.enumerated() {
                let old = existing.first { $0.recordName == p.id }
                if old?.name == p.name && old?.content == p.body && old?.position == Int64(i) { continue }
                try write(
                    RecordRow(
                        Prompt(
                            recordName: p.id, name: p.name, content: p.body, position: Int64(i),
                            createdAt: old?.createdAt ?? Date(), updatedAt: Date())))
            }
        }
    }
}
