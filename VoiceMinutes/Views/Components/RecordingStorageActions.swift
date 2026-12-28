import CloudKit
import SwiftUI

/// The list and the detail menu offer the same offline preparation actions.
struct RecordingStorageActions: View {
    @Environment(CloudSyncController.self) private var sync
    @Environment(MeetingStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @AppStorage(CloudEntitlements.autoDownloadKey) private var autoDownload = false
    let meeting: MeetingRecord

    var body: some View {
        let language = InterfaceLanguage.current
        if settings.syncEnabled, meeting.duration > 0, !meeting.isDeleted {
            if sync.downloadingMeetingIDs.contains(meeting.id) {
                Label(language.text("audio.downloadingSource"), systemImage: "arrow.down.circle")
            } else if !store.hasLocalAudio(for: meeting) {
                Button {
                    Task { await sync.setOfflineCopy(true, for: meeting) }
                } label: {
                    Label(language.text("sync.downloadAndKeep"), systemImage: "icloud.and.arrow.down")
                }
            } else if (try? store.database?.state(RecordKey("Recording",meeting.id).name).digest) != nil {
                let pinned = (try? store.database?.pinned(meeting.id)) == true
                Button {
                    Task { await sync.setOfflineCopy(!pinned, for: meeting) }
                } label: {
                    Label(language.text(pinned ? "sync.unpin" : "sync.pin"), systemImage: pinned ? "pin.slash" : "pin")
                }
                Button {
                    Task { await sync.removeDownload(meeting) }
                } label: {
                    Label(language.text("sync.removeDownload"), systemImage: "minus.circle")
                }
                .disabled(pinned || store.isBusy || autoDownload || sync.engine == nil)
            }
        }
    }
}
