import Foundation
import SQLite3

/// Preferences are launch hints. The owner in SQLite and the account directory
/// constrain which verified iCloud user may ever publish a library.
struct LibraryAccounts {
    let base: URL
    let defaults: UserDefaults

    init(current: URL, defaults: UserDefaults = .standard) {
        let parent = current.deletingLastPathComponent()
        base = parent.lastPathComponent == "Accounts" ? parent.deletingLastPathComponent() : current
        self.defaults = defaults
    }

    /// Only an explicitly signed Production build uses the top-level library.
    static func root(in support: URL, environment: String, account: String?) -> URL {
        let app = support.appendingPathComponent("VoiceMinutes", isDirectory: true)
        let base: URL
        switch environment {
        case "Production": base = app
        case "Development": base = app.appendingPathComponent("Development", isDirectory: true)
        default: base = app.appendingPathComponent("Local", isDirectory: true)
        }
        return LibraryAccounts(current: base).root(account)
    }

    func root(_ account: String?) -> URL {
        guard let account, LibrarySyncMapping.validDigest(account) else { return base }
        return base.appendingPathComponent("Accounts/" + account, isDirectory: true)
    }

    /// Never rebind B's directory to A after an incomplete restore. Conversely,
    /// an existing secondary must still be found if preferences and the base vanished.
    func destination(for identity: String, from database: LibraryDatabase) throws -> URL {
        guard LibrarySyncMapping.validDigest(identity) else { throw SyncError.accountMismatch }
        let current = database.url.deletingLastPathComponent()
        let named = root(identity)
        let binding = try database.accountOwner()
        if current.path == named.path, binding == identity { return named }
        let primary: String?
        if current.path == base.path {
            primary = binding
        } else {
            primary = try Self.readOwner(at: base)
        }
        if let primary {
            defaults.set(primary, forKey: CloudEntitlements.primaryAccountKey)
            return primary == identity ? base : named
        }
        if FileManager.default.fileExists(atPath: named.appendingPathComponent("recordings.sqlite").path) {
            return named
        }
        let reserved = defaults.string(forKey: CloudEntitlements.primaryAccountKey)
        return reserved != nil && reserved != identity ? named : base
    }

    func bind(_ identity: String, to database: LibraryDatabase) throws {
        let current = database.url.deletingLastPathComponent()
        guard try destination(for: identity, from: database).path == current.path else {
            throw SyncError.accountMismatch
        }
        try database.bindAccount(identity)
        let primary = current.path == base.path
        if primary { defaults.set(identity, forKey: CloudEntitlements.primaryAccountKey) }
        defaults.set(primary ? nil : identity, forKey: CloudEntitlements.activeAccountKey)
    }

    /// Inspect an inactive library without opening a second writer or recovering
    /// unfinished recordings. An unreadable database is never treated as unbound.
    private static func readOwner(at root: URL) throws -> String? {
        let path = root.appendingPathComponent("recordings.sqlite").path
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var connection: OpaquePointer?
        let opened = sqlite3_open_v2(path, &connection, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(connection) }
        guard opened == SQLITE_OK else { throw LibraryDatabase.DatabaseError(code: opened) }
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(connection, "SELECT accountHash FROM syncOwner", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard prepared == SQLITE_OK else { throw LibraryDatabase.DatabaseError(code: prepared) }
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else {
            throw LibraryDatabase.DatabaseError(code: result)
        }
        return String(cString: value)
    }
}
