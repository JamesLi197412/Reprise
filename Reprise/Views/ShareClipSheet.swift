import AppKit
import PlaybackCore
import SpeechIndex
import SwiftUI
import UniformTypeIdentifiers

/// Interactive Share & Export Clip Sheet supporting:
/// - Precision Start → End trimming (pre-filled from active replay range or playhead)
/// - Hardware-accelerated compression presets (1080p MP4, 720p Compact, 720p HEVC, Audio M4A)
/// - Visual redaction (interactive click-and-drag Blur / Pixelate / Black Box directly on video preview)
/// - Audio redaction (mute entire track OR silence/bleep specific clip-relative time ranges) + Metadata stripping
/// - Save locally first via `NSSavePanel`, followed by Reveal in Finder & native macOS Share (`NSSharingServicePicker`)
struct ShareClipSheet: View {
    @Bindable var controller: PlayerSessionController
    @Environment(\.dismiss) private var dismiss

    @State private var startSeconds: Double = 0
    @State private var endSeconds: Double = 10
    @State private var preset: ClipCompressionPreset = .balanced
    @State private var stripMetadata: Bool = true
    @State private var muteAudioCompletely: Bool = false

    // Visual Redaction
    @State private var previewImage: CGImage?
    @State private var isLoadingPreview: Bool = false
    @State private var activeBoxStyle: VisualRedactionStyle = .blur
    @State private var visualBoxes: [VisualRedactionBox] = []
    @State private var dragOrigin: CGPoint?
    @State private var dragCurrent: CGPoint?

    // Audio Redaction ranges (clip-relative seconds)
    @State private var audioRedactions: [AudioRedactionRange] = []
    @State private var newAudioRedactStart: String = "0.0"
    @State private var newAudioRedactEnd: String = "2.0"
    @State private var newAudioRedactStyle: AudioRedactionStyle = .bleep

    // Export Lifecycle
    @State private var isExporting: Bool = false
    @State private var exportProgress: Double = 0
    @State private var exportResult: ClipExportResult?
    @State private var errorMessage: String?
    @State private var exportTask: Task<Void, Never>?

    private var totalDurationSeconds: Double {
        max(1.0, controller.snapshot.duration.seconds)
    }

    private var clipDurationSeconds: Double {
        max(0.25, endSeconds - startSeconds)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(spacing: 10) {
                Image(systemName: "scissors")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color(red: 0.20, green: 0.78, blue: 0.56))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Clip, Compress & Redact for Sharing")
                        .font(.system(size: 17, weight: .bold))
                    Text("Saves your clipped, compressed, and redacted file locally first — then share via AirDrop, Messages, or Finder.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // 1. Visual Preview & Interactive Redaction Box Canvas
                    if preset.includesVideo {
                        visualRedactionSection
                    }

                    // 2. Clip Range Trimmer
                    clipRangeSection

                    // 3. Compression & Privacy Redaction Controls
                    HStack(alignment: .top, spacing: 14) {
                        compressionSection
                        audioAndPrivacySection
                    }

                    // 4. Live Progress or Saved Result + Share Actions
                    if isExporting {
                        exportProgressCard
                    } else if let result = exportResult {
                        savedResultCard(result)
                    }

                    if let errorMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(errorMessage)
                                .font(.system(size: 12))
                                .lineLimit(3)
                            Spacer()
                        }
                        .padding(10)
                        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .padding(.trailing, 4)
            }

            Divider()

            // Footer
            HStack {
                let estMB = preset.estimatedSizeMB(
                    durationSeconds: clipDurationSeconds,
                    includeAudio: !muteAudioCompletely || !preset.includesVideo
                )
                Text("Clip: \(MediaTime(seconds: clipDurationSeconds).displayTimestamp) · Est. ~\(String(format: "%.1f", estMB)) MB")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)

                Spacer()

