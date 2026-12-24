import PlaybackCore
import SwiftUI

/// Docked Expanded Sound Panel matching UI Image 3 (`Midnight Radio.mov`):
/// - Top transport row with amber-accented seek bar
/// - Interactive recent-audio waveform: click anywhere to seek, or drag across a speech burst to replay that exact range!
/// - Segmented `Original` | `Dialogue` | `Night` listening mode selector, `Compare [A]`, and `Replay line [R]`
struct ExpandedSoundPanel: View {
    @Bindable var controller: PlayerSessionController
    let onToggleFullscreen: () -> Void

    private var snap: PlaybackSnapshot { controller.snapshot }
    private let amber = Color(red: 0.96, green: 0.74, blue: 0.16)
    private let panelBG = Color(red: 0.08, green: 0.085, blue: 0.095)

    var body: some View {
        VStack(spacing: 12) {
            // Row 1: Compact dark transport
            HStack(spacing: 12) {
                Button {
                    controller.send(.togglePlayPause)
                } label: {
                    Image(systemName: snap.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help(snap.isPaused ? "Play (Space)" : "Pause (Space)")
                .accessibilityLabel(snap.isPaused ? "Play" : "Pause")

                Text(snap.position.displayTimestamp)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(minWidth: 44, alignment: .leading)

                RepriseSeekBar(
                    position: snap.position,
                    duration: snap.duration,
                    isSeekable: snap.isSeekable,
                    replayInterval: snap.replayIntervalFractions,
                    accentColor: amber,
                    trackColor: .white.opacity(0.2),
                    onSeek: { controller.send(.seekAbsolute(target: $0)) }
                )

                Text(snap.duration.displayTimestamp)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(minWidth: 48, alignment: .trailing)

                Button {
                    controller.send(.toggleMute)
                } label: {
                    Image(systemName: volumeSymbolName(volume: snap.volume, muted: snap.isMuted))
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.9))
                }
                .buttonStyle(.plain)
                .help(snap.isMuted ? "Unmute" : "Mute")

                VideoPresetMenuButton(controller: controller, tint: .white.opacity(0.9))

                CaptionMenuButton(controller: controller, tint: .white.opacity(0.9), boxedCC: true)

                Button(action: onToggleFullscreen) {
                    Image(systemName: "viewfinder")
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.9))
                }
                .buttonStyle(.plain)
                .help("Toggle Full Screen (⌃⌘F)")
            }

            // Row 2: Interactive recent-audio waveform (click to seek, drag across speech to replay!)
            InteractiveAudioWaveformView(
                evidence: snap.speechEvidence,
                currentPosition: snap.position,
                duration: snap.duration,
                isSeekable: snap.isSeekable,
                activeReplayPlan: snap.replayState.activePlan,
                highlightColor: amber,
                onSeek: { target in
                    controller.send(.seekAbsolute(target: target))
                },
                onReplayRange: { start, end in
                    controller.send(.replayRange(start: start, end: end))
                }
            )
            .frame(height: 70)

            // Row 3: Listening modes (Original | Dialogue | Night), Compare [A], Replay line [R]
            HStack(spacing: 12) {
                // Segmented listening mode selector
                HStack(spacing: 2) {
                    listeningModeSegment(.original, icon: "waveform")
                    listeningModeSegment(.dialogue, icon: "bubble.left")
                    listeningModeSegment(.night, icon: "moon.fill")
                    listeningModeSegment(.voiceIsolation, icon: "person.wave.2.fill")
                }
                .padding(3)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                )

                // Compare [A] button
                Button {
                    controller.send(.compareSound)
                } label: {
                    HStack(spacing: 7) {
                        Text("Compare")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                        KeycapBadge(key: "A", foreground: .white.opacity(0.85), borderOpacity: 0.35)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!snap.capabilities.audioFiltersAvailable)
                .help("Compare Original and \(snap.lastEnhancedProfile.displayName) (A)")
                .accessibilityLabel("Compare sound")
                .accessibilityValue(snap.effectiveProfile.displayName)
                .accessibilityIdentifier("reprise.compareSoundButton")

                if let plan = snap.replayState.activePlan {
                    Text(plan.feedbackLabel)
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(amber)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                // Prominent amber Replay line [R] button (matching UI Image 3)
                Button {
                    controller.send(.replayLine(isKeyRepeat: false))
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text("Replay line")
                            .font(.system(size: 13.5, weight: .semibold))
                        KeycapBadge(key: "R", foreground: .black.opacity(0.85), borderOpacity: 0.32)
                    }
                    .foregroundStyle(.black.opacity(0.92))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(amber)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!snap.isSeekable)
                .help("Replay line (R)")
                .accessibilityLabel("Replay line")
                .accessibilityIdentifier("reprise.soundPanelReplayButton")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(panelBG)
        .clipped()
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.white.opacity(0.1))
                .frame(height: 1)
        }
    }

    @ViewBuilder
    private func listeningModeSegment(_ profile: ListeningProfile, icon: String) -> some View {
        let isSelected = snap.effectiveProfile == profile
        let isDisabled = (profile.isEnhanced && !snap.capabilities.audioFiltersAvailable) ||
            (profile.requiresNeuralDenoiser && !snap.capabilities.neuralDenoiserAvailable)

        Button {
            controller.send(.setListeningProfile(profile))
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .medium))
                Text(profile.compactName)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
            }
            .foregroundStyle(isSelected ? .black.opacity(0.92) : .white.opacity(isDisabled ? 0.35 : 0.85))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(isSelected ? amber : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help("\(profile.displayName): \(profile.shortDescription)")
        .accessibilityLabel("\(profile.displayName) listening mode")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("reprise.profile.\(profile.rawValue)")
    }
}

