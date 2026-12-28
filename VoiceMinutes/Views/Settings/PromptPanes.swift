import SwiftUI

/// A single scrolling text surface fills the space between the controls and keyboard.
private struct PromptTextEditor: View {
    let title: String
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        TextEditor(text: $text)
            .font(.body)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .focused($focused)
            .accessibilityLabel(title)
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                if focused {
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button(InterfaceLanguage.current.text("common.done")) { focused = false }
                    }
                }
            }
            #endif
    }
}

/// Edits a single minutes prompt: name (auto-deduped on commit), body,
/// global-default toggle, and on-demand AI generation of title + body. Deletion
/// lives in the prompt list (swipe / context menu), not here.
struct PromptEditorView: View {
    let promptID: UUID

    @Environment(AppSettings.self) private var settings
    @State private var nameDraft = ""
    @FocusState private var nameFocused: Bool
    @State private var aiDescription = ""
    @State private var generation: Task<Void, Never>?
    @State private var showingGenerator = false
    private var isGenerating: Bool { generation != nil }
    @State private var aiError: String?
    @State private var permission: CloudDestination?

    private var prompt: MinutesPrompt? {
        settings.minutesPrompts.first { $0.id == promptID }
    }

    private var language: InterfaceLanguage { .current }

    var body: some View {
        Group {
            if let prompt {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        TextField(language.text("settings.promptName"), text: $nameDraft)
                            .font(.headline)
                            .textFieldStyle(.plain)
                            .focused($nameFocused)
                            .accessibilityLabel(language.text("settings.promptName"))
                            .onSubmit { commitName() }
                        Toggle(isOn: Binding(
                            get: { settings.defaultMinutesPromptID == promptID },
                            set: { settings.defaultMinutesPromptID = $0 ? promptID : nil }
                        )) {
                            Label(language.text("settings.setAsGlobalDefault"), systemImage: "star")
                                .symbolVariant(settings.defaultMinutesPromptID == promptID ? .fill : .none)
                                #if os(iOS)
                                .labelStyle(.iconOnly)
                                .frame(minWidth: 44, minHeight: 44)
                                #endif
                        }
                        .toggleStyle(.button)
                        .fixedSize()
                        .help(language.text("settings.setAsGlobalDefault"))
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    Divider()
                    PromptTextEditor(title: language.text("settings.promptBody"), text: Binding(
                        get: { settings.minutesPrompts.first { $0.id == promptID }?.body ?? "" },
                        set: { settings.updateMinutesPrompt(prompt.id, body: $0) }
                    ))
                    .disabled(isGenerating)
                }
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            nameFocused = false
                            showingGenerator = true
                        } label: {
                            Label(language.text("settings.aiGeneratePrompt"), systemImage: "sparkles")
                        }
                        .help(language.text("settings.aiGeneratePrompt"))
                    }
                }
                .sheet(isPresented: $showingGenerator) { generator }
            } else {
                ContentUnavailableView(language.text("settings.promptMissing"), systemImage: "text.quote")
            }
        }
        .navigationTitle(language.text("settings.promptSection"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            nameDraft = prompt?.name ?? ""
        }
        .onChange(of: promptID) { _, _ in
            nameDraft = prompt?.name ?? ""
        }
        .onChange(of: nameFocused) { _, focused in
            if !focused {
                commitName()
            }
        }
    }

    private var generator: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(language.text("settings.aiDescriptionPlaceholder"), text: $aiDescription, axis: .vertical)
                        .labelsHidden()
                        .lineLimit(3...8)
                        .disabled(isGenerating)
                    if !settings.isSummaryConfigured {
                        Label(language.text("settings.aiNeedsSummary"), systemImage: "info.circle")
                            .foregroundStyle(.secondary)
                    }
                    if let aiError {
                        Label(aiError, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                } footer: {
                    Text(language.text("settings.aiGenerateFooter"))
                }
            }
            .formStyle(.grouped)
            .navigationTitle(language.text("settings.aiGeneratePrompt"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(language.text("common.cancel")) {
                        cancelGeneration()
                        showingGenerator = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        if settings.cloudPermissions.allows(settings.promptDestination) {
                            generateWithAI()
                        } else {
                            permission = settings.promptDestination
                        }
                    } label: {
                        if isGenerating {
                            ProgressView().controlSize(.small)
                                .accessibilityLabel(language.text("settings.aiGenerating"))
                        } else {
                            Label(language.text("settings.aiGeneratePrompt"), systemImage: "sparkles")
                                .labelStyle(.iconOnly)
                        }
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(isGenerating || !settings.isSummaryConfigured ||
                        aiDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .interactiveDismissDisabled(isGenerating)
        .onDisappear { cancelGeneration() }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 260)
        #else
        .presentationDetents([.medium, .large])
        #endif
        .alert(InterfaceLanguage.current.text("consent.title"), isPresented: Binding(
            get: { permission != nil }, set: { if !$0 { permission = nil } }
        ), presenting: permission) { destination in
            Button(InterfaceLanguage.current.text("common.cancel"), role: .cancel) {}
            Button(InterfaceLanguage.current.text("consent.allow")) {
                guard destination == settings.promptDestination else { return }
                settings.cloudPermissions.approve([destination])
                generateWithAI()
            }
        } message: { destination in
            Text(destination.disclosure + "\n\n" + InterfaceLanguage.current.text("consent.remember"))
        }
    }

    private func cancelGeneration() {
        generation?.cancel()
        generation = nil
    }

    private func commitName() {
        guard let prompt else {
            return
        }
        nameDraft = settings.renameMinutesPrompt(prompt.id, to: nameDraft)
    }

    /// Generates a title + body from the description and writes them back to
    /// the current prompt. The base is the current body, or the built-in
    /// template when the body is empty.
    private func generateWithAI() {
        guard let prompt else {
            return
        }
        let description = aiDescription
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !description.isEmpty, settings.isSummaryConfigured else {
            return
        }
        aiError = nil
        let base = prompt.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? AppSettings.defaultPrompt
            : prompt.body
        let service = CloudAIService(
            provider: settings.summaryProvider,
            configuration: settings.summaryConfiguration
        )
        generation = Task {
            do {
                let result = try await service.generatePrompt(
                    description: description,
                    baseTemplate: base
                )
                guard !Task.isCancelled else { return }
                settings.updateMinutesPrompt(prompt.id, body: result.body)
                if !result.name.isEmpty {
                    nameDraft = settings.renameMinutesPrompt(prompt.id, to: result.name)
                }
                aiDescription = ""
                showingGenerator = false
            } catch {
                guard !Task.isCancelled else { return }
                aiError = error.localizedDescription
            }
            generation = nil
        }
    }
}

/// Show one template at a time so each can use the full editor height.
struct AnalysisPromptsView: View {
    @Environment(AppSettings.self) private var settings
    @State private var editingMarks = false
    @State private var confirmingRestore = false
    private var language: InterfaceLanguage { .current }

    var body: some View {
        @Bindable var settings = settings
        let title = language.text(editingMarks ? "settings.markPromptSection" : "settings.keyPointPromptSection")
        let restore = language.text(editingMarks ? "settings.restoreDefaultMarkPrompt" : "settings.restoreDefaultKeyPointPrompt")
        let template = editingMarks ? $settings.markPromptTemplate : $settings.keyPointPromptTemplate
        let original = editingMarks ? AppSettings.defaultMarkPrompt : AppSettings.defaultKeyPointPrompt
        VStack(spacing: 0) {
            Picker(language.text("settings.analysisTitle"), selection: $editingMarks) {
                Text(language.text("settings.analysis.notes")).tag(false)
                Text(language.text("settings.analysis.marks")).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 420)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            if editingMarks {
                Toggle(language.text("settings.autoAnalyzeMarks"), isOn: $settings.autoAnalyzeMarks)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 8)
            }
            Divider()
            PromptTextEditor(title: title, text: template)
                .id(editingMarks)
            Divider()
            Text(language.text("settings.analysisPromptFooter"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
        }
        .navigationTitle(language.text("settings.analysisTitle"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    confirmingRestore = true
                } label: {
                    Label(restore, systemImage: "arrow.counterclockwise")
                }
                .help(restore)
                .disabled(template.wrappedValue == original)
                .confirmationDialog(title, isPresented: $confirmingRestore, titleVisibility: .visible) {
                    Button(restore, role: .destructive) { template.wrappedValue = original }
                    Button(language.text("common.cancel"), role: .cancel) {}
                }
            }
        }
    }
}

#Preview("Analysis") {
    NavigationStack { AnalysisPromptsView() }
        .environment(AppSettings())
        #if os(macOS)
        .frame(width: 600, height: 540)
        #endif
}

#Preview("Prompt editor") {
    let settings = AppSettings()
    let id = settings.addMinutesPrompt(name: "Weekly review", body: AppSettings.defaultPrompt)
    NavigationStack { PromptEditorView(promptID: id) }
        .environment(settings)
        #if os(macOS)
        .frame(width: 600, height: 540)
        #endif
}
