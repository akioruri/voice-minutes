#if os(iOS)
import AppIntents

/// LiveActivityIntent runs in the recording app, even when the button is in WidgetKit.
struct RecordingAction: LiveActivityIntent {
    static var title: LocalizedStringResource { "Recording controls" }
    static var isDiscoverable: Bool { false }

    @Parameter(title: "Session") var sessionID: String
    @Parameter(title: "Action") var action: String

    init() {}

    init(sessionID: String, action: String) {
        self.sessionID = sessionID
        self.action = action
    }

    @MainActor static var handlers: [String: @MainActor (String) async -> Void] = [:]

    @MainActor
    func perform() async throws -> some IntentResult {
        await Self.handlers[sessionID]?(action)
        return .result()
    }
}
#endif
