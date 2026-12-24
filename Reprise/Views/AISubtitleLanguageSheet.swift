import SpeechIndex
import SwiftUI

/// Searchable on-device Apple SpeechAnalyzer language picker sheet.
/// Replaces nested hover submenus inside the floating HUD so users can reliably choose
/// any supported language (e.g., Chinese, English, German, Japanese) even during active playback.
struct AISubtitleLanguageSheet: View {
    @Bindable var controller: PlayerSessionController
    @Environment(\.dismiss) private var dismiss

    @State private var searchText: String = ""
    @State private var selectedIdentifier: String = ""
    @State private var isRefreshingLocales: Bool = false

    private var filteredLocales: [SpeechLocaleOption] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return controller.availableSpeechLocales }
        return controller.availableSpeechLocales.filter { option in
            option.displayName.lowercased().contains(query) ||
            option.identifier.lowercased().contains(query)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color(red: 0.20, green: 0.78, blue: 0.56))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Generate AI Subtitles")
                        .font(.system(size: 16, weight: .bold))
                    Text("Runs 100% on-device using Apple SpeechAnalyzer. Choose the spoken language of this video.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            // Search box
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search language (e.g. Chinese, English, German, Japanese)…", text: $searchText)
                    .textFieldStyle(.plain)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            // Language list
            if isRefreshingLocales && controller.availableSpeechLocales.isEmpty {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Loading available on-device Apple Speech languages…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredLocales.isEmpty {
                VStack(spacing: 6) {
                    Text(controller.availableSpeechLocales.isEmpty
                         ? "No Apple SpeechAnalyzer languages available on this Mac."
                         : "No languages match “\(searchText)”.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredLocales, selection: $selectedIdentifier) { option in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.displayName)
                                .font(.system(size: 13.5, weight: selectedIdentifier == option.identifier ? .semibold : .regular))
                            Text(option.identifier)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if option.isInstalled {
                            Label("On-Device Ready", systemImage: "checkmark.circle.fill")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Color(red: 0.16, green: 0.68, blue: 0.45))
                        } else {
                            Label("Download on Mac", systemImage: "arrow.down.circle")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        selectedIdentifier = option.identifier
                    }
                    .tag(option.identifier)
                }
                .listStyle(.inset)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                )
            }

            // Neural pre-denoising option for noisy video tracks
            Toggle(
                isOn: Binding(
                    get: { controller.preferences.denoiseBeforeAITranscription },
                    set: { newVal in
                        var next = controller.preferences
                        next.denoiseBeforeAITranscription = newVal
                        controller.updatePreferences(next)
                    }
                )
            ) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Pre-denoise speech with RNNoise before transcribing")
                        .font(.system(size: 12.5, weight: .medium))
                    Text("Cleans background noise on-device before Apple SpeechAnalyzer for better accuracy on noisy clips.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.checkbox)
            .disabled(!controller.snapshot.capabilities.neuralDenoiserAvailable)

            // Footer actions
            HStack {
                if let track = controller.snapshot.selectedAudioTrack {
                    Text("Audio track: \(track.displayLabel)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    let chosen = selectedIdentifier.isEmpty ? nil : selectedIdentifier
                    dismiss()
                    controller.generateAISubtitles(localeIdentifier: chosen)
                } label: {
                    Label("Generate Subtitles", systemImage: "sparkles")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(selectedIdentifier.isEmpty && controller.availableSpeechLocales.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 480, height: 420)
        .task {
            isRefreshingLocales = true
            await controller.refreshAvailableSpeechLocales()
            isRefreshingLocales = false

            if selectedIdentifier.isEmpty {
                if let last = controller.lastAISubtitleLocaleIdentifier,
                   controller.availableSpeechLocales.contains(where: { $0.identifier == last }) {
                    selectedIdentifier = last
                } else {
                    let rec = await AppleAISubtitleTranscriber.recommendedLocale(
                        forAudioLanguage: controller.snapshot.selectedAudioTrack?.language
                    )
                    let recID = rec.identifier(.bcp47)
                    if let match = controller.availableSpeechLocales.first(where: { $0.identifier.caseInsensitiveCompare(recID) == .orderedSame }) {
                        selectedIdentifier = match.identifier
                    } else if let first = controller.availableSpeechLocales.first {
                        selectedIdentifier = first.identifier
                    }
                }
            }
        }
    }
}
