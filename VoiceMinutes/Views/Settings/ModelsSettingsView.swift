import SwiftUI

struct ModelsSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @AppStorage(RecordingTranscript.preference) private var livePreview = false
    @State private var supportedLocales: [Locale] = []
    @Environment(\.scenePhase) private var scenePhase
    @State private var checkedLocale: String?
    @State private var expandedModel: ModelField?
    @State private var preparing = false
    @State private var modelResult: Result<Void, Error>?
    private var language: InterfaceLanguage { .current }

    var body: some View {
        ScrollViewReader { proxy in
            settingsForm {
                if let expandedModel { proxy.scrollTo(expandedModel) }
            }
        }
    }

    private func settingsForm(revealDropdown: @escaping () -> Void) -> some View {
        @Bindable var settings = settings
        return Form {
            Section {
                Picker(language.text("settings.mode"), selection: $settings.useLocalTranscription) {
                    Text(language.text("settings.local")).tag(true)
                    Text(language.text("settings.cloud")).tag(false)
                }
                #if os(iOS)
                .pickerStyle(.automatic)
                #else
                .pickerStyle(.segmented)
                #endif

                if settings.useLocalTranscription {
                    localLanguageRow
                    if !preparing, checkedLocale == localeID, case .failure(let error) = modelResult {
                        Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                } else {
                    ProviderFields(provider: $settings.transcriptionProvider,
                                   url: $settings.transcriptionBaseURL, model: $settings.transcriptionModel,
                                   key: $settings.transcriptionAPIKey, title: language.text("settings.transcriptionModel"),
                                   expandedModel: $expandedModel, revealDropdown: revealDropdown)
                }
                if !settings.useLocalTranscription && settings.transcriptionProvider == .openAI {
                    Toggle(language.text("settings.liveTranscript"), isOn: $livePreview)
                }
                if canLabelSpeakers {
                    Toggle(language.text("settings.distinguishSpeakers"), isOn: $settings.distinguishSpeakers)
                }
            } header: {
                ModelSectionHeader(title: language.text("settings.voiceRecognition"), notes: recognitionNotes)
            } footer: {
                if !settings.useLocalTranscription && settings.transcriptionProvider == .openAI && livePreview {
                    Text(language.text("settings.liveTranscriptHint"))
                }
            }

            Section {
                ProviderFields(provider: $settings.summaryProvider,
                               url: $settings.summaryBaseURL, model: $settings.summaryModel,
                               key: $settings.summaryAPIKey, title: language.text("settings.summaryModel"),
                               expandedModel: $expandedModel, revealDropdown: revealDropdown,
                               effort: $settings.summaryEffort,
                               sharedConnection: !settings.useLocalTranscription &&
                                   settings.summaryProvider == settings.transcriptionProvider)
                if let error = settings.lastPersistenceError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            } header: {
                ModelSectionHeader(title: language.text("settings.meetingMinutes"), notes: summaryNotes)
            }

            Section {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(settings.useLocalTranscription ? language.text("consent.local") : settings.audioDestination.disclosure)
                        Text(settings.textDestination.disclosure)
                        Text(settings.promptDestination.disclosure)
                        Text(language.text("consent.remember")).foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    Button(language.text("consent.reset")) { settings.cloudPermissions.reset() }
                        .disabled(settings.cloudPermissions.approved.isEmpty)
                } label: {
                    Label(language.text("consent.settings"), systemImage: "hand.raised")
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: settings.useLocalTranscription) { expandedModel = nil }
        .navigationTitle(language.text("settings.modelsTitle"))
    }

    private var canLabelSpeakers: Bool {
        !settings.useLocalTranscription &&
            settings.transcriptionProvider.supportsSpeakers(model: settings.transcriptionModel)
    }

    private var usesEstimatedTimes: Bool {
        let provider = settings.transcriptionProvider
        guard provider == .openAI || provider == .openAICompatible else { return false }
        let model = settings.transcriptionModel.lowercased()
        return model.contains("transcribe") && !(canLabelSpeakers && settings.distinguishSpeakers)
    }

    private var recognitionNotes: [String] {
        if settings.useLocalTranscription {
            return ["settings.localRecognitionDescription", "settings.speakerLocal"]
        }
        var notes = [String]()
        if settings.transcriptionProvider == .miniMax {
            notes += ["settings.miniMaxDescription", "settings.speakerMiniMax"]
        }
        if settings.transcriptionProvider == .openAI {
            notes.append("settings.streamingTranscript")
        }
        notes.append(canLabelSpeakers ? "settings.speakerChunks" : "settings.speakerModelHint")
        if usesEstimatedTimes { notes.append("settings.estimatedTimes") }
        return notes
    }

    private var summaryNotes: [String] {
        var notes = ["settings.providerNote"]
        if !settings.summaryProvider.reasoningOptions(for: settings.summaryModel).isEmpty {
            notes.append("settings.effort.hint")
            if settings.summaryProvider == .openAICompatible { notes.append("settings.effort.compatible") }
        }
        return notes
    }

    private var localLanguageRow: some View {
        @Bindable var settings = settings
        let title = language.text("settings.recognitionLanguage")
        let choices = RecognitionLanguage.choices(supported: supportedLocales,
                                                  selected: settings.localTranscriptionLocaleIdentifier,
                                                  language: language)
        return LabeledContent(title) {
            HStack(spacing: 12) {
                Picker(title, selection: $settings.localTranscriptionLocaleIdentifier) {
                    ForEach(choices) { choice in
                        Text(verbatim: choice.name).tag(choice.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .lineLimit(1)
                .task {
                    let locales = await LocalSpeechTranscriber.supportedLocales()
                    if !Task.isCancelled { supportedLocales = locales }
                }
                .disabled(preparing)
                .task(id: LanguageCheck(locale: localeID, active: scenePhase == .active)) {
                    await checkLocalModel()
                }
                if preparing || checkedLocale != localeID {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(language.text("settings.checkingAppleSpeechResources"))
                } else if case .success = modelResult {
                    Label(language.text("settings.modelReady"), systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(language.text("settings.localModelReady"))
                } else {
                    Button(language.text("settings.downloadModel"), action: prepareLocalModel)
                        .buttonStyle(.borderless)
                        .disabled(localeID.isEmpty)
                        .fixedSize()
                        .help(language.text("settings.checkAndDownloadLocalModel"))
                        .accessibilityLabel(language.text("settings.checkAndDownloadLocalModel"))
                }
            }
        }
    }

    private var localeID: String {
        settings.localTranscriptionLocaleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct LanguageCheck: Equatable {
        let locale: String
        let active: Bool
    }

    private func checkLocalModel() async {
        guard !preparing, scenePhase == .active || checkedLocale != localeID else { return }
        let requested = localeID
        let installed = requested.isEmpty ? nil : await LocalSpeechTranscriber.installedModel(for: requested)
        guard !Task.isCancelled, requested == localeID, !preparing else { return }
        checkedLocale = requested
        modelResult = installed == nil ? nil : .success(())
    }

    private func prepareLocalModel() {
        let requested = localeID
        preparing = true
        modelResult = nil
        Task {
            defer { preparing = false }
            do {
                try await LocalSpeechTranscriber().prepareModel(localeIdentifier: requested)
                if requested == localeID { modelResult = .success(()) }
            } catch {
                if requested == localeID { modelResult = .failure(error) }
            }
        }
    }
}

struct RecognitionLanguage: Identifiable {
    let id: String
    let name: String

    private static let common = [
        ("zh-CN", "settings.language.chinese"),
        ("en-US", "settings.language.english"),
        ("ja-JP", "settings.language.japanese")
    ]

    static func choices(supported: [Locale], selected: String, language: InterfaceLanguage) -> [Self] {
        let display = language.locale
        let available = supported.isEmpty ? common.map { Locale(identifier: $0.0) } : supported
        var ids = [String: String]()
        for locale in available {
            ids[locale.language.minimalIdentifier] = locale.identifier(.bcp47)
        }
        // Retain the stored tag even if it uses underscores or came from another device.
        let current = Locale(identifier: selected.trimmingCharacters(in: .whitespacesAndNewlines))
        ids[current.language.minimalIdentifier] = selected

        let preferred = common.compactMap { identifier, key -> Self? in
            let short = Locale(identifier: identifier).language.minimalIdentifier
            guard let id = ids.removeValue(forKey: short) else { return nil }
            return Self(id: id, name: language.text(key))
        }
        let others = ids.compactMap { short, id -> Self? in
            if let name = display.localizedString(forIdentifier: short) {
                return Self(id: id, name: name)
            }
            return id == selected ? Self(id: id, name: language.text("settings.language.choose")) : nil
        }
        return preferred + others.sorted {
            $0.name.compare($1.name, options: .caseInsensitive, locale: display) == .orderedAscending
        }
    }
}

private struct ModelSectionHeader: View {
    let title: String
    let notes: [String]
    @State private var showingNotes = false

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
            Button { showingNotes = true } label: {
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
                    #if os(iOS)
                    .frame(minWidth: 36, minHeight: 32)
                    #else
                    .frame(minWidth: 24, minHeight: 24)
                    #endif
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(InterfaceLanguage.current.text("settings.modelHelp") + " " + title)
            .popover(isPresented: $showingNotes) {
                ViewThatFits(in: .vertical) {
                    explanation
                    ScrollView { explanation }
                }
                .frame(idealWidth: 300, maxWidth: 340, maxHeight: 380)
                .presentationCompactAdaptation(.popover)
            }
        }
        .textCase(nil)
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(notes, id: \.self) { key in
                Text(InterfaceLanguage.current.text(key))
            }
        }
        .font(.callout)
        .fontWeight(.regular)
        .foregroundStyle(.primary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(14)
    }
}

private enum ModelField { case transcription, summary }

private struct ProviderFields: View {
    @Binding var provider: AIProvider
    @Binding var url: String
    @Binding var model: String
    @Binding var key: String
    let title: String
    @Binding var expandedModel: ModelField?
    let revealDropdown: () -> Void
    var effort: Binding<ReasoningEffort>?
    var sharedConnection = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showAddress = false
    @State private var editingKey = false
    @State private var draftKey = ""
    @Environment(AppSettings.self) private var settings

    private var field: ModelField { effort == nil ? .transcription : .summary }
    private var selecting: Bool { expandedModel == field }

    private func collapse() {
        if selecting { expandedModel = nil }
    }

    var body: some View {
        let language = InterfaceLanguage.current
        let defaultURL = provider.defaultConfiguration.baseURL
        let isPreset = !defaultURL.isEmpty && url == defaultURL
        LabeledContent {
            Picker(language.text("settings.provider"), selection: $provider) {
                ForEach(AIProvider.allCases) { Text($0.displayName).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .onChange(of: provider) { showAddress = false }
        } label: {
            HStack(spacing: 6) {
                Text(language.text("settings.provider"))
                if !sharedConnection && isPreset {
                    Button {
                        showAddress.toggle()
                    } label: {
                        Label(language.text("settings.apiURL"), systemImage: "slider.horizontal.3")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .help(language.text("settings.apiURL"))
                }
            }
        }
        if !sharedConnection {
            if showAddress || !isPreset {
                SettingsField(title: language.text("settings.apiURL"), value: $url, hint: "https://api.example.com/v1")
                    #if os(iOS)
                    .keyboardType(.URL)
                    #endif
                if !defaultURL.isEmpty && !isPreset {
                    Button(language.text("settings.restoreAddress")) {
                        url = defaultURL
                        showAddress = false
                    }
                }
                if !url.isEmpty && settings.configuration(for: provider).serviceURL == nil {
                    Label(language.text("settings.invalidServiceURL"), systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            credential
        }
        ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize {
                HStack(spacing: 8) {
                    Text(title)
                    Spacer(minLength: 0)
                    modelButton
                    effortMenu
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title).font(.subheadline).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    effortMenu
                }
                modelButton
            }
        }
        .onChange(of: provider) { collapse() }
        .onChange(of: url) { collapse() }
        .onChange(of: key) { collapse() }
        if selecting {
            ModelDropdown(model: $model, service: CloudAIService(
                provider: provider, configuration: settings.configuration(for: provider)
            ), close: collapse, reveal: revealDropdown)
            .id(field)
        }
    }

    @ViewBuilder
    private var effortMenu: some View {
        let language = InterfaceLanguage.current
        let options = provider.reasoningOptions(for: model)
        if let effort, !options.isEmpty {
            Menu {
                Picker(language.text("settings.effort"), selection: effort) {
                    ForEach([ReasoningEffort.automatic] + options, id: \.self) { level in
                        Text(language.text("settings.effort." + level.rawValue)).tag(level)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                let value = language.text("settings.effort." + effort.wrappedValue.rawValue)
                #if os(macOS)
                Text(language.text("settings.effort.short") + " · " + value)
                #else
                Label(value, systemImage: "brain")
                    .labelStyle(.titleAndIcon)
                #endif
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            #endif
            .fixedSize()
            .help(language.text("settings.effort"))
            .accessibilityLabel(language.text("settings.effort"))
            .accessibilityValue(language.text("settings.effort." + effort.wrappedValue.rawValue))
        }
    }

    private var credential: some View {
        let language = InterfaceLanguage.current
        return LabeledContent(language.text("settings.apiKey")) {
            Button {
                draftKey = key
                editingKey = true
            } label: {
                HStack {
                    if !key.isEmpty { Text(verbatim: "••••••••").accessibilityHidden(true) }
                    Text(language.text(key.isEmpty ? "settings.key.add" : "settings.key.edit"))
                }
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(language.text(key.isEmpty ? "settings.key.add" : "settings.key.edit")
                + " " + language.text("settings.apiKey"))
            .alert(language.text("settings.apiKey"), isPresented: $editingKey) {
                SecureField(language.text("settings.apiKey"), text: $draftKey)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                Button(language.text("common.cancel"), role: .cancel) {}
                Button(language.text("common.save")) {
                    key = draftKey.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            .onChange(of: editingKey) { if !editingKey { draftKey = "" } }
            .onChange(of: provider) { editingKey = false }
        }
    }

    private var modelButton: some View {
        let language = InterfaceLanguage.current
        return Button {
            expandedModel = selecting ? nil : field
        } label: {
            HStack {
                Text(verbatim: model.isEmpty ? language.text("settings.selectModel") : model)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .truncationMode(.middle)
                    .foregroundStyle(.primary)
                    #if os(macOS)
                    .help(model)
                    #endif
                Image(systemName: selecting ? "chevron.up" : "chevron.down").font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(model.isEmpty ? language.text("settings.selectModel") : model)
    }
}

private struct ModelDropdown: View {
    @Binding var model: String
    let service: CloudAIService
    let close: () -> Void
    let reveal: () -> Void
    @State private var choices: [String] = []
    @State private var failure: String?
    @State private var attempt = 0
    @State private var query = ""
    @State private var loading = true

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func select(_ name: String) {
        model = name
        close()
    }

    var body: some View {
        let language = InterfaceLanguage.current
        let matches = choices.filter { term.isEmpty || $0.localizedStandardContains(term) }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(language.text("settings.searchModels"), text: $query)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .onSubmit {
                        guard !term.isEmpty else { return }
                        select(matches.first(where: { $0 == term }) ?? matches.first ?? term)
                    }
                if loading {
                    ProgressView().controlSize(.small)
                } else {
                    Button {
                        attempt += 1
                    } label: {
                        Label(language.text("settings.refreshModels"), systemImage: "arrow.clockwise")
                            .labelStyle(.iconOnly)
                    }
                    .help(language.text("settings.refreshModels"))
                }
            }
            if let failure {
                Text(verbatim: failure)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
            if !term.isEmpty && !choices.contains(term) {
                Button(language.format("settings.useModel", term)) { select(term) }
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if !matches.isEmpty {
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(matches, id: \.self) { name in
                            Button {
                                select(name)
                            } label: {
                                HStack {
                                    Text(verbatim: name)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    if name == model {
                                        Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                    }
                                }
                                .padding(.vertical, 7)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(name)
                            .accessibilityAddTraits(name == model ? .isSelected : [])
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(CGFloat(matches.count) * 36, 210))
            }
        }
        .buttonStyle(.borderless)
        #if os(macOS)
        .onExitCommand(perform: close)
        #endif
        .onAppear(perform: reveal)
        .onChange(of: loading) {
            if !loading { reveal() }
        }
        .task(id: attempt) {
            loading = true
            failure = nil
            do {
                let names = try await service.listModels()
                try Task.checkCancellation()
                choices = names
                if names.isEmpty { failure = language.text("settings.noModels") }
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
            }
            loading = false
        }
    }
}

private struct SettingsField: View {
    let title: String
    @Binding var value: String
    var hint = ""

    var body: some View {
        #if os(iOS)
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline).foregroundStyle(.secondary).accessibilityHidden(true)
            field.textInputAutocapitalization(.never)
        }
        .padding(.vertical, 3)
        #else
        field
        #endif
    }

    private var field: some View {
        TextField(title, text: $value, prompt: Text(verbatim: hint))
            .lineLimit(1)
            .autocorrectionDisabled()
    }
}
