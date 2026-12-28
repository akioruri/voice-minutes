import Foundation
import SQLite3
import SwiftUI

extension LibraryDatabase {
    func index(_ id: UUID, source: String, body: String) throws {
        if body.isEmpty {
            try run("DELETE FROM searchDocuments WHERE meetingID=? AND source=?", [id.uuidString, source])
        } else {
            try run("""
                INSERT INTO searchDocuments(meetingID,source,body) VALUES(?,?,?)
                ON CONFLICT(meetingID,source) DO UPDATE SET body=excluded.body WHERE body<>excluded.body
                """, [id.uuidString, source, body])
        }
    }

    func indexTranscript(_ meeting: MeetingRecord, previous: [TranscriptSegment]) throws {
        // Keep sentence text separate from speaker names so a rename doesn't re-index the timeline.
        let size = 200
        for offset in stride(from: 0, to: max(previous.count, meeting.segments.count), by: size) {
            let body = meeting.segments.dropFirst(offset).prefix(size).map(\.text).joined(separator: "\n")
            try index(meeting.id, source: "text-\(offset)", body: body)
        }
        let speakers = Set(meeting.segments.compactMap(\.displaySpeaker)).sorted().joined(separator: "\n")
        try index(meeting.id, source: "speakers", body: speakers)
    }


    /// A separate read-only WAL connection allows typing and recording while scanning short queries.
    nonisolated static func page(_ query: String, at url: URL, selection: LibrarySelection,
                                 limit: Int, offset: Int) throws -> [UUID] {
        var connection: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(connection) }
        guard code == SQLITE_OK, let connection else { throw DatabaseError(code: code) }
        sqlite3_busy_timeout(connection, 2000)
        let short = query.count < 3
        let pattern = short ? "instr(lower(body),lower(?)) > 0"
            : "rowID IN (SELECT rowid FROM contentSearch WHERE body MATCH ?)"
        let term = short ? query : "\"" + query.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        let scope: String
        var bindings = [String]()
        switch selection {
        case .all:
            scope = "deletedAt IS NULL"
        case .recentlyDeleted:
            scope = "deletedAt IS NOT NULL"
        case .folder(let id):
            scope = "folder=? AND deletedAt IS NULL"
            bindings.append(id.uuidString)
        case .unfiled:
            scope = "folder IS NULL AND deletedAt IS NULL"
        }
        let sort = selection == .recentlyDeleted ? "deletedAt DESC" : "createdAt DESC"
        var sql = "SELECT m.recordName FROM Meeting m WHERE " + scope
        if !query.isEmpty {
            sql += " AND m.recordName IN (SELECT meetingID FROM searchDocuments WHERE " + pattern + ")"
            bindings.append(term)
        }
        sql += " ORDER BY \(sort), m.rowid LIMIT \(limit) OFFSET \(offset)"
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(connection, sql, -1, &statement, nil)
        guard prepared == SQLITE_OK, let statement else { throw DatabaseError(code: prepared) }
        defer { sqlite3_finalize(statement) }
        for (index, value) in bindings.enumerated() {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            let bound = sqlite3_bind_text(statement, Int32(index + 1), value, Int32(value.utf8.count), transient)
            guard bound == SQLITE_OK else { throw DatabaseError(code: bound) }
        }
        var ids = [UUID]()
        while true {
            try Task.checkCancellation()
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return ids }
            guard step == SQLITE_ROW, let bytes = sqlite3_column_text(statement, 0),
                  let id = UUID(uuidString: String(cString: bytes)) else { throw DatabaseError(code: step) }
            ids.append(id)
        }
    }


}

struct MeetingSearch: DynamicProperty {
    @Environment(MeetingStore.self) private var store
    @State private var ids = [UUID]()
    @State private var completed: Request?
    @State private var failed: Request?
    @State private var more = false
    private let pageSize = 80

    struct Request: Hashable, Sendable {
        let text: String
        let revision: Int
        let selection: LibrarySelection?
    }

    func isLoading(_ query: String, in selection: LibrarySelection?) -> Bool {
        guard selection != nil, store.database != nil, !query.isEmpty || store.meetings.count > pageSize else {
            return false
        }
        let current = request(query, selection)
        return completed != current && failed != current
    }

    func rows(_ query: String, in selection: LibrarySelection?) -> [MeetingRecord] {
        guard !query.isEmpty || store.meetings.count > pageSize else { return store.meetings(for: selection) }
        guard completed?.text == query, completed?.selection == selection else { return [] }
        return ids.compactMap { store.database?.meetings[$0] }
    }

    func request(_ query: String, _ selection: LibrarySelection?) -> Request {
        Request(text: query, revision: store.searchRevision, selection: selection)
    }

    func advance(after id: UUID) async {
        guard more, id == ids.last, let completed, completed.revision == store.searchRevision else { return }
        await update(completed, offset: ids.count)
    }

    func update(_ request: Request, offset: Int = 0) async {
        guard let url = store.database?.url, let selection = request.selection,
              !request.text.isEmpty || store.meetings.count > pageSize else { return }
        do {
            if offset == 0 && !request.text.isEmpty { try await Task.sleep(for: .milliseconds(120)) }
            let count = offset == 0 && completed?.text == request.text && completed?.selection == selection
                ? max(pageSize, ids.count) : pageSize
            let result = try await Self.lookup(request.text, at: url, selection: selection, limit: count + 1, offset: offset)
            try Task.checkCancellation()
            guard request.revision == store.searchRevision, offset == 0 || (completed == request && ids.count == offset) else { return }
            ids = (offset == 0 ? [] : ids) + result.prefix(count)
            failed = nil
            completed = request
            more = result.count > count
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            failed = request
            store.lastError = error.localizedDescription
        }
    }

    @concurrent private static func lookup(_ query: String, at url: URL, selection: LibrarySelection,
                                           limit: Int, offset: Int) async throws -> [UUID] {
        try LibraryDatabase.page(query, at: url, selection: selection, limit: limit, offset: offset)
    }
}
