import Listening
import PlaybackCore
import SwiftUI

/// Crisp bordered keycap badge (`R`, `A`) matching the Reprise UI mockups.
struct KeycapBadge: View {
    let key: String
    var foreground: Color = .primary
    var borderOpacity: Double = 0.35

    var body: some View {
        Text(key)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .foregroundStyle(foreground)
            .frame(minWidth: 20, minHeight: 20)
            .padding(.horizontal, 4)
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(foreground.opacity(borderOpacity), lineWidth: 1)
            )
    }
}

/// Interactive timeline scrubber with a thin marked replay interval (`start...anchor`).
struct RepriseSeekBar: View {
    let position: MediaTime
    let duration: MediaTime
    let isSeekable: Bool
    let replayInterval: (start: Double, end: Double)?
    let accentColor: Color
    let trackColor: Color
    let onSeek: (MediaTime) -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isDragging = false
    @State private var dragFraction: Double = 0

    private var displayedFraction: Double {
        if isDragging {
            return dragFraction
        }
        guard duration.microseconds > 0 else { return 0 }
        return max(0, min(1, Double(position.microseconds) / Double(duration.microseconds)))
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let knobSize: CGFloat = isDragging ? 14 : 12
            let trackHeight: CGFloat = contrast == .increased ? 5 : 4
            let knobX = displayedFraction * width

            ZStack(alignment: .leading) {
                // Full track background
                Capsule()
                    .fill(trackColor)
                    .frame(height: trackHeight)

                // Elapsed fill
                Capsule()
                    .fill(accentColor)
                    .frame(width: max(0, min(width, knobX)), height: trackHeight)

                // Thin marked replay interval (Page 3: "show Replaying · 0.85× and a thin marked interval")
                if let interval = replayInterval {
                    let startX = interval.start * width
                    let endX = interval.end * width
                    let spanWidth = max(4, endX - startX)
                    Capsule()
                        .fill(Color(red: 0.20, green: 0.83, blue: 0.60))
                        .frame(width: spanWidth, height: trackHeight + 2)
                        .offset(x: startX)
                }

                // Scrubber thumb
                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                    .frame(width: knobSize, height: knobSize)
                    .offset(x: max(0, min(width - knobSize, knobX - knobSize / 2)))
            }
            .frame(height: 22)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard isSeekable, duration.microseconds > 0 else { return }
                        isDragging = true
                        let frac = max(0, min(1, value.location.x / width))
                        dragFraction = frac
                    }
                    .onEnded { value in
                        guard isSeekable, duration.microseconds > 0 else {
                            isDragging = false
                            return
                        }
                        let frac = max(0, min(1, value.location.x / width))
                        isDragging = false
                        let targetUs = Int64((frac * Double(duration.microseconds)).rounded())
                        onSeek(MediaTime(microseconds: targetUs))
                    }
            )
        }
        .frame(height: 22)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Timeline")
        .accessibilityValue("\(position.displayTimestamp) of \(duration.displayTimestamp)")
        .accessibilityIdentifier("reprise.seekBar")
    }
}

/// Floating frosted dark transport pill matching UI Image 1 (`Night Train.mkv`).
struct FloatingTransportBar: View {
    @Bindable var controller: PlayerSessionController
    let onToggleFullscreen: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var snap: PlaybackSnapshot { controller.snapshot }
    private var isReplaying: Bool { snap.replayState.isActive }
    private let replayGreen = Color(red: 0.25, green: 0.86, blue: 0.62)

