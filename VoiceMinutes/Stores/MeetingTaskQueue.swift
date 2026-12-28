import Foundation
import Observation

/// Keeps submissions in order across suspension points on the main actor.
@MainActor
@Observable
final class MeetingTaskQueue {
    private(set) var ids: [UUID] = []
    @ObservationIgnored private var tail: Task<Void, Never>?

    @discardableResult
    func enqueue(id: UUID, operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tail
        ids.append(id)
        let task = Task {
            await previous?.value
            await operation()
            ids.removeFirst()
            if ids.isEmpty { tail = nil }
        }
        tail = task
        return task
    }
}