/// Interactive recent-audio time-domain waveform:
/// - Displays the ~25-second moving window around the playhead with a live white playhead needle.
/// - Hover shows an exact timestamp hairline.
/// - Single click seeks directly to that moment.
/// - Dragging horizontally selects a custom speech burst and replays that exact range at 0.85×.
struct InteractiveAudioWaveformView: View {
    let evidence: SpeechEvidenceSnapshot
    let currentPosition: MediaTime
    let duration: MediaTime
    let isSeekable: Bool
    let activeReplayPlan: ReplayPlan?
    let highlightColor: Color
    let onSeek: (MediaTime) -> Void
    let onReplayRange: (MediaTime, MediaTime) -> Void

    @State private var hoverFraction: Double?
    @State private var dragStartFraction: Double?
    @State private var dragCurrentFraction: Double?

    private var windowRangeUs: (start: Int64, total: Int64) {
        let total = Int64(evidence.waveformPeaks.count) * evidence.waveformBucketDuration.microseconds
        if total > 0 {
            return (evidence.waveformWindowStart.microseconds, total)
        }
        // Fallback window around playhead when waveform is still filling
        let start = max(0, currentPosition.microseconds - 20_000_000)
        return (start, 25_000_000)
    }

    private func time(forFraction frac: Double) -> MediaTime {
        let (startUs, totalUs) = windowRangeUs
        let clamped = max(0.0, min(1.0, frac))
        let targetUs = startUs + Int64((clamped * Double(totalUs)).rounded())
        let maxUs = duration.microseconds > 0 ? duration.microseconds : Int64.max
        return MediaTime(microseconds: max(0, min(maxUs, targetUs)))
    }

    private var playheadFraction: Double? {
        let (startUs, totalUs) = windowRangeUs
        guard totalUs > 0 else { return nil }
        let frac = Double(currentPosition.microseconds - startUs) / Double(totalUs)
        guard frac >= 0 && frac <= 1 else { return nil }
        return frac
    }

    private var activeDragRange: ClosedRange<Double>? {
        guard let a = dragStartFraction, let b = dragCurrentFraction else { return nil }
        return min(a, b)...max(a, b)
    }

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let height = max(1, geo.size.height)

