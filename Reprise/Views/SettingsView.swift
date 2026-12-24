import AppKit
import Listening
import LocalStore
import PlaybackCore
import SpeechIndex
import SwiftUI

/// Detailed preferences and read-only DSP / capability diagnostics window (Pages 3, 9, 11, 13, 17).
struct SettingsView: View {
    @Bindable var controller: PlayerSessionController
    @State private var didCopyDiagnostics = false
    @State private var showingClearConfirmation = false

    var body: some View {
        TabView {
            generalTab
                .tabItem { Label("General", systemImage: "gearshape") }

            captionsTab
                .tabItem { Label("Captions", systemImage: "captions.bubble") }

            listeningDSPTab
                .tabItem { Label("Listening DSP", systemImage: "waveform") }

            aiProvidersTab
                .tabItem { Label("AI Summary", systemImage: "sparkles") }

            privacyTab
                .tabItem { Label("Privacy", systemImage: "hand.raised") }

            diagnosticsTab
                .tabItem { Label("Capabilities", systemImage: "cpu") }
        }
        .frame(width: 600, height: 450)
        .padding(8)
    }

    // MARK: - General & Replay

    private var generalTab: some View {
        Form {
            Section("Defaults for New Files") {
                Picker("Listening Mode", selection: prefBinding(\.defaultListeningProfile)) {
                    ForEach(ListeningProfile.allCases, id: \.self) { profile in
                        Text("\(profile.displayName) — \(profile.shortDescription)").tag(profile)
                    }
                }

                Picker("Video Enhancement (GPU)", selection: prefBinding(\.defaultVideoPreset)) {
                    ForEach(VideoPreset.allCases, id: \.self) { preset in
                        Text("\(preset.displayName) — \(preset.shortDescription)").tag(preset)
                    }
                }

                Picker("Caption Mode", selection: prefBinding(\.defaultCaptionMode)) {
                    ForEach(CaptionMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Picker("Playback Speed", selection: prefBinding(\.defaultSpeed)) {
                    ForEach([0.75, 0.85, 1.0, 1.25, 1.5], id: \.self) { speed in
                        Text("\(ReplayPlan.formatSpeed(speed))×").tag(speed)
                    }
                }
            }

            Section("Replay Behavior") {
                Toggle(
                    "Enhance Original sound to Dialogue during replay",
                    isOn: prefBinding(\.replayEnhancementEnabled)
                )
                Toggle(
                    "Allow automatic profile switching during replay",
                    isOn: prefBinding(\.automaticReplayProfileSwitchingEnabled)
                )
                Toggle(
                    "Pre-denoise speech with RNNoise before AI subtitles",
                    isOn: prefBinding(\.denoiseBeforeAITranscription)
                )
                Text("Disable automatic profile switching if runtime filter swaps introduce pops or stalls on your audio route; speed (0.85×) and temporary captions remain active.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Captions

    private var captionsTab: some View {
        Form {
            Section("Plain-Text Captions") {
                HStack {
                    Text("Font Size")
                    Slider(
                        value: Binding(
                            get: { Double(controller.preferences.captionAppearance.fontSize) },
                            set: { newVal in
                                var next = controller.preferences
                                next.captionAppearance.fontSize = Int(newVal.rounded())
                                controller.updatePreferences(next)
                            }
                        ),
                        in: 24...72,
                        step: 2
                    )
                    Text("\(controller.preferences.captionAppearance.fontSize) pt")
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }

                HStack {
                    Text("Background Opacity")
                    Slider(
                        value: Binding(
                            get: { controller.preferences.captionAppearance.backgroundOpacity },
                            set: { newVal in
                                var next = controller.preferences
                                next.captionAppearance.backgroundOpacity = newVal
                                controller.updatePreferences(next)
                            }
                        ),
                        in: 0...0.9
                    )
                    Text("\(Int((controller.preferences.captionAppearance.backgroundOpacity * 100).rounded()))%")
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }

                HStack {
                    Text("Bottom Safe Area")
                    Slider(
                        value: Binding(
                            get: { Double(controller.preferences.captionAppearance.bottomSafeAreaPercent) },
                            set: { newVal in
                                var next = controller.preferences
                                next.captionAppearance.bottomSafeAreaPercent = Int(newVal.rounded())
                                controller.updatePreferences(next)
                            }
                        ),
                        in: 2...20,
                        step: 1
                    )
                    Text("\(controller.preferences.captionAppearance.bottomSafeAreaPercent)%")
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
            }

            Section("Styled & Bitmap Subtitles") {
                Toggle(
                    "Preserve authored ASS layout and styling",
                    isOn: Binding(
                        get: { controller.preferences.captionAppearance.preserveASSLayout },
                        set: { newVal in
                            var next = controller.preferences
                            next.captionAppearance.preserveASSLayout = newVal
                            controller.updatePreferences(next)
                        }
                    )
                )
                Text("Some styled ASS and bitmap subtitle tracks (PGS, VobSub) cannot be freely restyled and are rendered by libmpv.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Listening DSP

    private var listeningDSPTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Validated FFmpeg Signal Chain (Stereo Fold-Down, Unity Max Volume)")
                    .font(.headline)

                dspRow(title: "Original", detail: "Bypass (no profile filter graph; preserves stereo fold-down, speed and volume)")
                dspRow(
                    title: "Dialogue",
                    detail: "HPF 75 Hz (2-pole) · EQ +2 dB @ 2.3 kHz (Q=0.9) · RMS Comp −20 dBFS / 1.8:1 (12/190 ms, +1.5 dB) · Limiter −2 dBFS"
                )
                dspRow(
                    title: "Night",
                    detail: "HPF 70 Hz (2-pole) · EQ +1.5 dB @ 2.3 kHz (Q=0.9) · RMS Comp −26 dBFS / 3.2:1 (8/320 ms, +4 dB) · Limiter −4 dBFS"
                )
                dspRow(
                    title: "Voice Isolation (Neural RNNoise)",
                    detail: "48 kHz Resample · FFmpeg arnndn RNN (100% wet) · HPF 80 Hz · EQ +1.8 dB @ 2.3 kHz · RMS Comp −18 dBFS / 1.5:1 · Limiter −2 dBFS"
                )

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("Generated Dialogue Graph")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(ListeningGraphBuilder.ffmpegFilterGraph(for: ListeningProfile.dialogue) ?? "Unavailable")
                        .font(.system(size: 10.5, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))

                    Text("Generated Night Graph")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                    Text(ListeningGraphBuilder.ffmpegFilterGraph(for: ListeningProfile.night) ?? "Unavailable")
                        .font(.system(size: 10.5, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))

                    Text("Generated Voice Isolation Graph")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                    Text(ListeningGraphBuilder.ffmpegFilterGraph(for: ListeningProfile.voiceIsolation) ?? "Unavailable (missing model)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .padding(16)
        }
    }

    private func dspRow(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline.weight(.semibold))
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: - AI Summary Providers (Local Apple AI + BYOK Keychain Keys)

    private var aiProvidersTab: some View {
        AIProvidersSettingsPane()
    }

    // MARK: - Privacy

    private var privacyTab: some View {
        Form {
            Section("Zero-History Privacy (Always On)") {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .font(.title3)
                        .foregroundStyle(Color(red: 0.16, green: 0.68, blue: 0.45))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("No watch history is saved after closing Reprise")
                            .font(.subheadline.weight(.semibold))
                        Text("Reprise never records recent videos, filenames, bookmarks, or resume positions across launches. Speech boundaries, recent lines, and generated AI subtitles stay temporary and are wiped automatically on quit.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Temporary Caches") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Clear Temporary Caches")
                        Text("Immediately deletes temporary AI subtitle files, macOS recent documents, and any leftover history records. Any currently open video stays playable until closed.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Clear Now…", role: .destructive) {
                        showingClearConfirmation = true
                    }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(
            "Clear Reprise temporary caches?",
            isPresented: $showingClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear Now", role: .destructive) {
                Task { await controller.clearHistory() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Temporary AI subtitle files, macOS recent documents, and any leftover local records will be removed.")
        }
    }

    // MARK: - Capabilities & Diagnostics

    private var diagnosticsTab: some View {
        let caps = controller.snapshot.capabilities
        return Form {
            Section("Runtime Capabilities") {
                LabeledContent("libmpv Client API", value: caps.mpvClientAPIVersion)
                LabeledContent("mpv Build", value: caps.mpvVersion)
                LabeledContent("Render Backend", value: caps.renderBackend.displayName)
                LabeledContent("libass Subtitle Renderer", value: caps.hasLibass ? "Available" : "Missing")
                LabeledContent("VideoToolbox Decode", value: caps.hasVideoToolbox ? "Available" : "Software only")
                LabeledContent("Active Video Decoder", value: caps.activeDecoder ?? "Idle")
                LabeledContent("Dropped Frames", value: "\(caps.droppedFrames)")
                LabeledContent(
                    "FFmpeg Audio Filters",
                    value: caps.audioFiltersAvailable
                        ? "All 5 verified"
                        : "Missing: \(caps.missingAudioFilters.joined(separator: ", "))"
                )
                LabeledContent(
                    "Neural Speech Denoiser (RNNoise)",
                    value: caps.neuralDenoiserAvailable ? "Available (arnndn + bundled model)" : "Unavailable"
                )
                LabeledContent(
                    "Apple SpeechAnalyzer (On-Device AI)",
                    value: controller.isAppleSpeechSupported
                        ? "Available (\(controller.availableSpeechLocales.filter(\.isInstalled).count) installed / \(controller.availableSpeechLocales.count) supported locales)"
                        : "Requires macOS 26+"
                )
            }

            Section("Privacy-Safe Diagnostics") {
                HStack {
                    Text("Media paths and captions are redacted automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(didCopyDiagnostics ? "Copied" : "Copy Redacted Report") {
                        let report = controller.redactedDiagnosticsReport()
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(report, forType: .string)
                        didCopyDiagnostics = true
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            didCopyDiagnostics = false
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func prefBinding<Value>(_ keyPath: WritableKeyPath<UserPreferences, Value>) -> Binding<Value> {
        Binding(
            get: { controller.preferences[keyPath: keyPath] },
            set: { newValue in
                var next = controller.preferences
                next[keyPath: keyPath] = newValue
                controller.updatePreferences(next)
            }
        )
    }
}

/// Manages local Apple Intelligence status and Keychain-stored BYOK keys for OpenAI, Gemini, and Claude.
private struct AIProvidersSettingsPane: View {
    @State private var openAIKey: String = APIKeyStore.shared.load(for: .openAI) ?? ""
    @State private var geminiKey: String = APIKeyStore.shared.load(for: .gemini) ?? ""
    @State private var claudeKey: String = APIKeyStore.shared.load(for: .claude) ?? ""
    @State private var savedBanner: String?

    private let appleStatus = VideoSummarizer.appleIntelligenceAvailability()

    var body: some View {
        Form {
            Section("On-Device Apple Intelligence (Default)") {
                HStack(spacing: 8) {
                    Image(systemName: appleStatus.isAvailable ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(appleStatus.isAvailable ? Color(red: 0.16, green: 0.68, blue: 0.45) : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appleStatus.statusMessage)
                            .font(.subheadline.weight(.medium))
                        Text("Summarizes video transcripts 100% locally via Apple FoundationModels without uploading text.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Optional Cloud AI Keys (Stored in macOS Keychain)") {
                keyRow(provider: .openAI, value: $openAIKey)
                keyRow(provider: .gemini, value: $geminiKey)
                keyRow(provider: .claude, value: $claudeKey)

                if let savedBanner {
                    Text(savedBanner)
                        .font(.caption)
                        .foregroundStyle(Color(red: 0.16, green: 0.68, blue: 0.45))
                }

                Text("Keys are stored exclusively in your Login Keychain and are never written to UserDefaults or diagnostic logs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func keyRow(provider: CloudAIKeyProvider, value: Binding<String>) -> some View {
        HStack(spacing: 8) {
            Text(provider.displayName)
                .frame(width: 112, alignment: .leading)
            SecureField(provider.keyPlaceholder, text: value)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
            Button("Save") {
                if APIKeyStore.shared.save(apiKey: value.wrappedValue, for: provider) {
                    savedBanner = "\(provider.displayName) key updated in Keychain."
                }
            }
            .controlSize(.small)
            Button("Clear") {
                APIKeyStore.shared.delete(for: provider)
                value.wrappedValue = ""
                savedBanner = "\(provider.displayName) key removed from Keychain."
            }
            .controlSize(.small)
        }
    }
}
