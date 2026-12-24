import AppKit
import LocalStore
import PlaybackCore
import SpeechIndex
import SwiftUI
import UniformTypeIdentifiers

/// Multi-provider Video Context Summarization sheet supporting:
/// - Apple Intelligence on-device (`FoundationModels`, 100% local, zero cloud upload)
/// - Bring-Your-Own-Key (BYOK) OpenAI, Google Gemini, and Anthropic Claude (keys stored in macOS Keychain)
struct VideoSummarySheet: View {
    @Bindable var controller: PlayerSessionController
    @Environment(\.dismiss) private var dismiss

    @State private var selectedProvider: AISummaryProvider = .appleIntelligence
    @State private var selectedStyle: SummaryStyle = .concise
    @State private var modelName: String = AISummaryProvider.appleIntelligence.defaultModelName
    @State private var customBaseURL: String = ""
    @State private var apiKeyInput: String = ""
    @State private var hasSavedKey: Bool = false
    @State private var showAPIKeyPlaintext: Bool = false
    @State private var customFocus: String = ""

    @State private var transcriptText: String = ""
    @State private var transcriptSourceLabel: String = "Checking subtitles…"
    @State private var isLoadingTranscript: Bool = false

    @State private var isSummarizing: Bool = false
    @State private var statusMessage: String = ""
    @State private var summaryResult: VideoSummaryResult?
    @State private var errorMessage: String?
    @State private var summaryTask: Task<Void, Never>?
    @State private var didCopy: Bool = false

