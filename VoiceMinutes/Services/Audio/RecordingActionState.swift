import Foundation

/// Only a fresh confirmation from the current prompt may stop a recording.
struct RecordingActionState {
    enum Effect: Equatable { case ignore, refresh, mark, stop }
    private(set) var confirmation: String?
    private var expires = Date.distantPast
    private var lastMark = Date.distantPast

    mutating func receive(_ action: String, now: Date = .now) -> Effect {
        if let confirmation {
            if now >= expires || action == "cancel" {
                self.confirmation = nil
                return .refresh
            }
            guard action == confirmation else { return .ignore }
            self.confirmation = nil
            return .stop
        }
        switch action {
        case "mark":
            guard now.timeIntervalSince(lastMark) >= 0.5 else { return .ignore }
            lastMark = now
            return .mark
        case "stop":
            confirmation = UUID().uuidString
            expires = now.addingTimeInterval(8)
            return .refresh
        default:
            return .ignore
        }
    }
}
