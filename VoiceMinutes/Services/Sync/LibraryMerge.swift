import CryptoKit
import Foundation

enum LibraryMerge {
    static func conflictCopy(_ copy: AnnotationDraft) -> KeyNoteBlock {
        let hash = SHA256.hash(data: Data(("conflict:" + copy.id.uuidString + ":" + copy.text).utf8))
        let id = hash.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        return KeyNoteBlock(id: id, text: copy.text, anchorTime: copy.anchorTime,
                            createdAt: copy.createdAt, updatedAt: copy.updatedAt)
    }
}