    var body: some View {
        VStack(spacing: 10) {
            // Subtle inline replay status directly above the transport, leaving caption space clear.
            if let plan = snap.replayState.activePlan, !snap.replayState.isRecoveryPaused {
                Text(plan.feedbackLabel)
                    .font(.system(size: 13.5, weight: .medium, design: .rounded))
                    .foregroundStyle(replayGreen)
                    .shadow(color: .black.opacity(0.75), radius: 4, y: 1)
                    .accessibilityLabel(plan.feedbackLabel)
                    .accessibilityIdentifier("reprise.replayFeedbackLabel")
            }

            // Frosted floating pill
            VStack(spacing: 10) {
                // Top row: current time, seek bar, total duration
                HStack(spacing: 12) {
                    Text(snap.position.displayTimestamp)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(minWidth: 46, alignment: .leading)

                    RepriseSeekBar(
                        position: snap.position,
                        duration: snap.duration,
                        isSeekable: snap.isSeekable,
                        replayInterval: snap.replayIntervalFractions,
                        accentColor: .white,
                        trackColor: .white.opacity(0.25),
                        onSeek: { controller.send(.seekAbsolute(target: $0)) }
                    )

                    Text(snap.duration.displayTimestamp)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.88))
                        .frame(minWidth: 52, alignment: .trailing)
                }

                // Bottom row: volume | transport + Replay line [R] | CC, Sound, Lines, Fullscreen
                HStack(spacing: 14) {
                    // Left: Volume
                    HStack(spacing: 8) {
                        Button {
                            controller.send(.toggleMute)
                        } label: {
                            Image(systemName: volumeSymbolName(volume: snap.volume, muted: snap.isMuted))
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.white.opacity(0.9))
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain)
                        .help(snap.isMuted ? "Unmute" : "Mute")
                        .accessibilityLabel(snap.isMuted ? "Unmute" : "Mute")

                        Slider(
                            value: Binding(
                                get: { snap.isMuted ? 0 : snap.volume },
                                set: { controller.send(.setVolume($0)) }
                            ),
                            in: 0...1
                        )
                        .controlSize(.small)
                        .tint(.white)
                        .frame(width: 78)
                        .accessibilityLabel("Volume")
                        .accessibilityValue("\(Int((snap.isMuted ? 0 : snap.volume) * 100)) percent")
                    }

                    Spacer(minLength: 8)

                    // Center: -5s, Play/Pause, +5s, Replay line [R]
                    HStack(spacing: 16) {
                        Button {
                            controller.send(.seekRelative(delta: MediaTime(seconds: -5)))
                        } label: {
                            Image(systemName: "gobackward.5")
                                .font(.system(size: 16, weight: .regular))
                                .foregroundStyle(.white.opacity(0.92))
                        }
                        .buttonStyle(.plain)
                        .help("Rewind 5 seconds (←)")
                        .accessibilityLabel("Rewind 5 seconds")

                        Button {
                            controller.send(.togglePlayPause)
                        } label: {
                            Image(systemName: snap.isPaused ? "play.fill" : "pause.fill")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                        }
                        .buttonStyle(.plain)
                        .help(snap.isPaused ? "Play (Space)" : "Pause (Space)")
                        .accessibilityLabel(snap.isPaused ? "Play" : "Pause")
                        .accessibilityIdentifier("reprise.playPauseButton")

                        Button {
                            controller.send(.seekRelative(delta: MediaTime(seconds: 5)))
                        } label: {
                            Image(systemName: "goforward.5")
                                .font(.system(size: 16, weight: .regular))
                                .foregroundStyle(.white.opacity(0.92))
                        }
                        .buttonStyle(.plain)
                        .help("Forward 5 seconds (→)")
                        .accessibilityLabel("Forward 5 seconds")

                        Button {
                            controller.send(.replayLine(isKeyRepeat: false))
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.counterclockwise")
                                    .font(.system(size: 13, weight: .semibold))
                                Text("Replay line")
                                    .font(.system(size: 13, weight: .medium))
                                KeycapBadge(
                                    key: "R",
                                    foreground: isReplaying ? replayGreen : .white.opacity(0.88),
                                    borderOpacity: isReplaying ? 0.65 : 0.35
                                )
                            }
                            .foregroundStyle(isReplaying ? replayGreen : .white.opacity(0.92))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!snap.isSeekable)
                        .help("Replay line (R)")
                        .accessibilityLabel("Replay line")
                        .accessibilityValue(isReplaying ? "Replaying" : "Ready")
                        .accessibilityIdentifier("reprise.replayLineButton")
                    }

