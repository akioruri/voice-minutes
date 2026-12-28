import SwiftUI

/// General settings pane: interface language and iCloud sync.
struct GeneralSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(CloudSyncController.self) private var sync

    @AppStorage(CloudEntitlements.optimizeKey) private var optimize = false
    @AppStorage(CloudEntitlements.autoDownloadKey) private var autoDownload = false

    var body: some View {
        @Bindable var settings = settings

        Form {
            Section {
                DisclosureGroup {
                    Text(verbatim: InterfaceLanguage.current.text("privacy.body"))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Link("github.com/akioruri/voice-minutes/issues",
                         destination: URL(string: "https://github.com/akioruri/voice-minutes/issues")!)
                } label: {
                    Label(InterfaceLanguage.current.text("privacy.title"), systemImage: "hand.raised")
                }
            }

            Section {
                Picker(selection: $settings.interfaceLanguage) {
                    ForEach(InterfaceLanguage.allCases) { language in
                        Text(verbatim: language.displayName)
                            .tag(language)
                    }
                } label: {
                    Label(InterfaceLanguage.current.text("settings.interfaceLanguage"), systemImage: "globe")
                }
            } footer: {
                Text(InterfaceLanguage.current.text("settings.interfaceLanguageFooter"))
            }

            Section {
                Toggle(isOn: $settings.syncEnabled) {
                    Label(InterfaceLanguage.current.text("sync.enable"), systemImage: "icloud")
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 10) {
                        syncStatusRow
                            .fixedSize(horizontal: false, vertical: true)
                        if settings.syncEnabled {
                            Spacer(minLength: 0)
                            Button {
                                Task { await sync.refresh() }
                            } label: {
                                Label(InterfaceLanguage.current.text("sync.now"), systemImage: "arrow.clockwise")
                                    .labelStyle(.iconOnly)
                                    #if os(iOS)
                                    .frame(minWidth: 44, minHeight: 44)
                                    #endif
                            }
                            .buttonStyle(.borderless)
                            .help(InterfaceLanguage.current.text("sync.now"))
                            .disabled(sync.isRefreshing)
                        }
                    }
                    if settings.syncEnabled {
                        Text(InterfaceLanguage.current.format("sync.queue", sync.pendingMetadata, sync.pendingAudio, sync.failedCount))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if sync.store.hasInterruptedDrafts {
                        Label(InterfaceLanguage.current.text("sync.interruptedDraft"), systemImage: "exclamationmark.icloud")
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if !settings.syncEnabled, sync.libraryStatus != .complete {
                        Label(InterfaceLanguage.current.text("sync.offlineChanges"), systemImage: "icloud.slash")
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if settings.syncEnabled, sync.status == .noAccount, !sync.store.meetings.isEmpty {
                        Text(InterfaceLanguage.current.text("sync.accountOffline"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let lastSyncDate = sync.lastSyncDate {
                        Text(
                            InterfaceLanguage.current.format(
                                "sync.lastSync",
                                lastSyncDate.formatted(
                                    .dateTime.month().day().hour().minute()
                                )
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                if settings.syncEnabled, !sync.failures.isEmpty {
                    DisclosureGroup(InterfaceLanguage.current.text("sync.failures")) {
                        ForEach(sync.failures, id: \.self) { name in
                            Text(verbatim: name).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                }
                if let detail = sync.statusDetail {
                    DisclosureGroup(InterfaceLanguage.current.text("settings.diagnostics")) {
                        Text(verbatim: detail)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } footer: {
                Text(InterfaceLanguage.current.text("sync.footer"))
            }

            Section {
                Toggle(isOn: $settings.syncAudioEnabled) {
                    Label(InterfaceLanguage.current.text("sync.audio"), systemImage: "waveform")
                }

                if settings.syncEnabled, sync.pausedAudio > 0 {
                    Label(InterfaceLanguage.current.format("sync.pausedAudio", sync.pausedAudio),
                          systemImage: "icloud.slash")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Toggle(InterfaceLanguage.current.text("sync.autoDownload"), isOn: $autoDownload)
                    .onChange(of: autoDownload) { _, enabled in
                        if enabled {
                            optimize = false
                            Task { await sync.refresh() }
                        }
                    }

                Toggle(InterfaceLanguage.current.text("sync.optimize"), isOn: $optimize)
                    .disabled(autoDownload)
            } header: {
                Text(InterfaceLanguage.current.text("settings.recordingStorage"))
            }
            .disabled(!settings.syncEnabled)
        }
        .formStyle(.grouped)
        .navigationTitle(InterfaceLanguage.current.text("settings.generalTitle"))
    }

    private var syncStatusRow: some View {
        let language = InterfaceLanguage.current
        return Group {
            switch sync.displayStatus {
            case .disabled:
                Label(language.text("sync.status.disabled"), systemImage: "icloud.slash")
            case .unavailable:
                Label(
                    language.text("sync.status.unavailable"),
                    systemImage: "exclamationmark.icloud"
                )
            case .noAccount:
                Label(
                    language.text("sync.status.noAccount"),
                    systemImage: "person.crop.circle.badge.exclamationmark"
                )
            case .idle:
                let summary = sync.libraryStatus
                if summary == .complete {
                    Label(language.text(summary.rawValue), systemImage: "checkmark.icloud")
                        .foregroundStyle(.green)
                } else {
                    Label(language.text(summary.rawValue), systemImage: "icloud.slash")
                }
            case .syncing:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(language.text("sync.status.syncing"))
                }
            case .error(let message):
                Label(message, systemImage: "exclamationmark.icloud")
                    .foregroundStyle(.red)
            }
        }
        .font(.callout)
    }
}

#Preview {
    let store = MeetingStore(rootURL: URL.temporaryDirectory.appending(path: UUID().uuidString))
    let settings = AppSettings()
    GeneralSettingsView()
        .environment(settings)
        .environment(CloudSyncController(store: store, settings: settings))
        #if os(macOS)
        .frame(width: 600, height: 560)
        #endif
}
