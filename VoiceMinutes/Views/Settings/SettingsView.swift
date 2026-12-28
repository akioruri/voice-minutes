import SwiftUI

/// Settings entry point. macOS lists the minutes prompts directly in the
/// sidebar; iOS uses a drill-in list with the same panes. Top-level
/// categories are General, Models, and Analysis.
struct SettingsView: View {
    var body: some View {
        #if os(macOS)
        MacSettingsLayout()
        #else
        IOSSettingsMenu()
        #endif
    }
}

/// The fixed top-level categories (prompts expands into a list of individual
/// prompts rather than a single pane).
enum SettingsCategory: String, CaseIterable, Identifiable, Hashable {
    case general
    case models
    case analysis
    case prompts

    var id: Self { self }

    var title: String {
        let language = InterfaceLanguage.current
        switch self {
        case .general:
            return language.text("settings.generalTitle")
        case .models:
            return language.text("settings.modelsTitle")
        case .analysis:
            return language.text("settings.analysisTitle")
        case .prompts:
            return language.text("settings.promptsTitle")
        }
    }

    var symbol: String {
        switch self {
        case .general:
            return "gearshape"
        case .models:
            return "cpu"
        case .analysis:
            return "sparkles"
        case .prompts:
            return "text.quote"
        }
    }
}

// MARK: - macOS sidebar layout

#if os(macOS)
/// Sidebar selection: a fixed category or a specific prompt.
private enum SettingsSelection: Hashable {
    case general
    case models
    case analysis
    case prompt(UUID)
}

private struct MacSettingsLayout: View {
    @Environment(AppSettings.self) private var settings
    @State private var selection: SettingsSelection? = .general

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section {
                    sidebarCategory(.general)
                    sidebarCategory(.models)
                    sidebarCategory(.analysis)
                }

