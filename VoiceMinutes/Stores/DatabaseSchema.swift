import Foundation
import SQLite3

extension LibraryDatabase {
    func prepareSchema() throws {
        var version = 0
        try run("PRAGMA user_version") { version = Int(sqlite3_column_int($0, 0)) }
        if version == 0 {
            guard sqlite3_exec(handle, Self.ddl, nil, nil, nil) == SQLITE_OK else {
                throw DatabaseError(code: sqlite3_errcode(handle))
            }
            try run("PRAGMA user_version = 3")
        } else if version != Self.schemaVersion { throw DatabaseError(code: SQLITE_SCHEMA) }
    }

    private static let ddl = """
    CREATE TABLE Prompt (
        recordName TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        content TEXT NOT NULL,
        position INTEGER NOT NULL,
        createdAt REAL NOT NULL,
        updatedAt REAL NOT NULL
    ) STRICT;

    CREATE TABLE Folder (
        recordName TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        prompt TEXT,
        createdAt REAL NOT NULL,
        updatedAt REAL NOT NULL,
        deletedAt REAL,
        FOREIGN KEY(prompt) REFERENCES Prompt(recordName) ON DELETE SET NULL
    ) STRICT;

    CREATE TABLE Meeting (
        recordName TEXT PRIMARY KEY,
        folder TEXT,
        title TEXT NOT NULL,
        duration REAL NOT NULL,
        createdAt REAL NOT NULL,
        updatedAt REAL NOT NULL,
        deletedAt REAL,
        FOREIGN KEY(folder) REFERENCES Folder(recordName) ON DELETE SET NULL, CHECK(duration>=0)
    ) STRICT;

    CREATE TABLE Recording (
        recordName TEXT PRIMARY KEY,
        meetingID TEXT NOT NULL,
        duration REAL NOT NULL,
        fileSize INTEGER NOT NULL,
        sha256 TEXT NOT NULL,
        asset TEXT NOT NULL,
        createdAt REAL NOT NULL,
        FOREIGN KEY(meetingID) REFERENCES Meeting(recordName) ON DELETE CASCADE, CHECK(duration>=0 AND fileSize>=0)
    ) STRICT;

    CREATE TABLE audioFiles (
        recordingID TEXT PRIMARY KEY,
        downloaded INTEGER NOT NULL,
        pinned INTEGER NOT NULL,
        lastAccess REAL NOT NULL,
        FOREIGN KEY(recordingID) REFERENCES Recording(recordName) ON DELETE CASCADE, CHECK(downloaded IN (0,1) AND pinned IN (0,1))
    ) STRICT;

    CREATE TABLE Minutes (
        recordName TEXT PRIMARY KEY,
        meeting TEXT NOT NULL,
        markdown TEXT NOT NULL,
        createdAt REAL NOT NULL,
        updatedAt REAL NOT NULL,
        FOREIGN KEY(meeting) REFERENCES Meeting(recordName) ON DELETE CASCADE, UNIQUE(meeting)
    ) STRICT;

    CREATE TABLE Annotation (
        recordName TEXT PRIMARY KEY,
        meeting TEXT NOT NULL,
        content TEXT NOT NULL,
        aiContent TEXT,
        timestamp REAL,
        position INTEGER NOT NULL,
        createdAt REAL NOT NULL,
        updatedAt REAL NOT NULL,
        FOREIGN KEY(meeting) REFERENCES Meeting(recordName) ON DELETE CASCADE, UNIQUE(meeting,position), CHECK(timestamp IS NULL OR timestamp>=0)
    ) STRICT;

    CREATE TABLE Speaker (
        recordName TEXT PRIMARY KEY,
        meeting TEXT NOT NULL,
        sourceLabel TEXT NOT NULL,
        displayName TEXT,
        FOREIGN KEY(meeting) REFERENCES Meeting(recordName) ON DELETE CASCADE, UNIQUE(meeting,sourceLabel), UNIQUE(meeting,recordName)
    ) STRICT;

    CREATE TABLE Sentence (
        recordName TEXT PRIMARY KEY,
        meeting TEXT NOT NULL,
        speaker TEXT,
        position INTEGER NOT NULL,
        startTime REAL NOT NULL,
        endTime REAL NOT NULL,
        text TEXT NOT NULL,
        FOREIGN KEY(meeting) REFERENCES Meeting(recordName) ON DELETE CASCADE, UNIQUE(meeting,position), CHECK(startTime>=0 AND endTime>startTime), FOREIGN KEY(meeting,speaker) REFERENCES Speaker(meeting,recordName)
    ) STRICT;

    CREATE TABLE processingJobs (
        meetingID TEXT PRIMARY KEY,
        status TEXT NOT NULL,
        stage TEXT NOT NULL,
        error TEXT,
        FOREIGN KEY(meetingID) REFERENCES Meeting(recordName) ON DELETE CASCADE, CHECK(status IN ('pending','processing','completed','failed')), CHECK(stage IN ('transcription','minutes'))
    ) STRICT;

    CREATE TABLE searchDocuments (
        rowID INTEGER PRIMARY KEY,
        meetingID TEXT NOT NULL,
        source TEXT NOT NULL,
        body TEXT NOT NULL,
        FOREIGN KEY(meetingID) REFERENCES Meeting(recordName) ON DELETE CASCADE, UNIQUE(meetingID,source)
    ) STRICT;

    CREATE TABLE syncOwner (
        singleton INTEGER PRIMARY KEY,
        accountHash TEXT NOT NULL,
        CHECK(singleton=1)
    ) STRICT;

    CREATE TABLE syncState (
        key TEXT PRIMARY KEY,
        value BLOB NOT NULL
    ) STRICT;

    CREATE TABLE syncInbox (
        recordKey TEXT PRIMARY KEY,
        payload BLOB NOT NULL,
        receivedAt REAL NOT NULL
    ) STRICT;

    CREATE TABLE syncRecords (
        recordKey TEXT PRIMARY KEY,
        fields BLOB NOT NULL,
        snapshot BLOB,
        digest TEXT
    ) STRICT;

    CREATE TABLE syncOutbox (
        recordKey TEXT PRIMARY KEY,
        revision TEXT NOT NULL,
        removing INTEGER NOT NULL,
        queuedAt REAL NOT NULL,
        CHECK(removing IN (0,1))
    ) STRICT;

    CREATE TABLE syncFailures (
        recordKey TEXT PRIMARY KEY,
        message TEXT,
        attempts INTEGER NOT NULL,
        lastAttempt REAL NOT NULL
    ) STRICT;

    CREATE TABLE tombstones (
        recordKey TEXT PRIMARY KEY,
        deletedAt REAL NOT NULL
    ) STRICT;

    CREATE INDEX folderPrompt ON Folder(prompt);
    CREATE INDEX meetingsByFolder ON Meeting(folder,deletedAt,createdAt);
    CREATE INDEX recordingOwner ON Recording(meetingID,createdAt);
    CREATE INDEX sentenceSpeaker ON Sentence(meeting,speaker);
    CREATE INDEX queueOrder ON syncOutbox(queuedAt);
    CREATE TRIGGER detachSpeaker BEFORE DELETE ON Speaker BEGIN
        UPDATE Sentence SET speaker=NULL WHERE meeting=old.meeting AND speaker=old.recordName;
    END;
    CREATE VIRTUAL TABLE contentSearch USING fts5(body, content='searchDocuments', content_rowid='rowID', tokenize='trigram');
    CREATE TRIGGER searchInsert AFTER INSERT ON searchDocuments BEGIN
        INSERT INTO contentSearch(rowid,body) VALUES(new.rowID,new.body);
    END;
    CREATE TRIGGER searchDelete AFTER DELETE ON searchDocuments BEGIN
        INSERT INTO contentSearch(contentSearch,rowid,body) VALUES('delete',old.rowID,old.body);
    END;
    CREATE TRIGGER searchUpdate AFTER UPDATE OF body,rowID ON searchDocuments BEGIN
        INSERT INTO contentSearch(contentSearch,rowid,body) VALUES('delete',old.rowID,old.body);
        INSERT INTO contentSearch(rowid,body) VALUES(new.rowID,new.body);
    END;
    """
}
