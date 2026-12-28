#if os(iOS)
import ActivityKit
import Foundation

/// Only timing, a count and localized UI labels may appear on the Lock Screen.
nonisolated struct RecordingAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var markCount: Int
        var confirmation: String? = nil
    }

    let sessionID: String
    let markLabel: String
    let stopLabel: String
    let confirmLabel: String
    let cancelLabel: String
    let startedAt: Date
    let statusLabel: String
    let marksLabel: String
    let staleLabel: String
}
#endif