                Section {
                    ForEach(settings.minutesPrompts) { prompt in
                        HStack {
                            Label(prompt.name, systemImage: "text.quote")
                            Spacer()
                            if settings.defaultMinutesPromptID == prompt.id {
                                Image(systemName: "star.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .accessibilityLabel(InterfaceLanguage.current.text("settings.globalDefaultPrompt"))
                            }
                        }
                        .tag(SettingsSelection.prompt(prompt.id))
                        .contextMenu {
                            Button(role: .destructive) {
                                deletePrompt(prompt.id)
                            } label: {
                                Label(InterfaceLanguage.current.text("common.delete"), systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    Text(InterfaceLanguage.current.text("settings.promptsTitle"))
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 170, ideal: 200, max: 280)
            .toolbar(removing: .sidebarToggle)
            .safeAreaBar(edge: .bottom) {
                AddPromptButton { id in selection = .prompt(id) }
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    .padding(.vertical, 12)
            }
        } detail: {
            switch selection ?? .general {
            case .general:
                GeneralSettingsView()
            case .models:
                ModelsSettingsView()
            case .analysis:
                AnalysisPromptsView()
            case .prompt(let id):
                PromptEditorView(promptID: id).id(id)
            }
        }
        .frame(minWidth: 820, minHeight: 560)
        .onChange(of: settings.openModelsRequested, initial: true) { _, requested in
            if requested {
                selection = .models
                settings.openModelsRequested = false
            }
        }
    }

    private func sidebarCategory(_ category: SettingsCategory) -> some View {
        Label(category.title, systemImage: category.symbol)
            .tag(selection(for: category))
    }

    private func selection(for category: SettingsCategory) -> SettingsSelection {
        switch category {
        case .general:
            return .general
        case .models:
            return .models
        case .analysis:
            return .analysis
        case .prompts:
            return .analysis
        }
    }

    private func deletePrompt(_ id: UUID) {
        settings.deleteMinutesPrompt(id)
        if selection == .prompt(id) {
            selection = .general
        }
    }
}
#endif

// MARK: - iOS drill-in list

#if os(iOS)
/// Unified navigation routes for the iOS settings stack.
private enum SettingsRoute: Hashable {
    case general
    case models
    case analysis
    case prompts
    case promptEditor(UUID)
}

private struct IOSSettingsMenu: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettings.self) private var settings

    private func summary(for category: SettingsCategory) -> String {
        let language = InterfaceLanguage.current
        switch category {
        case .general:
            return settings.interfaceLanguage.displayName + " · " + language.text(
                settings.syncEnabled ? "sync.title" : "sync.status.disabled"
            )
        case .models:
            let source = settings.useLocalTranscription ? language.text("settings.local") : settings.transcriptionProvider.displayName
            return source + " → " + settings.summaryProvider.displayName
        case .analysis:
            return language.text("settings.keyPointPromptSection") + " · " + language.text("settings.markPromptSection")
        case .prompts:
            return settings.minutesPrompts.first { $0.id == settings.defaultMinutesPromptID }?.name
                ?? language.text("settings.builtinDefault")
        }
    }

    @State private var path: [SettingsRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                Section {
                    ForEach(SettingsCategory.allCases) { category in
                        NavigationLink(value: route(for: category)) {
                            Label {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(category.title)
                                    Text(summary(for: category))
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: category.symbol)
                                    .foregroundStyle(.tint)
                            }
                            .padding(.vertical, 5)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(InterfaceLanguage.current.text("settings.action"))
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: settings.openModelsRequested, initial: true) { _, requested in
                if requested {
                    path = [.models]
                    settings.openModelsRequested = false
                }
            }
            .navigationDestination(for: SettingsRoute.self) { route in
                destination(for: route)
                    .navigationBarTitleDisplayMode(.inline)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(InterfaceLanguage.current.text("common.done"), systemImage: "checkmark") {
                        dismiss()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func destination(for route: SettingsRoute) -> some View {
        switch route {
        case .general:
            GeneralSettingsView()
        case .models:
            ModelsSettingsView()
        case .analysis:
            AnalysisPromptsView()
        case .prompts:
            PromptsListView(path: $path)
        case .promptEditor(let id):
            PromptEditorView(promptID: id).id(id)
        }
    }

    private func route(for category: SettingsCategory) -> SettingsRoute {
        switch category {
        case .general:
            return .general
        case .models:
            return .models
        case .analysis:
            return .analysis
        case .prompts:
            return .prompts
        }
    }
}

/// The toolbar keeps creation available even in a long prompt library.
private struct PromptsListView: View {
    @Binding var path: [SettingsRoute]
    @Environment(AppSettings.self) private var settings

    var body: some View {
        List {
            Section {
                ForEach(settings.minutesPrompts) { prompt in
                    NavigationLink(value: SettingsRoute.promptEditor(prompt.id)) {
                        HStack {
                            Label(prompt.name, systemImage: "text.quote")
                            Spacer()
                            if settings.defaultMinutesPromptID == prompt.id {
                                Image(systemName: "star.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .accessibilityLabel(InterfaceLanguage.current.text("settings.globalDefaultPrompt"))
                            }
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            settings.deleteMinutesPrompt(prompt.id)
                        } label: {
                            Label(InterfaceLanguage.current.text("common.delete"), systemImage: "trash")
                        }
                    }
                }
            }
        }
        .navigationTitle(InterfaceLanguage.current.text("settings.promptsTitle"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                AddPromptButton { id in path.append(.promptEditor(id)) }
            }
        }
    }
}
#endif

private struct AddPromptButton: View {
    @Environment(AppSettings.self) private var settings
    let onCreate: (UUID) -> Void

    var body: some View {
        Button {
            let id = settings.addMinutesPrompt(
                name: InterfaceLanguage.current.text("settings.untitledPrompt"),
                body: AppSettings.defaultPrompt
            )
            onCreate(id)
        } label: {
            Label(InterfaceLanguage.current.text("settings.addPrompt"), systemImage: "plus")
        }
    }
}

#Preview {
    let store = MeetingStore(rootURL: URL.temporaryDirectory.appending(path: UUID().uuidString))
    let settings = AppSettings()
    SettingsView()
        .environment(settings)
        .environment(CloudSyncController(store: store, settings: settings))
}

#Preview("Model preferences") {
    NavigationStack {
        ModelsSettingsView()
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
    }
    .environment(AppSettings())
    #if os(macOS)
    .frame(width: 600, height: 560)
    #endif
}