                    Spacer(minLength: 8)

                    // Right: Audio/Sound menu, Video GPU menu, CC menu, Recent Lines toggle, Fullscreen
                    HStack(spacing: 12) {
                        SoundProfileMenuButton(controller: controller, tint: .white.opacity(0.9))
                        VideoPresetMenuButton(controller: controller, tint: .white.opacity(0.9))
                        CaptionMenuButton(controller: controller, tint: .white.opacity(0.9), boxedCC: true)

                        Button {
                            controller.toggleRecentLinesSidebar()
                        } label: {
                            Image(systemName: "sidebar.right")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(controller.isRecentLinesSidebarOpen ? replayGreen : .white.opacity(0.88))
                        }
                        .buttonStyle(.plain)
                        .help("Toggle Recent Lines")
                        .accessibilityLabel("Recent lines panel")

                        Button(action: onToggleFullscreen) {
                            Image(systemName: "viewfinder")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.white.opacity(0.9))
                        }
                        .buttonStyle(.plain)
                        .help("Toggle Full Screen (⌃⌘F)")
                        .accessibilityLabel("Full Screen")
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(reduceTransparency ? Color.black.opacity(0.92) : Color.black.opacity(0.56))
                    .background(
                        reduceTransparency
                            ? AnyShapeStyle(Color.clear)
                            : AnyShapeStyle(.ultraThinMaterial.opacity(0.55)),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
            }
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(contrast == .increased ? 0.45 : 0.16), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.42), radius: 18, y: 8)
            .frame(maxWidth: 740)
        }
        .onHover { hovering in
            controller.isHoveringControls = hovering
            controller.scheduleControlsHideIfAppropriate()
        }
    }
}

/// Clean docked transport bar matching UI Image 2 (`Above the Clouds.mp4`) when the Recent Lines sidebar is open.
struct DockedTransportBar: View {
    @Bindable var controller: PlayerSessionController
    let onToggleFullscreen: () -> Void

    private var snap: PlaybackSnapshot { controller.snapshot }

    var body: some View {
        VStack(spacing: 8) {
            // Seek row
            HStack(spacing: 12) {
                Text(snap.position.displayTimestamp)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, alignment: .leading)

                RepriseSeekBar(
                    position: snap.position,
                    duration: snap.duration,
                    isSeekable: snap.isSeekable,
                    replayInterval: snap.replayIntervalFractions,
                    accentColor: .accentColor,
                    trackColor: Color.primary.opacity(0.14),
                    onSeek: { controller.send(.seekAbsolute(target: $0)) }
                )

                Text(snap.duration.displayTimestamp)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 48, alignment: .trailing)
            }

