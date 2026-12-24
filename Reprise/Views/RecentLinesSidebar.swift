import PlaybackCore
import SwiftUI

/// Optional, closeable "Recent lines" inspector sidebar matching UI Image 2 (`Above the Clouds.mp4`).
/// Strictly bounded to 280 pt with an opaque adaptive surface so video never bleeds through and
/// long subtitle track names never overflow or break the layout.
struct RecentLinesSidebar: View {
    @Bindable var controller: PlayerSessionController

    private var snap: PlaybackSnapshot { controller.snapshot }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header: "Recent lines" + close button
            HStack(alignment: .center, spacing: 8) {
                Text("Recent lines")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                Button {
                    controller.isRecentLinesSidebarOpen = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.06), in: Circle())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close Recent Lines")
                .accessibilityLabel("Close recent lines panel")
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 8)

            // Subtitle track selector dropdown (strictly bounded, never overflows width!)
            HStack(spacing: 8) {
                Menu {
                    Button {
                        controller.send(.selectSubtitleTrack(id: nil))
                    } label: {
                        if snap.selectedSubtitleTrack == nil {
                            Label("Off", systemImage: "checkmark")
                        } else {
                            Text("Off")
                        }
                    }

                    ForEach(snap.subtitleTracks) { track in
                        Button {
                            controller.send(.selectSubtitleTrack(id: track.id))
                        } label: {
                            if snap.selectedSubtitleTrack?.id == track.id {
                                Label(track.displayLabel, systemImage: "checkmark")
                            } else {
                                Text(track.displayLabel)
                            }
                        }
                    }

                    Divider()

                    Button("Add Subtitles…") {
                        controller.presentAddSubtitlePanel()
                    }

                    if controller.isAppleSpeechSupported {
                        Button("Generate AI Subtitles…") {
                            controller.presentAISubtitleLanguagePicker()
                        }
                        .disabled(snap.selectedAudioTrack == nil || controller.aiSubtitleState.isRunning)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(cleanSubtitleTrackLabel)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.82))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .menuStyle(.borderlessButton)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Subtitle track")
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            Divider()

            // Observed cue list (RAM only, observed text cues only)
            if snap.observedCues.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text(emptyStateTitle)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(emptyStateSubtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if controller.isAppleSpeechSupported, snap.selectedAudioTrack != nil {
                        Divider()
                            .padding(.vertical, 4)

                        if controller.aiSubtitleState.isRunning {
                            aiSidebarProgressView
                        } else {
                            Button {
                                controller.presentAISubtitleLanguagePicker()
                            } label: {
                                Label("Generate AI Subtitles…", systemImage: "sparkles")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                            .help("Choose a language and transcribe locally with Apple SpeechAnalyzer")
                            .accessibilityIdentifier("reprise.sidebarGenerateAISubtitles")
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(snap.observedCues) { cue in
                                let isHighlighted = isMostRecentOrActive(cue: cue)
                                Button {
                                    controller.send(.replayObservedCue(cue))
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(cue.start.displayTimestamp)
                                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                            .foregroundStyle(.secondary)

                                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                                            if isHighlighted {
                                                Image(systemName: "waveform")
                                                    .font(.system(size: 12, weight: .semibold))
                                                    .foregroundStyle(Color.accentColor)
                                            }
                                            Text(cue.plainText)
                                                .font(.system(size: 14, weight: isHighlighted ? .semibold : .regular))
                                                .foregroundStyle(.primary)
                                                .multilineTextAlignment(.leading)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .background(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(isHighlighted ? Color.accentColor.opacity(0.16) : Color.clear)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(cue.id)
                                .accessibilityLabel("\(cue.start.displayTimestamp), \(cue.plainText)")
                                .accessibilityHint("Click to replay this line")

                                if !isHighlighted {
                                    Divider()
                                        .padding(.horizontal, 12)
                                }
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 10)
                    }
                    .onChange(of: snap.observedCues.last?.id) { _, lastID in
                        if let lastID {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }

            // Avoid duplicate overlapping Replay buttons when ExpandedSoundPanel is also open.
            if !controller.isExpandedSoundPanelOpen {
                Divider()

                Button {
                    controller.send(.replayLine(isKeyRepeat: false))
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Replay line")
                            .font(.system(size: 14, weight: .semibold))
                        Spacer()
                        KeycapBadge(key: "R", foreground: .white, borderOpacity: 0.55)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.accentColor)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!snap.isSeekable)
                .padding(14)
                .help("Replay line (R)")
                .accessibilityLabel("Replay line")
                .accessibilityIdentifier("reprise.sidebarReplayButton")
            }
        }
        .frame(width: 280, alignment: .leading)
        .frame(maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipped()
        .overlay(alignment: .leading) { Divider() }
    }

    private var cleanSubtitleTrackLabel: String {
        guard let sub = snap.selectedSubtitleTrack else { return "No subtitle track" }
        let label = sub.shortLanguageLabel
        // Guard against legacy long hash filenames ever appearing raw in the dropdown.
        if label.count > 36 {
            return String(label.prefix(33)) + "…"
        }
        return label
    }

    @ViewBuilder
    private var aiSidebarProgressView: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch controller.aiSubtitleState {
            case .preparingModel(let localeName, let frac):
                Text("Preparing Apple Speech (\(localeName))…")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                if let frac {
                    ProgressView(value: frac)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            case .transcribing(let localeName, let frac, let count):
                Text("Transcribing (\(localeName)) · \(Int((frac * 100).rounded()))%")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                ProgressView(value: frac)
                if count > 0 {
                    Text("\(count) phrases recognized on-device")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            default:
                EmptyView()
            }
            Button("Cancel") {
                controller.cancelAISubtitleGeneration()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private func isMostRecentOrActive(cue: SubtitleCue) -> Bool {
        if let end = cue.end {
            if snap.position >= cue.start && snap.position <= end {
                return true
            }
        }
        return cue.id == snap.observedCues.last?.id
    }

    private var emptyStateTitle: String {
        if snap.captionMode == .off {
            return "Captions are off"
        }
        if let sub = snap.selectedSubtitleTrack, sub.isBitmap {
            return "Bitmap subtitle track"
        }
        if snap.selectedSubtitleTrack == nil {
            return "No text captions selected"
        }
        return "Waiting for dialogue cues"
    }

    private var emptyStateSubtitle: String {
        if snap.captionMode == .off {
            return "Switch Captions to On Replay or Always to collect recent lines here. Replay still uses voice activity or timed rewind."
        }
        if let sub = snap.selectedSubtitleTrack, sub.isBitmap {
            return "Bitmap tracks render on video, while Replay uses local voice activity or timed rewind."
        }
        return "Observed text cues from the active track appear here as the video plays, or generate offline AI subtitles below."
    }
}