                Button("Close") {
                    exportTask?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    chooseSavePathAndExport()
                } label: {
                    Label("Save Clip Locally…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isExporting || clipDurationSeconds < 0.25)
            }
        }
        .padding(18)
        .frame(width: 740, height: 670)
        .onAppear {
            initializeDefaultRange()
        }
        .task {
            await loadPreviewFrame(at: MediaTime(seconds: startSeconds))
        }
        .onDisappear {
            exportTask?.cancel()
        }
    }

    // MARK: - Section 1: Visual Redaction Preview Canvas

    private var visualRedactionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("Visual Redaction")
                    .font(.system(size: 13, weight: .semibold))
                Text("Drag on the frame to mask faces, usernames, or text")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer()

                Picker("Box Style", selection: $activeBoxStyle) {
                    ForEach(VisualRedactionStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)

                if !visualBoxes.isEmpty {
                    Button("Clear (\(visualBoxes.count))") {
                        visualBoxes.removeAll()
                    }
                    .controlSize(.small)
                }
            }

            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black)

                if let cgImage = previewImage {
                    let aspect = CGFloat(cgImage.width) / max(1, CGFloat(cgImage.height))
                    Image(decorative: cgImage, scale: 1.0)
                        .resizable()
                        .aspectRatio(aspect, contentMode: .fit)
                        .overlay {
                            GeometryReader { geo in
                                let w = max(1, geo.size.width)
                                let h = max(1, geo.size.height)

                                ZStack(alignment: .topLeading) {
                                    // Existing redaction boxes
                                    ForEach(Array(visualBoxes.enumerated()), id: \.element.id) { idx, box in
                                        let rect = CGRect(
                                            x: box.x * w,
                                            y: box.y * h,
                                            width: box.width * w,
                                            height: box.height * h
                                        )
                                        redactionBoxOverlay(box: box, index: idx + 1, size: rect.size)
                                            .position(x: rect.midX, y: rect.midY)
                                    }

                                    // Active in-progress drag box
                                    if let p0 = dragOrigin, let p1 = dragCurrent {
                                        let rx = min(p0.x, p1.x)
                                        let ry = min(p0.y, p1.y)
                                        let rw = abs(p1.x - p0.x)
                                        let rh = abs(p1.y - p0.y)
                                        Rectangle()
                                            .fill(boxTint(for: activeBoxStyle).opacity(0.35))
                                            .overlay(
                                                Rectangle().strokeBorder(Color.white, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                                            )
                                            .frame(width: rw, height: rh)
                                            .position(x: rx + rw / 2, y: ry + rh / 2)
                                    }
                                }
                                .contentShape(Rectangle())
                                .gesture(
                                    DragGesture(minimumDistance: 6)
                                        .onChanged { value in
                                            let clampedStart = CGPoint(
                                                x: max(0, min(w, value.startLocation.x)),
                                                y: max(0, min(h, value.startLocation.y))
                                            )
                                            let clampedCur = CGPoint(
                                                x: max(0, min(w, value.location.x)),
                                                y: max(0, min(h, value.location.y))
                                            )
                                            dragOrigin = clampedStart
                                            dragCurrent = clampedCur
                                        }
                                        .onEnded { value in
                                            defer {
                                                dragOrigin = nil
                                                dragCurrent = nil
                                            }
                                            let x0 = max(0, min(w, value.startLocation.x))
                                            let y0 = max(0, min(h, value.startLocation.y))
                                            let x1 = max(0, min(w, value.location.x))
                                            let y1 = max(0, min(h, value.location.y))
                                            let rw = abs(x1 - x0)
                                            let rh = abs(y1 - y0)
                                            guard rw >= 10, rh >= 10 else { return }

                                            let box = VisualRedactionBox(
                                                x: min(x0, x1) / w,
                                                y: min(y0, y1) / h,
                                                width: rw / w,
                                                height: rh / h,
                                                style: activeBoxStyle
                                            )
                                            visualBoxes.append(box)
                                        }
                                )
                            }
                        }
                } else if isLoadingPreview {
                    ProgressView()
                } else {
                    Text("Preview frame unavailable")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            .frame(height: 225)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
            )

            HStack(spacing: 8) {
                Button("Preview Start") {
                    Task { await loadPreviewFrame(at: MediaTime(seconds: startSeconds)) }
                }
                .controlSize(.small)
                Button("Preview Midpoint") {
                    Task { await loadPreviewFrame(at: MediaTime(seconds: (startSeconds + endSeconds) * 0.5)) }
                }
                .controlSize(.small)
                Button("Preview End") {
                    Task { await loadPreviewFrame(at: MediaTime(seconds: max(startSeconds, endSeconds - 0.2))) }
                }
                .controlSize(.small)
                Spacer()
                Text("\(visualBoxes.count) visual mask\(visualBoxes.count == 1 ? "" : "s") active")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func redactionBoxOverlay(box: VisualRedactionBox, index: Int, size: CGSize) -> some View {
        ZStack(alignment: .topTrailing) {
            Rectangle()
                .fill(box.style == .solidBlack ? Color.black.opacity(0.85) : boxTint(for: box.style).opacity(0.40))
                .overlay(
                    Rectangle().strokeBorder(boxTint(for: box.style), lineWidth: 1.5)
                )
                .overlay(alignment: .bottomLeading) {
                    Text("\(box.style.displayName) #\(index)")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.black.opacity(0.7))
                        .padding(2)
                }

            Button {
                visualBoxes.removeAll { $0.id == box.id }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.white, Color.red)
            }
            .buttonStyle(.plain)
            .padding(2)
        }
        .frame(width: size.width, height: size.height)
    }

    private func boxTint(for style: VisualRedactionStyle) -> Color {
        switch style {
        case .blur: return Color(red: 0.20, green: 0.78, blue: 0.56)
        case .pixelate: return Color(red: 0.96, green: 0.74, blue: 0.16)
        case .solidBlack: return .white
        }
    }

    // MARK: - Section 2: Clip Trimming

    private var clipRangeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Clip Range")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("Playhead ±5 s") {
                    let pos = controller.snapshot.position.seconds
                    startSeconds = max(0, pos - 5)
                    endSeconds = min(totalDurationSeconds, max(startSeconds + 1, pos + 5))
                    Task { await loadPreviewFrame(at: MediaTime(seconds: startSeconds)) }
                }
                .controlSize(.small)

                Button("Last 15 s") {
                    let pos = max(1, controller.snapshot.position.seconds)
                    endSeconds = min(totalDurationSeconds, pos)
                    startSeconds = max(0, endSeconds - 15)
                    Task { await loadPreviewFrame(at: MediaTime(seconds: startSeconds)) }
                }
                .controlSize(.small)

                if let plan = controller.snapshot.replayState.activePlan {
                    Button("Active Replay Line") {
                        startSeconds = plan.start.seconds
                        endSeconds = min(totalDurationSeconds, max(startSeconds + 0.5, plan.anchor.seconds))
                        Task { await loadPreviewFrame(at: MediaTime(seconds: startSeconds)) }
                    }
                    .controlSize(.small)
                }
            }

            HStack(spacing: 12) {
                Text("Start")
                    .font(.caption.weight(.medium))
                    .frame(width: 36, alignment: .leading)
                Slider(
                    value: Binding(
                        get: { startSeconds },
                        set: { newVal in
                            startSeconds = min(newVal, max(0, endSeconds - 0.5))
                        }
                    ),
                    in: 0...max(1, totalDurationSeconds - 0.5)
                )
                Text(MediaTime(seconds: startSeconds).displayTimestamp)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 58, alignment: .trailing)
            }

            HStack(spacing: 12) {
                Text("End")
                    .font(.caption.weight(.medium))
                    .frame(width: 36, alignment: .leading)
                Slider(
                    value: Binding(
                        get: { endSeconds },
                        set: { newVal in
                            endSeconds = max(newVal, min(totalDurationSeconds, startSeconds + 0.5))
                        }
                    ),
                    in: 0.5...totalDurationSeconds
                )
                Text(MediaTime(seconds: endSeconds).displayTimestamp)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 58, alignment: .trailing)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Section 3: Compression & Audio/Privacy Redaction

    private var compressionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Compression Preset")
                .font(.system(size: 13, weight: .semibold))

            Picker("Compression", selection: $preset) {
                ForEach(ClipCompressionPreset.allCases) { p in
                    Text(p.displayName).tag(p)
                }
            }
            .labelsHidden()

            Text(preset.shortSummary)
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()

            Toggle("Strip Metadata (GPS, device, title tags)", isOn: $stripMetadata)
                .toggleStyle(.checkbox)
                .font(.system(size: 12))

            Text("Uses Apple VideoToolbox / AudioToolbox hardware encoding in-process with faststart MP4.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var audioAndPrivacySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Audio Redaction")
                .font(.system(size: 13, weight: .semibold))

            Toggle("Mute entire audio track", isOn: $muteAudioCompletely)
                .toggleStyle(.checkbox)
                .font(.system(size: 12))
                .disabled(!preset.includesVideo)

            if !muteAudioCompletely || !preset.includesVideo {
                Text("Silence or bleep sensitive words (seconds from clip start):")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    TextField("0.0", text: $newAudioRedactStart)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                        .frame(width: 48)
                    Text("→")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("2.0", text: $newAudioRedactEnd)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                        .frame(width: 48)
                    Picker("", selection: $newAudioRedactStyle) {
                        ForEach(AudioRedactionStyle.allCases) { st in
                            Text(st.displayName).tag(st)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 94)

                    Button("Add") {
                        addAudioRedactionRange()
                    }
                    .controlSize(.small)
                }

                if !audioRedactions.isEmpty {
                    VStack(spacing: 4) {
                        ForEach(audioRedactions) { r in
                            HStack(spacing: 6) {
                                Text("\(String(format: "%.1fs", r.startSeconds)) → \(String(format: "%.1fs", r.endSeconds))")
                                    .font(.system(size: 11, design: .monospaced))
                                Text(r.style.displayName)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    audioRedactions.removeAll { $0.id == r.id }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Section 4: Progress & Saved Share Card

    private var exportProgressCard: some View {
        HStack(spacing: 12) {
            ProgressView(value: exportProgress)
                .frame(maxWidth: .infinity)
            Text("\(Int((exportProgress * 100).rounded()))%")
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .frame(width: 40, alignment: .trailing)
            Button("Cancel") {
                exportTask?.cancel()
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func savedResultCard(_ result: ClipExportResult) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(Color(red: 0.16, green: 0.68, blue: 0.45))

            VStack(alignment: .leading, spacing: 2) {
                Text("Saved locally: \(result.outputURL.lastPathComponent)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(result.formattedFileSize) · \(String(format: "%.1fs", result.durationSeconds)) · \(result.redactionCount) redaction\(result.redactionCount == 1 ? "" : "s") · Metadata \(stripMetadata ? "stripped" : "preserved")")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([result.outputURL])
            } label: {
                Label("Finder", systemImage: "folder")
            }
            .controlSize(.small)

            MacSharePickerButton(items: [result.outputURL])
        }
        .padding(12)
        .background(Color(red: 0.16, green: 0.68, blue: 0.45).opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color(red: 0.16, green: 0.68, blue: 0.45).opacity(0.35), lineWidth: 1)
        )
    }

    // MARK: - Actions

    private func initializeDefaultRange() {
        let dur = totalDurationSeconds
        if let plan = controller.snapshot.replayState.activePlan {
            startSeconds = max(0, plan.start.seconds)
            endSeconds = min(dur, max(startSeconds + 0.5, plan.anchor.seconds))
        } else {
            let pos = controller.snapshot.position.seconds
            startSeconds = max(0, pos - 5.0)
            endSeconds = min(dur, max(startSeconds + 2.0, pos + 5.0))
        }
    }

    private func loadPreviewFrame(at time: MediaTime) async {
        guard let filePath = controller.currentMediaFilePath else { return }
        isLoadingPreview = true
        let origin = controller.currentDemuxerStartTime
        if let cg = try? await ClipExporter.extractPreviewFrame(
            filePath: filePath,
            demuxerStartTime: origin,
            at: time,
            maxWidth: 720
        ) {
            previewImage = cg
        }
        isLoadingPreview = false
    }

    private func addAudioRedactionRange() {
        guard let s = Double(newAudioRedactStart.trimmingCharacters(in: .whitespaces)),
              let e = Double(newAudioRedactEnd.trimmingCharacters(in: .whitespaces)),
              e > s + 0.05 else {
            return
        }
        let clampedS = max(0, min(clipDurationSeconds - 0.1, s))
        let clampedE = max(clampedS + 0.1, min(clipDurationSeconds, e))
        audioRedactions.append(AudioRedactionRange(
            startSeconds: clampedS,
            endSeconds: clampedE,
            style: newAudioRedactStyle
        ))
    }

    private func chooseSavePathAndExport() {
        guard let inputPath = controller.currentMediaFilePath else {
            errorMessage = "No active video loaded."
            return
        }

        let panel = NSSavePanel()
        panel.title = "Save Clipped Video Locally"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = preset.includesVideo ? [.mpeg4Movie] : [.mpeg4Audio]

        let base = ((controller.snapshot.filename ?? "Clip") as NSString).deletingPathExtension
        let sTag = MediaTime(seconds: startSeconds).displayTimestamp.replacingOccurrences(of: ":", with: "-")
        let eTag = MediaTime(seconds: endSeconds).displayTimestamp.replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(base) [\(sTag)_\(eTag)].\(preset.fileExtension)"

        guard panel.runModal() == .OK, let outputURL = panel.url else { return }

        errorMessage = nil
        exportResult = nil
        exportProgress = 0
        isExporting = true
        exportTask?.cancel()

        let request = ClipExportRequest(
            inputPath: inputPath,
            outputURL: outputURL,
            demuxerStartTime: controller.currentDemuxerStartTime,
            start: MediaTime(seconds: startSeconds),
            end: MediaTime(seconds: endSeconds),
            audioStreamIndex: controller.snapshot.selectedAudioTrack?.ffIndex,
            preset: preset,
            visualRedactions: visualBoxes,
            muteAudioCompletely: muteAudioCompletely,
            audioRedactions: audioRedactions,
            stripMetadata: stripMetadata
        )

        exportTask = Task {
            do {
                let res = try await ClipExporter.exportClip(request: request) { frac in
                    Task { @MainActor in
                        self.exportProgress = frac
                    }
                }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.isExporting = false
                    self.exportProgress = 1.0
                    self.exportResult = res
                }
            } catch ClipExportError.cancelled {
                await MainActor.run {
                    self.isExporting = false
                }
            } catch is CancellationError {
                await MainActor.run {
                    self.isExporting = false
                }
            } catch {
                await MainActor.run {
                    self.isExporting = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }
}

/// Native macOS `NSSharingServicePicker` button (AirDrop, Messages, Mail, Notes, etc.).
private struct MacSharePickerButton: NSViewRepresentable {
    let items: [Any]

    func makeNSView(context: Context) -> NSButton {
        let btn = NSButton(title: "Share…", target: context.coordinator, action: #selector(Coordinator.openSharePicker(_:)))
        btn.bezelStyle = .rounded
        btn.controlSize = .small
        btn.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: "Share")
        btn.imagePosition = .imageLeading
        return btn
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        context.coordinator.items = items
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(items: items)
    }

    final class Coordinator: NSObject {
        var items: [Any]
        init(items: [Any]) { self.items = items }

        @MainActor
        @objc func openSharePicker(_ sender: NSButton) {
            let picker = NSSharingServicePicker(items: items)
            picker.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }
}