            // Bottom control row
            HStack(spacing: 14) {
                // Volume
                HStack(spacing: 8) {
                    Button {
                        controller.send(.toggleMute)
                    } label: {
                        Image(systemName: volumeSymbolName(volume: snap.volume, muted: snap.isMuted))
                            .font(.system(size: 14, weight: .medium))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(snap.isMuted ? "Unmute" : "Mute")

                    Slider(
                        value: Binding(
                            get: { snap.isMuted ? 0 : snap.volume },
                            set: { controller.send(.setVolume($0)) }
                        ),
                        in: 0...1
                    )
                    .controlSize(.small)
                    .frame(width: 90)
                    .accessibilityLabel("Volume")
                }

                Spacer()

                // Transport buttons
                HStack(spacing: 20) {
                    Button {
                        controller.send(.seekRelative(delta: MediaTime(seconds: -5)))
                    } label: {
                        Image(systemName: "gobackward.5")
                            .font(.system(size: 17))
                    }
                    .buttonStyle(.plain)
                    .help("Rewind 5 seconds (←)")
                    .accessibilityLabel("Rewind 5 seconds")

                    Button {
                        controller.send(.togglePlayPause)
                    } label: {
                        Image(systemName: snap.isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 21, weight: .semibold))
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .help(snap.isPaused ? "Play (Space)" : "Pause (Space)")
                    .accessibilityLabel(snap.isPaused ? "Play" : "Pause")

                    Button {
                        controller.send(.seekRelative(delta: MediaTime(seconds: 5)))
                    } label: {
                        Image(systemName: "goforward.5")
                            .font(.system(size: 17))
                    }
                    .buttonStyle(.plain)
                    .help("Forward 5 seconds (→)")
                    .accessibilityLabel("Forward 5 seconds")
                }

                Spacer()

                // Right cluster: speed menu badge, captions, fullscreen
                HStack(spacing: 12) {
                    Menu {
                        ForEach([0.75, 0.85, 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                            Button {
                                controller.send(.setSpeed(rate))
                            } label: {
                                if abs(snap.userSpeed - rate) < 0.01 {
                                    Label("\(ReplayPlan.formatSpeed(rate))×", systemImage: "checkmark")
                                } else {
                                    Text("\(ReplayPlan.formatSpeed(rate))×")
                                }
                            }
                        }
                    } label: {
                        Text("\(ReplayPlan.formatSpeed(snap.effectiveSpeed))×")
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.22), lineWidth: 1)
                            )
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel("Playback Speed")
                    .accessibilityValue("\(ReplayPlan.formatSpeed(snap.effectiveSpeed)) times")

                    CaptionMenuButton(controller: controller, tint: .primary, boxedCC: false)

                    Button(action: onToggleFullscreen) {
                        Image(systemName: "viewfinder")
                            .font(.system(size: 15))
                    }
                    .buttonStyle(.plain)
                    .help("Toggle Full Screen (⌃⌘F)")
                    .accessibilityLabel("Full Screen")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

/// Captions menu button allowing single-action mode switching, subtitle track selection, and adding external SRT/VTT/ASS.
struct CaptionMenuButton: View {
    @Bindable var controller: PlayerSessionController
    let tint: Color
    let boxedCC: Bool

    private var snap: PlaybackSnapshot { controller.snapshot }

    var body: some View {
        Menu {
            Section("Caption Mode (C)") {
                ForEach(CaptionMode.allCases, id: \.self) { mode in
                    Button {
                        controller.send(.setCaptionMode(mode))
                    } label: {
                        if snap.captionMode == mode {
                            Label(mode.displayName, systemImage: "checkmark")
                        } else {
                            Text(mode.displayName)
                        }
                    }
                }
            }

            Divider()

            Section("Subtitle Track") {
                Button {
                    controller.send(.selectSubtitleTrack(id: nil))
                } label: {
                    if snap.selectedSubtitleTrack == nil {
                        Label("None", systemImage: "checkmark")
                    } else {
                        Text("None")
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
            }

            Divider()

            Button("Add Subtitles…") {
                controller.presentAddSubtitlePanel()
            }

            Divider()

            Section("On-Device Apple AI Subtitles") {
                if controller.aiSubtitleState.isRunning {
                    Button("Cancel AI Subtitle Generation") {
                        controller.cancelAISubtitleGeneration()
                    }
                } else {
                    Button("Generate Subtitles (Choose Language)…") {
                        controller.presentAISubtitleLanguagePicker()
                    }
                    .disabled(!controller.isAppleSpeechSupported || snap.selectedAudioTrack == nil)

                    Button("Generate Subtitles (Auto · On-Device)") {
                        controller.generateAISubtitles(localeIdentifier: nil)
                    }
                    .disabled(!controller.isAppleSpeechSupported || snap.selectedAudioTrack == nil)
                }

                if controller.aiSubtitleState.generatedSRTURL != nil {
                    Button("Export AI Subtitles (.srt)…") {
                        controller.exportGeneratedSRT()
                    }
                }
            }
        } label: {
            if boxedCC {
                Text("CC")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(snap.captionMode == .off ? tint.opacity(0.55) : tint)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2.5)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(
                                snap.captionMode == .off ? tint.opacity(0.4) : tint.opacity(0.85),
                                lineWidth: 1.2
                            )
                    )
            } else {
                Image(systemName: snap.captionMode == .off ? "captions.bubble" : "captions.bubble.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(tint)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Captions: \(snap.captionMode.displayName) (C)")
        .accessibilityLabel("Captions")
        .accessibilityValue(snap.captionMode.displayName)
        .accessibilityIdentifier("reprise.captionsButton")
    }
}

/// Sound & Audio Tracks menu button.
struct SoundProfileMenuButton: View {
    @Bindable var controller: PlayerSessionController
    let tint: Color

    private var snap: PlaybackSnapshot { controller.snapshot }

    var body: some View {
        Menu {
            Section("Listening Mode") {
                ForEach(ListeningProfile.allCases, id: \.self) { profile in
                    Button {
                        controller.send(.setListeningProfile(profile))
                    } label: {
                        if snap.effectiveProfile == profile {
                            Label("\(profile.displayName) — \(profile.shortDescription)", systemImage: "checkmark")
                        } else {
                            Text("\(profile.displayName) — \(profile.shortDescription)")
                        }
                    }
                    .disabled(
                        (profile.isEnhanced && !snap.capabilities.audioFiltersAvailable) ||
                        (profile.requiresNeuralDenoiser && !snap.capabilities.neuralDenoiserAvailable)
                    )
                }

                Button("Compare Sound (A)") {
                    controller.send(.compareSound)
                }
                .disabled(!snap.capabilities.audioFiltersAvailable)
            }

            Divider()

            Button(controller.isExpandedSoundPanelOpen ? "Hide Expanded Sound Panel" : "Show Expanded Sound Panel") {
                controller.toggleExpandedSoundPanel()
            }

            if !snap.audioTracks.isEmpty {
                Divider()
                Section("Audio Track") {
                    ForEach(snap.audioTracks) { track in
                        Button {
                            controller.send(.selectAudioTrack(id: track.id))
                        } label: {
                            if snap.selectedAudioTrack?.id == track.id {
                                Label(track.displayLabel, systemImage: "checkmark")
                            } else {
                                Text(track.displayLabel)
                            }
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "waveform")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(snap.effectiveProfile.isEnhanced ? Color(red: 0.96, green: 0.74, blue: 0.22) : tint)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Sound: \(snap.effectiveProfile.displayName) (A to compare)")
        .accessibilityLabel("Audio and Listening Mode")
        .accessibilityValue(snap.effectiveProfile.displayName)
        .accessibilityIdentifier("reprise.soundMenuButton")
    }
}

/// Lightweight GPU video enhancement menu button (Original / Crisp / Cinema).
struct VideoPresetMenuButton: View {
    @Bindable var controller: PlayerSessionController
    let tint: Color

    private var snap: PlaybackSnapshot { controller.snapshot }

    var body: some View {
        Menu {
            Section("Video Enhancement (GPU)") {
                ForEach(VideoPreset.allCases, id: \.self) { preset in
                    Button {
                        controller.send(.setVideoPreset(preset))
                    } label: {
                        if snap.videoPreset == preset {
                            Label("\(preset.displayName) — \(preset.shortDescription)", systemImage: "checkmark")
                        } else {
                            Text("\(preset.displayName) — \(preset.shortDescription)")
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "sparkles.tv")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(snap.videoPreset.isEnhanced ? Color(red: 0.25, green: 0.86, blue: 0.62) : tint)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Video Enhancement: \(snap.videoPreset.displayName)")
        .accessibilityLabel("Video Enhancement")
        .accessibilityValue(snap.videoPreset.displayName)
        .accessibilityIdentifier("reprise.videoPresetMenuButton")
    }
}

func volumeSymbolName(volume: Double, muted: Bool) -> String {
    if muted || volume <= 0.001 { return "speaker.slash.fill" }
    if volume < 0.35 { return "speaker.wave.1.fill" }
    if volume < 0.72 { return "speaker.wave.2.fill" }
    return "speaker.wave.3.fill"
}