    private let appleAvailability = VideoSummarizer.appleIntelligenceAvailability()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "text.badge.star")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color(red: 0.20, green: 0.78, blue: 0.56))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Summarize Video")
                        .font(.system(size: 17, weight: .bold))
                    Text(controller.snapshot.filename ?? "Current Video")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                transcriptBadge
            }

            Divider()

            // Provider + Configuration Box
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Picker("AI Provider", selection: $selectedProvider) {
                        ForEach(AISummaryProvider.allCases) { provider in
                            Text(provider.displayName).tag(provider)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                // Provider status / BYOK configuration
                if selectedProvider == .appleIntelligence {
                    HStack(spacing: 8) {
                        Image(systemName: appleAvailability.isAvailable ? "checkmark.seal.fill" : "cpu.fill")
                            .foregroundStyle(Color(red: 0.16, green: 0.68, blue: 0.45))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(appleAvailability.isAvailable
                                 ? appleAvailability.statusMessage
                                 : "Local On-Device Mode (Apple NaturalLanguage)")
                                .font(.system(size: 12, weight: .medium))
                            Text(appleAvailability.isAvailable
                                 ? selectedProvider.privacyDescription
                                 : "\(appleAvailability.statusMessage) Using 100% local Apple NaturalLanguage summarization — or pick OpenAI / Gemini / Claude / local Ollama above for full LLM synthesis.")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(10)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else if let keyProvider = cloudKeyProvider(for: selectedProvider) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text("Model")
                                .font(.system(size: 12, weight: .medium))
                                .frame(width: 58, alignment: .leading)
                            TextField(selectedProvider.defaultModelName, text: $modelName)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))

                            if selectedProvider == .openAI {
                                Text("Base URL")
                                    .font(.system(size: 12, weight: .medium))
                                TextField("https://api.openai.com/v1 (or Ollama)", text: $customBaseURL)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 11.5, design: .monospaced))
                            }
                        }

                        HStack(spacing: 8) {
                            Text("API Key")
                                .font(.system(size: 12, weight: .medium))
                                .frame(width: 58, alignment: .leading)

                            Group {
                                if showAPIKeyPlaintext {
                                    TextField(keyProvider.keyPlaceholder, text: $apiKeyInput)
                                } else {
                                    SecureField(keyProvider.keyPlaceholder, text: $apiKeyInput)
                                }
                            }
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))

                            Button {
                                showAPIKeyPlaintext.toggle()
                            } label: {
                                Image(systemName: showAPIKeyPlaintext ? "eye.slash" : "eye")
                                    .font(.system(size: 12))
                            }
                            .buttonStyle(.borderless)
                            .help(showAPIKeyPlaintext ? "Hide API key" : "Show API key")

                            Button("Save Key") {
                                if APIKeyStore.shared.save(apiKey: apiKeyInput, for: keyProvider) {
                                    hasSavedKey = APIKeyStore.shared.hasKey(for: keyProvider)
                                }
                            }
                            .controlSize(.small)
                            .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                            if hasSavedKey {
                                Button("Clear") {
                                    APIKeyStore.shared.delete(for: keyProvider)
                                    apiKeyInput = ""
                                    hasSavedKey = false
                                }
                                .controlSize(.small)
                            }
                        }

                        HStack(spacing: 6) {
                            Image(systemName: "lock.shield")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Text(selectedProvider.privacyDescription)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if hasSavedKey {
                                Label("Saved in Keychain", systemImage: "checkmark.circle.fill")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Color(red: 0.16, green: 0.68, blue: 0.45))
                            }
                        }
                    }
                    .padding(10)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                // Style + Focus row
                HStack(spacing: 10) {
                    Picker("Style", selection: $selectedStyle) {
                        ForEach(SummaryStyle.allCases) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    .frame(width: 230)

                    TextField("Optional focus (e.g., action items, technical takeaways, reply in Chinese)…", text: $customFocus)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                }
            }

            // Main Content Area (No Transcript -> Prompt / Summarizing -> Progress / Result -> Markdown + Clickable Moments)
            Group {
                if isLoadingTranscript {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("Extracting subtitle transcript…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if transcriptText.isEmpty {
                    emptyTranscriptView
                } else if isSummarizing {
                    VStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.regular)
                        Text(statusMessage.isEmpty ? "Summarizing video…" : statusMessage)
                            .font(.subheadline.weight(.medium))
                        Button("Cancel") {
                            summaryTask?.cancel()
                            isSummarizing = false
                        }
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let result = summaryResult {
                    summaryResultView(result)
                } else {
                    readyToSummarizeView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
            )

            if let errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                    Spacer()
                }
                .padding(8)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            // Footer Actions
            HStack(spacing: 10) {
                if let result = summaryResult {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(result.markdown, forType: .string)
                        didCopy = true
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            didCopy = false
                        }
                    } label: {
                        Label(didCopy ? "Copied" : "Copy Markdown", systemImage: didCopy ? "checkmark" : "doc.on.doc")
                    }

                    Button {
                        exportSummaryMarkdown(result)
                    } label: {
                        Label("Save .md…", systemImage: "square.and.arrow.down")
                    }
                }

                Spacer()

                Button("Close") {
                    summaryTask?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    startSummarization()
                } label: {
                    Label(summaryResult == nil ? "Summarize Video" : "Regenerate", systemImage: "sparkles")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSummarizing || transcriptText.isEmpty || !canRunSelectedProvider)
            }
        }
        .padding(18)
        .frame(width: 680, height: 590)
        .onAppear {
            if !appleAvailability.isAvailable {
                // Keep Apple AI selectable so user sees why, or switch if a BYOK key is already saved
                if APIKeyStore.shared.hasKey(for: .openAI) {
                    selectedProvider = .openAI
                } else if APIKeyStore.shared.hasKey(for: .gemini) {
                    selectedProvider = .gemini
                } else if APIKeyStore.shared.hasKey(for: .claude) {
                    selectedProvider = .claude
                }
            }
            syncProviderFields(for: selectedProvider)
        }
        .onChange(of: selectedProvider) { _, newProvider in
            syncProviderFields(for: newProvider)
            errorMessage = nil
        }
        .task {
            await loadTranscript()
        }
        .onDisappear {
            summaryTask?.cancel()
        }
    }

    // MARK: - Subviews

    private var transcriptBadge: some View {
        HStack(spacing: 5) {
            Image(systemName: transcriptText.isEmpty ? "captions.bubble" : "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(transcriptText.isEmpty ? Color.secondary : Color(red: 0.16, green: 0.68, blue: 0.45))
            Text(transcriptSourceLabel)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.06), in: Capsule())
    }

    private var emptyTranscriptView: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform.badge.magnifyingglass")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
            Text("No Text Subtitles Available Yet")
                .font(.headline)
            Text("Reprise summarizes videos from embedded subtitles, external .srt/.vtt files, or on-device Apple SpeechAnalyzer subtitles.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)

            HStack(spacing: 10) {
                if controller.isAppleSpeechSupported, controller.snapshot.selectedAudioTrack != nil {
                    Button {
                        dismiss()
                        controller.presentAISubtitleLanguagePicker()
                    } label: {
                        Label("Generate AI Subtitles First…", systemImage: "sparkles")
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button("Add Subtitle File…") {
                    dismiss()
                    controller.presentAddSubtitlePanel()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(24)
    }

    private var readyToSummarizeView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Transcript Preview")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(transcriptText.count.formatted()) characters")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                Text(String(transcriptText.prefix(2_400)) + (transcriptText.count > 2_400 ? "\n…" : ""))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .padding(14)
    }

    private func summaryResultView(_ result: VideoSummaryResult) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Label(result.provider.displayName, systemImage: result.provider.isOnDevice ? "cpu" : "cloud")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(red: 0.16, green: 0.68, blue: 0.45))
                    Text("·")
                        .foregroundStyle(.secondary)
                    Text(result.modelName)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    if result.chunkCount > 1 {
                        Text("· \(result.chunkCount) chunks")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                // Rendered Markdown summary
                Text(renderedAttributedMarkdown(result.markdown))
                    .font(.system(size: 13))
                    .lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)

                // Clickable timestamped jump chips
                if !result.moments.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Jump to Key Moments")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)

                        ForEach(result.moments.prefix(8)) { moment in
                            Button {
                                controller.send(.seekAbsolute(target: moment.time))
                            } label: {
                                HStack(spacing: 8) {
                                    Text(moment.time.displayTimestamp)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                    Text(moment.label)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer()
                                    Image(systemName: "arrow.forward.circle")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(14)
        }
    }

    // MARK: - Logic

    private var canRunSelectedProvider: Bool {
        switch selectedProvider {
        case .appleIntelligence:
            return true // Uses Apple Intelligence (FoundationModels) when eligible, or local Apple NaturalLanguage fallback
        case .openAI:
            let base = customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if base.contains("localhost") || base.contains("127.0.0.1") {
                return true
            }
            return !apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasSavedKey
        case .gemini, .claude:
            return !apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasSavedKey
        }
    }

    private func cloudKeyProvider(for provider: AISummaryProvider) -> CloudAIKeyProvider? {
        switch provider {
        case .appleIntelligence: return nil
        case .openAI: return .openAI
        case .gemini: return .gemini
        case .claude: return .claude
        }
    }

    private func syncProviderFields(for provider: AISummaryProvider) {
        modelName = provider.defaultModelName
        if let keyProv = cloudKeyProvider(for: provider) {
            let stored = APIKeyStore.shared.load(for: keyProv) ?? ""
            apiKeyInput = stored
            hasSavedKey = !stored.isEmpty
        } else {
            apiKeyInput = ""
            hasSavedKey = false
        }
    }

    private func loadTranscript() async {
        isLoadingTranscript = true
        let resolved = await controller.resolveTranscriptForSummary()
        transcriptText = resolved.text
        transcriptSourceLabel = resolved.sourceLabel
        isLoadingTranscript = false
    }

    private func startSummarization() {
        errorMessage = nil
        summaryTask?.cancel()

        // Auto-save newly entered key if user typed one before clicking Summarize
        let keyToUse: String?
        if let keyProv = cloudKeyProvider(for: selectedProvider) {
            let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                _ = APIKeyStore.shared.save(apiKey: trimmed, for: keyProv)
                hasSavedKey = true
                keyToUse = trimmed
            } else {
                keyToUse = APIKeyStore.shared.load(for: keyProv)
            }
        } else {
            keyToUse = nil
        }

        let req = VideoSummaryRequest(
            provider: selectedProvider,
            modelName: modelName,
            style: selectedStyle,
            videoTitle: controller.snapshot.filename ?? "Video",
            transcript: transcriptText,
            customInstruction: customFocus,
            apiKey: keyToUse,
            customBaseURL: selectedProvider == .openAI ? customBaseURL : nil
        )

        isSummarizing = true
        statusMessage = "Preparing summary…"

        summaryTask = Task {
            do {
                let output = try await VideoSummarizer.summarize(request: req) { status in
                    Task { @MainActor in
                        self.statusMessage = status
                    }
                }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.summaryResult = output
                    self.isSummarizing = false
                }
            } catch is CancellationError {
                await MainActor.run {
                    self.isSummarizing = false
                }
            } catch {
                await MainActor.run {
                    self.isSummarizing = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func exportSummaryMarkdown(_ result: VideoSummaryResult) {
        let panel = NSSavePanel()
        panel.title = "Save Video Summary"
        panel.allowedContentTypes = [.plainText]
        let baseName = ((controller.snapshot.filename ?? "Video") as NSString).deletingPathExtension
        panel.nameFieldStringValue = "\(baseName) Summary.md"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let header = "# \(controller.snapshot.filename ?? "Video") — Summary\n_Generated via \(result.provider.displayName) (\(result.modelName))_\n\n"
        do {
            try (header + result.markdown).write(to: url, atomically: true, encoding: .utf8)
        } catch {
            errorMessage = "Could not save summary: \(error.localizedDescription)"
        }
    }

    private func renderedAttributedMarkdown(_ raw: String) -> AttributedString {
        if let parsed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return parsed
        }
        return AttributedString(raw)
    }
}