                ZStack(alignment: .topLeading) {
                    Canvas { context, size in
                        let barCount = 120
                        let spacing = size.width / CGFloat(barCount)
                        let barWidth = max(1.5, spacing * 0.48)
                        let midY = size.height / 2
                        let maxHalfHeight = (size.height - 10) / 2

                        let peaks = resampledPeaks(targetCount: barCount)
                        let highlightRange = activeDragRange ?? computePassiveHighlightRange()

                        // Highlighted bracket (user drag selection OR active replay / latest speech span)
                        if let range = highlightRange {
                            let x0 = max(0, min(size.width, range.lowerBound * size.width))
                            let x1 = max(x0 + 4, min(size.width, range.upperBound * size.width))
                            let rect = CGRect(x: x0, y: 2, width: x1 - x0, height: size.height - 4)
                            context.fill(
                                Path(rect),
                                with: .color(highlightColor.opacity(activeDragRange != nil ? 0.24 : 0.14))
                            )

                            var leftEdge = Path()
                            leftEdge.move(to: CGPoint(x: x0, y: 2))
                            leftEdge.addLine(to: CGPoint(x: x0, y: size.height - 2))
                            context.stroke(leftEdge, with: .color(highlightColor.opacity(0.9)), lineWidth: 1.5)

                            var rightEdge = Path()
                            rightEdge.move(to: CGPoint(x: x1, y: 2))
                            rightEdge.addLine(to: CGPoint(x: x1, y: size.height - 2))
                            context.stroke(rightEdge, with: .color(highlightColor.opacity(0.9)), lineWidth: 1.5)
                        }

                        // Amplitude bars
                        for i in 0..<barCount {
                            let frac = (CGFloat(i) + 0.5) / CGFloat(barCount)
                            let x = frac * size.width - barWidth / 2
                            let amplitude = CGFloat(peaks[i])
                            let halfHeight = max(1.2, amplitude * maxHalfHeight)
                            let barRect = CGRect(
                                x: x,
                                y: midY - halfHeight,
                                width: barWidth,
                                height: halfHeight * 2
                            )

                            let isHighlighted = highlightRange.map { $0.contains(Double(frac)) } ?? false
                            let color: Color = isHighlighted
                                ? highlightColor
                                : Color.white.opacity(amplitude > 0.08 ? 0.58 : 0.22)
                            context.fill(Path(roundedRect: barRect, cornerRadius: barWidth / 2), with: .color(color))
                        }

                        // Live playhead needle
                        if let ph = playheadFraction {
                            let px = ph * size.width
                            var needle = Path()
                            needle.move(to: CGPoint(x: px, y: 0))
                            needle.addLine(to: CGPoint(x: px, y: size.height))
                            context.stroke(needle, with: .color(.white.opacity(0.95)), lineWidth: 1.6)
                        }

                        // Hover scrub hairline
                        if let hover = hoverFraction, activeDragRange == nil {
                            let hx = hover * size.width
                            var line = Path()
                            line.move(to: CGPoint(x: hx, y: 0))
                            line.addLine(to: CGPoint(x: hx, y: size.height))
                            context.stroke(line, with: .color(.white.opacity(0.45)), lineWidth: 1)
                        }
                    }
                    .frame(width: width, height: height)

                    // Floating live readout pill while hovering or dragging
                    if let drag = activeDragRange {
                        let startT = time(forFraction: drag.lowerBound)
                        let endT = time(forFraction: drag.upperBound)
                        let durSec = max(0, (endT - startT).seconds)
                        let midX = ((drag.lowerBound + drag.upperBound) * 0.5) * width
                        Text("\(startT.displayTimestamp) → \(endT.displayTimestamp) (\(String(format: "%.1fs", durSec)))")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(highlightColor, in: Capsule())
                            .position(x: max(76, min(width - 76, midX)), y: 11)
                            .allowsHitTesting(false)
                    } else if let hover = hoverFraction {
                        let hoverT = time(forFraction: hover)
                        Text(hoverT.displayTimestamp)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.75), in: Capsule())
                            .position(x: max(28, min(width - 28, hover * width)), y: 11)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location):
                        hoverFraction = max(0, min(1, location.x / width))
                    case .ended:
                        hoverFraction = nil
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard isSeekable else { return }
                            let startF = max(0, min(1, value.startLocation.x / width))
                            let curF = max(0, min(1, value.location.x / width))
                            dragStartFraction = startF
                            dragCurrentFraction = curF
                        }
                        .onEnded { value in
                            defer {
                                dragStartFraction = nil
                                dragCurrentFraction = nil
                            }
                            guard isSeekable else { return }
                            let dragPixels = abs(value.location.x - value.startLocation.x)
                            let startF = max(0, min(1, value.startLocation.x / width))
                            let endF = max(0, min(1, value.location.x / width))
                            if dragPixels < 8 {
                                // Single click -> seek directly to that moment in the waveform!
                                onSeek(time(forFraction: endF))
                            } else {
                                // Dragged selection -> replay that exact speech range at 0.85x!
                                let t0 = time(forFraction: min(startF, endF))
                                let t1 = time(forFraction: max(startF, endF))
                                onReplayRange(t0, t1)
                            }
                        }
                )
            }

            // Bottom time axis & interaction hint
            HStack {
                Text(time(forFraction: 0).displayTimestamp)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.45))
                Spacer()
                Text("Click waveform to seek · Drag across speech to replay")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.42))
                Spacer()
                Text(time(forFraction: 1).displayTimestamp)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Interactive recent audio waveform")
        .accessibilityHint("Click to seek or drag across a speech burst to replay")
    }

    private func resampledPeaks(targetCount: Int) -> [Float] {
        let source = evidence.waveformPeaks
        guard !source.isEmpty else {
            return [Float](repeating: 0.03, count: targetCount)
        }
        var output = [Float](repeating: 0.03, count: targetCount)
        let ratio = Double(source.count) / Double(targetCount)
        for i in 0..<targetCount {
            let startIdx = Int(Double(i) * ratio)
            let endIdx = max(startIdx + 1, min(source.count, Int(Double(i + 1) * ratio)))
            var peak: Float = 0.03
            if startIdx < source.count {
                for j in startIdx..<endIdx {
                    peak = max(peak, source[j])
                }
            }
            output[i] = peak
        }
        return output
    }

    private func computePassiveHighlightRange() -> ClosedRange<Double>? {
        let (winStart, totalWindowUs) = windowRangeUs
        guard totalWindowUs > 0 else { return nil }
        let winEnd = winStart + totalWindowUs

        let intervalStartUs: Int64
        let intervalEndUs: Int64

        if let plan = activeReplayPlan {
            intervalStartUs = plan.start.microseconds
            intervalEndUs = plan.anchor.microseconds
        } else if let latestSpan = evidence.spans.last(where: { $0.isConfirmed && $0.start <= currentPosition }) {
            intervalStartUs = latestSpan.start.microseconds
            intervalEndUs = (latestSpan.end ?? currentPosition).microseconds
        } else {
            return nil
        }

        guard intervalEndUs > winStart && intervalStartUs < winEnd else { return nil }
        let low = max(0.0, min(1.0, Double(intervalStartUs - winStart) / Double(totalWindowUs)))
        let high = max(low, min(1.0, Double(intervalEndUs - winStart) / Double(totalWindowUs)))
        return low...high
    }
}
