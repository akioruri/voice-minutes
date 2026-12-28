import CloudKit
import CryptoKit
import Foundation

/// The same field whitelist drives SQLite, CloudKit and durable staged changes.
struct RecordKey: Hashable, Codable {
    let type: String
    let id: UUID
    init(_ type: String, _ id: UUID) {
        self.type = type
        self.id = id
    }
    init?(_ raw: String) {
        let parts = raw.split(separator: "/")
        guard parts.count == 3, let id = UUID(uuidString: String(parts[2])) else { return nil }
        self.init(String(parts[1]), id)
        guard Self.columns[type] != nil, raw == name else { return nil }
    }
    var zone: CKRecordZone.ID {
        type == "Recording" ? LibrarySyncMapping.audioZoneID : LibrarySyncMapping.recordZoneID
    }
    var name: String { "\(zone.zoneName)/\(type)/\(id.uuidString)" }
    var cloudID: CKRecord.ID { CKRecord.ID(recordName: id.uuidString, zoneID: zone) }
    var columns: [String] { Self.columns[type] ?? [] }
    static let order = ["Prompt", "Folder", "Meeting", "Speaker", "Sentence", "Annotation", "Minutes", "Recording"]
    static let columns = [
        "Prompt": ["name", "content", "position", "createdAt", "updatedAt"],
        "Folder": ["name", "prompt", "createdAt", "updatedAt", "deletedAt"],
        "Meeting": ["folder", "title", "duration", "createdAt", "updatedAt", "deletedAt"],
        "Recording": ["meetingID", "duration", "fileSize", "sha256", "asset", "createdAt"],
        "Speaker": ["meeting", "sourceLabel", "displayName"],
        "Sentence": ["meeting", "speaker", "position", "startTime", "endTime", "text"],
        "Annotation": ["meeting", "content", "aiContent", "timestamp", "position", "createdAt", "updatedAt"],
        "Minutes": ["meeting", "markdown", "createdAt", "updatedAt"],
    ]
    static let references = ["meeting": "Meeting", "folder": "Folder", "speaker": "Speaker", "prompt": "Prompt"]
    static let encrypted: Set<String> = [
        "name", "content", "title", "text", "markdown", "displayName", "sourceLabel", "aiContent",
    ]
    static let dates: Set<String> = ["createdAt", "updatedAt", "deletedAt"]
    static func minutesID(_ meeting: UUID) -> UUID {
        Generation(id: meeting).speakerID("minutes")
    }
}

struct RecordRow {
    let key: RecordKey
    var values: [String: Any]

    init(_ key: RecordKey, _ values: [String: Any]) throws {
        guard !key.columns.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        self.key = key
        self.values = values
    }

    init<R: LibraryRecord>(_ record: R) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard var fields = try JSONSerialization.jsonObject(with: encoder.encode(record)) as? [String: Any] else {
            throw CocoaError(.fileWriteUnknown)
        }
        fields.removeValue(forKey: "recordName")
        if let minutes = record as? Minutes, minutes.recordName != RecordKey.minutesID(minutes.meeting) {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        if let audio = record as? Recording {
            guard audio.asset.recordingID == record.recordName else { throw SyncError.audioConflict }
            fields["asset"] = record.recordName.uuidString
        }
        try self.init(RecordKey(String(describing: R.self), record.recordName), fields)
    }

    func data() throws -> Data {
        try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
    }

    func decode<R: LibraryRecord>(_ type: R.Type) throws -> R {
        guard key.type == String(describing: type) else { throw CocoaError(.fileReadCorruptFile) }
        var fields = values
        fields["recordName"] = key.id.uuidString
        if key.type == "Recording" { fields["asset"] = ["recordingID": key.id.uuidString] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(type, from: JSONSerialization.data(withJSONObject: fields))
    }

    init(cloud record: CKRecord) throws {
        let invalid = CocoaError(.fileReadCorruptFile)
        guard let id = UUID(uuidString: record.recordID.recordName) else { throw invalid }
        let key = RecordKey(record.recordType, id)
        guard key.cloudID == record.recordID else { throw invalid }
        var fields = [String: Any]()
        for field in key.columns {
            if field == "asset" {
                fields[field] = id.uuidString
                continue
            }
            if RecordKey.encrypted.contains(field) {
                fields[field] = record.encryptedValues[field] as? String
            } else if let value = record[field] {
                if RecordKey.references[field] != nil {
                    guard let ref = value as? CKRecord.Reference, ref.recordID.zoneID == key.zone,
                        UUID(uuidString: ref.recordID.recordName)?.uuidString == ref.recordID.recordName
                    else { throw invalid }
                    fields[field] = ref.recordID.recordName
                } else if RecordKey.dates.contains(field) {
                    guard let date = value as? Date else { throw invalid }
                    fields[field] = date.timeIntervalSince1970
                } else {
                    fields[field] = value
                }
            }
        }
        try self.init(key, fields)
        switch key.type {
        case "Prompt": _ = try decode(Prompt.self)
        case "Folder": _ = try decode(Folder.self)
        case "Meeting": _ = try decode(Meeting.self)
        case "Minutes":
            guard try RecordKey.minutesID(decode(Minutes.self).meeting) == id else { throw invalid }
        case "Speaker": _ = try decode(Speaker.self)
        case "Sentence": _ = try decode(Sentence.self)
        case "Annotation": _ = try decode(Annotation.self)
        case "Recording":
            let row = try decode(Recording.self)
            guard LibrarySyncMapping.validDigest(row.sha256), row.fileSize > 0 else { throw invalid }
        default: throw invalid
        }
    }

    func cloud(base: CKRecord?, file: URL? = nil) throws -> CKRecord {
        let record = base ?? CKRecord(recordType: key.type, recordID: key.cloudID)
        guard record.recordID == key.cloudID, record.recordType == key.type else { throw SyncError.accountMismatch }
        for field in key.columns {
            let value = values[field]
            if RecordKey.encrypted.contains(field) {
                record.encryptedValues[field] = value as? String
            } else if field == "asset" {
                guard let file else { throw SyncError.audioNotSynced }
                record[field] = CKAsset(fileURL: file)
            } else if let target = RecordKey.references[field] {
                let id = (value as? String).flatMap(UUID.init(uuidString:))
                record[field] = id.map { CKRecord.Reference(recordID: RecordKey(target, $0).cloudID, action: .none) }
            } else if RecordKey.dates.contains(field) {
                record[field] = (value as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            } else if let number = value as? NSNumber {
                if ["position", "fileSize"].contains(field) {
                    record[field] = number.int64Value
                } else {
                    record[field] = number.doubleValue
                }
            } else {
                record[field] = value as? String
            }
        }
        return record
    }
}

enum LibrarySyncMapping {
    static let containerIdentifier = "iCloud.com.akioruri.voiceminutes.library"
    static let recordZoneID = CKRecordZone.ID(zoneName: "VoiceMinutesLibrary")
    static let audioZoneID = CKRecordZone.ID(zoneName: "VoiceMinutesAudio")
    static let audioRecordType = "Recording"
    static func audioRecordID(_ id: UUID) -> CKRecord.ID { RecordKey("Recording", id).cloudID }
    static func validDigest(_ hash: String) -> Bool {
        hash.utf8.count == 64 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    static func isUploadable(_ status: MeetingStatus) -> Bool { status != .pending && status != .processing }
}
