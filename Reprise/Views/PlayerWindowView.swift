import AppKit
import LocalStore
import PlaybackCore
import SwiftUI
import UniformTypeIdentifiers

/// Main Reprise player window combining:
/// - Quiet empty state with Open Video…, drag-and-drop, and optional recent items
/// - Edge-to-edge persistent AppKit OpenGL video surface with strict clipping (never overlaps sidebars!)
/// - Translucent top title/controls bar + floating transport that BOTH vanish in 1.5 s in full screen (along with cursor)
/// - Optional closeable Recent Lines sidebar (UI Image 2)
/// - Optional docked Expanded Sound Panel with interactive click-to-seek & drag-to-replay waveform (UI Image 3)
/// - Searchable on-device Apple AI subtitle language picker sheet
struct PlayerWindowView: View {
    @Bindable var controller: PlayerSessionController

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDropTargeted = false
    @State private var keyMonitor: Any?
    @State private var mouseMonitor: Any?

    private var snap: PlaybackSnapshot { controller.snapshot }
    private var usesDockedControls: Bool {
        controller.isRecentLinesSidebarOpen || controller.isExpandedSoundPanelOpen
    }
    private var showTopOverlayBar: Bool {
        if !snap.hasLoadedMedia && !isLoadingPhase {
            return true
        }
        return controller.areControlsVisible
    }

    var body: some View {
        HStack(spacing: 0) {
            // Primary Video + Controls Column (strictly constrained so OpenGL never overlaps sidebar!)
            VStack(spacing: 0) {
                ZStack {
                    Color.black

                    // Persistent AppKit OpenGL surface kept mounted across idle/loading/ready
                    // so mpv_render_context initializes before the first loadfile (Page 6).
                    VideoSurfaceView(engine: controller.engine)
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                        .clipped()
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            if snap.hasLoadedMedia {
                                toggleWindowFullscreen()
                            }
                        }

                    if !snap.hasLoadedMedia && !isLoadingPhase {
                        emptyStageView
                    }

                    // Sleek Dark Translucent Top Bar (auto-hides in 1.5s in full screen & 2.5s windowed!)
                    VStack(spacing: 0) {
                        topChromeOverlayBar
                            .opacity(showTopOverlayBar ? 1 : 0)
                            .allowsHitTesting(showTopOverlayBar)
                            .animation(
                                reduceMotion ? nil : .easeInOut(duration: 0.2),
                                value: showTopOverlayBar
                            )

                        // Non-blocking status, AI subtitle progress, and recovery banners below top bar
                        VStack(spacing: 8) {
                            if let notice = snap.statusNotice {
                                statusToastPill(notice)
                            }
                            if controller.aiSubtitleState != .idle && snap.hasLoadedMedia {
                                aiSubtitleStatusBanner
                            }
                            if case .undecodable(let message) = snap.audioStatus {
                                audioDecodeErrorBanner(message: message)
                            } else if let error = snap.recoverableError, snap.hasLoadedMedia {
                                recoverableWarningBanner(error)
                            }
                            if case .recoveryPaused(let plan, _) = snap.replayState {
                                replayRecoveryBanner(plan: plan)
                            }
                        }
                        .padding(.top, 8)
                        .padding(.horizontal, 20)

                        Spacer()
                    }

                    // Quiet Floating Transport (UI Image 1) when neither docked panel is open
                    if snap.hasLoadedMedia && !usesDockedControls {
                        VStack {
                            Spacer()
                            FloatingTransportBar(
                                controller: controller,
                                onToggleFullscreen: toggleWindowFullscreen
                            )
                            .padding(.horizontal, 24)
                            .padding(.bottom, 22)
                            .opacity(controller.areControlsVisible ? 1 : 0)
                            .allowsHitTesting(controller.areControlsVisible)
                            .animation(
                                reduceMotion ? nil : .easeInOut(duration: 0.2),
                                value: controller.areControlsVisible
                            )
                        }
                    }

                    // Loading spinner
                    if case .loading(let filename) = snap.phase {
                        VStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.regular)
                            Text("Opening \(filename)…")
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        .padding(18)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    // Drag-and-drop highlight ring
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                            .padding(12)
                            .allowsHitTesting(false)
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                .clipped()

                // Docked Expanded Sound Panel (UI Image 3) or Docked Transport (UI Image 2)
                if snap.hasLoadedMedia && controller.isExpandedSoundPanelOpen {
                    ExpandedSoundPanel(
                        controller: controller,
                        onToggleFullscreen: toggleWindowFullscreen
                    )
                } else if snap.hasLoadedMedia && controller.isRecentLinesSidebarOpen {
                    DockedTransportBar(
                        controller: controller,
                        onToggleFullscreen: toggleWindowFullscreen
                    )
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .layoutPriority(1)

            // Optional Closeable Recent Lines Inspector Sidebar (UI Image 2)
            if snap.hasLoadedMedia && controller.isRecentLinesSidebarOpen {
                RecentLinesSidebar(controller: controller)
                    .zIndex(1)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(Color.black)
        .frame(minWidth: 720, minHeight: 450)
        .background(WindowFullScreenObserverView { isFull in
            controller.setFullScreen(isFull)
        })
        .sheet(isPresented: $controller.isAISubtitleSheetPresented) {
            AISubtitleLanguageSheet(controller: controller)
        }
        .sheet(isPresented: $controller.isVideoSummarySheetPresented) {
            VideoSummarySheet(controller: controller)
        }
        .sheet(isPresented: $controller.isShareClipSheetPresented) {
            ShareClipSheet(controller: controller)
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            loadDroppedFileURLs(from: providers)
            return true
        }
        .onAppear {
            installInputMonitors()
        }
        .onDisappear {
            removeInputMonitors()
        }
    }

    // MARK: - Top Translucent Chrome Bar (Auto-Hides in Full Screen!)

    private var topChromeOverlayBar: some View {
        HStack(spacing: 12) {
            // Leave generous room for native macOS traffic lights (red/yellow/green) when windowed; tighter edge margin in full screen
            Color.clear
                .frame(width: controller.isFullScreen ? 4 : 74, height: 1)

            Button {
                controller.presentOpenVideoPanel()
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 28, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open Video… (⌘O)")
            .accessibilityLabel("Open Video")

            Spacer(minLength: 8)

            Text(windowTitle)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.middle)
                .shadow(color: .black.opacity(0.6), radius: 3, y: 1)

            Spacer(minLength: 8)

            HStack(spacing: 10) {
                if snap.hasLoadedMedia {
                    Button {
                        controller.presentVideoSummarySheet()
                    } label: {
                        Image(systemName: "text.badge.star")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.9))
                            .frame(width: 28, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Summarize Video with AI… (⇧⌘S)")
                    .accessibilityLabel("Summarize video")
                    .accessibilityIdentifier("reprise.toolbarSummarizeButton")

                    Button {
                        controller.presentShareClipSheet()
                    } label: {
                        Image(systemName: "scissors")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.9))
                            .frame(width: 28, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Clip, Compress & Share… (⇧⌘E)")
                    .accessibilityLabel("Clip and share")
                    .accessibilityIdentifier("reprise.toolbarShareClipButton")

                    Button {
                        controller.toggleExpandedSoundPanel()
                    } label: {
                        Image(systemName: "waveform")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(
                                controller.isExpandedSoundPanelOpen
                                    ? Color(red: 0.96, green: 0.74, blue: 0.16)
                                    : .white.opacity(0.9)
                            )
                            .frame(width: 28, height: 24)
                            .background(
                                controller.isExpandedSoundPanelOpen
                                    ? Color.white.opacity(0.14)
                                    : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Toggle Expanded Sound Panel")
                    .accessibilityLabel("Expanded sound panel")
                    .accessibilityIdentifier("reprise.toolbarSoundPanelToggle")

                    Button {
                        controller.toggleRecentLinesSidebar()
                    } label: {
                        Image(systemName: "sidebar.right")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(
                                controller.isRecentLinesSidebarOpen
                                    ? Color.accentColor
                                    : .white.opacity(0.9)
                            )
                            .frame(width: 28, height: 24)
                            .background(
                                controller.isRecentLinesSidebarOpen
                                    ? Color.white.opacity(0.14)
                                    : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Toggle Recent Lines Sidebar")
                    .accessibilityLabel("Recent lines sidebar")
                    .accessibilityIdentifier("reprise.toolbarRecentLinesToggle")
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(
            LinearGradient(
                colors: [
                    Color.black.opacity(0.72),
                    Color.black.opacity(0.32),
                    Color.clear
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .onHover { hovering in
            controller.isHoveringControls = hovering
            controller.scheduleControlsHideIfAppropriate()
        }
    }

    // MARK: - Empty & Failure Stage

    private var emptyStageView: some View {
        VStack(spacing: 22) {
            VStack(spacing: 8) {
                Image(systemName: "waveform.and.magnifyingglass")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(Color(red: 0.25, green: 0.86, blue: 0.62))

                Text("Reprise")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)

                Text("Hear the line you missed.")
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.65))
            }

            if case .failed(let filename, let reason) = snap.phase {
                VStack(spacing: 6) {
                    Text("Couldn’t open \(filename)")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color(red: 1.0, green: 0.55, blue: 0.50))
                    Text(reason)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.red.opacity(0.35), lineWidth: 1)
                )
                .frame(maxWidth: 440)
            }

            VStack(spacing: 10) {
                Button {
                    controller.presentOpenVideoPanel()
                } label: {
                    Label("Open Video…", systemImage: "film")
                        .font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.16, green: 0.62, blue: 0.52))
                .accessibilityIdentifier("reprise.openVideoButton")

                Text("Drop an MKV, MP4, MOV, or WebM file here · Press R anytime to replay a line")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            LinearGradient(
                colors: [
                    Color(red: 0.05, green: 0.09, blue: 0.12),
                    Color(red: 0.04, green: 0.05, blue: 0.07)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    // MARK: - Inline Banners & Toasts

    @ViewBuilder
    private var aiSubtitleStatusBanner: some View {
        switch controller.aiSubtitleState {
        case .idle:
            EmptyView()

        case .preparingModel(let localeName, let fraction):
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .foregroundStyle(Color(red: 0.25, green: 0.86, blue: 0.62))
                Text("Preparing on-device Apple Speech (\(localeName))…")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white)
                if let fraction {
                    ProgressView(value: fraction)
                        .frame(width: 80)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
                Button("Cancel") {
                    controller.cancelAISubtitleGeneration()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.82), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))

        case .transcribing(let localeName, let fraction, let cueCount):
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .foregroundStyle(Color(red: 0.25, green: 0.86, blue: 0.62))
                Text("Generating AI subtitles (\(localeName)) · \(Int((fraction * 100).rounded()))%")
                    .font(.system(size: 12.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.white)
                    .monospacedDigit()
                ProgressView(value: fraction)
                    .frame(width: 90)
                if cueCount > 0 {
                    Text("\(cueCount) cues")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.65))
                }
                Button("Cancel") {
                    controller.cancelAISubtitleGeneration()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.82), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))

        case .ready(_, let localeName, let cueCount):
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .foregroundStyle(Color(red: 0.25, green: 0.86, blue: 0.62))
                Text("AI subtitles ready (\(localeName) · \(cueCount) lines)")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white)
                Button("Summarize…") {
                    controller.presentVideoSummarySheet()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button("Export .srt…") {
                    controller.exportGeneratedSRT()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("Dismiss") {
                    controller.dismissAISubtitleBanner()
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.white.opacity(0.7))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.84), in: Capsule())
            .overlay(Capsule().strokeBorder(Color(red: 0.25, green: 0.86, blue: 0.62).opacity(0.45), lineWidth: 1))

        case .failed(let message):
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Button("Dismiss") {
                    controller.dismissAISubtitleBanner()
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.white.opacity(0.75))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func statusToastPill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12.5, weight: .medium, design: .rounded))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.72), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
    }

    private func audioDecodeErrorBanner(message: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.slash.circle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)

            if snap.audioTracks.count > 1 {
                Menu("Switch Audio Track") {
                    ForEach(snap.audioTracks) { track in
                        Button(track.displayLabel) {
                            controller.send(.selectAudioTrack(id: track.id))
                        }
                    }
                }
                .controlSize(.small)
            }

            Button("Continue Silently") {
                controller.send(.dismissNotice)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.55), lineWidth: 1)
        )
    }

    private func recoverableWarningBanner(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(.white)
                .lineLimit(2)
            Button("Dismiss") {
                controller.send(.dismissNotice)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.white.opacity(0.75))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func replayRecoveryBanner(plan: ReplayPlan) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "clock.badge.exclamationmark")
                .foregroundStyle(.yellow)
            Text("Replay seek didn’t confirm within 2 seconds (anchor \(plan.anchor.displayTimestamp)).")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white)
            Button("Retry") {
                controller.send(.retryReplaySeek)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            Button("Return") {
                controller.send(.returnFromReplayRecovery)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.86), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.yellow.opacity(0.45), lineWidth: 1)
        )
    }

    // MARK: - Helpers

    private var windowTitle: String {
        snap.filename ?? "Reprise"
    }

    private var isLoadingPhase: Bool {
        if case .loading = snap.phase { return true }
        return false
    }

    private func toggleWindowFullscreen() {
        NSApp.keyWindow?.toggleFullScreen(nil)
    }

    private func loadDroppedFileURLs(from providers: [NSItemProvider]) {
        for provider in providers where provider.canLoadObject(ofClass: URL.self) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url {
                    Task { @MainActor in
                        controller.handleDroppedURLs([url])
                    }
                }
            }
        }
    }

    // MARK: - Keyboard & Pointer Activity Monitors (Pages 3 & 17)

    private func installInputMonitors() {
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [controller] event in
                // Yield cleanly to text entry, sheets, modal panels, and active menu tracking (Page 17).
                if NSApp.modalWindow != nil ||
                    controller.isAISubtitleSheetPresented ||
                    controller.isVideoSummarySheetPresented ||
                    controller.isShareClipSheetPresented {
                    return event
                }
                if let window = event.window, window.firstResponder is NSTextView {
                    return event
                }
                let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                guard modifiers.isEmpty else {
                    return event
                }

                switch event.keyCode {
                case 49: // Space
                    guard controller.snapshot.hasLoadedMedia else { return event }
                    if !event.isARepeat {
                        controller.send(.togglePlayPause)
                    }
                    return nil

                case 15: // R — Replay line (ignore held-key repeats!)
                    guard controller.snapshot.hasLoadedMedia else { return event }
                    controller.send(.replayLine(isKeyRepeat: event.isARepeat))
                    return nil

                case 123: // Left arrow (-5s)
                    guard controller.snapshot.hasLoadedMedia else { return event }
                    controller.send(.seekRelative(delta: MediaTime(seconds: -5)))
                    return nil

                case 124: // Right arrow (+5s)
                    guard controller.snapshot.hasLoadedMedia else { return event }
                    controller.send(.seekRelative(delta: MediaTime(seconds: 5)))
                    return nil

                case 0: // A — Compare sound
                    guard controller.snapshot.hasLoadedMedia else { return event }
                    if !event.isARepeat {
                        controller.send(.compareSound)
                    }
                    return nil

                case 8: // C — Cycle captions
                    guard controller.snapshot.hasLoadedMedia else { return event }
                    if !event.isARepeat {
                        controller.send(.cycleCaptionMode)
                    }
                    return nil

                case 53: // Esc — Leave replay only when replay is active; otherwise standard Escape behavior!
                    if controller.snapshot.replayState.isActive {
                        controller.send(.cancelReplay)
                        return nil
                    }
                    return event

                default:
                    return event
                }
            }
        }

        if mouseMonitor == nil {
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .leftMouseDragged]) { [controller] event in
                if controller.snapshot.hasLoadedMedia {
                    controller.registerUserInteraction()
                }
                return event
            }
        }
    }

    private func removeInputMonitors() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMonitor = nil
        }
    }
}

/// Observes the hosting `NSWindow`'s full-screen transitions and configures clean transparent dark titlebar chrome.
private struct WindowFullScreenObserverView: NSViewRepresentable {
    let onFullScreenChanged: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> ObserverNSView {
        let view = ObserverNSView()
        view.onFullScreenChanged = onFullScreenChanged
        return view
    }

    func updateNSView(_ nsView: ObserverNSView, context: Context) {
        nsView.onFullScreenChanged = onFullScreenChanged
    }

    final class ObserverNSView: NSView {
        var onFullScreenChanged: (@MainActor (Bool) -> Void)?
        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

        deinit {
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
            observers.removeAll()

            guard let window else { return }
            configureWindowChrome(window)

            let isCurrentlyFull = window.styleMask.contains(.fullScreen)
            onFullScreenChanged?(isCurrentlyFull)

            let enterObs = NotificationCenter.default.addObserver(
                forName: NSWindow.willEnterFullScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.onFullScreenChanged?(true)
                }
            }
            let didEnterObs = NotificationCenter.default.addObserver(
                forName: NSWindow.didEnterFullScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.onFullScreenChanged?(true)
                }
            }
            let exitObs = NotificationCenter.default.addObserver(
                forName: NSWindow.didExitFullScreenNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    if let window {
                        self?.configureWindowChrome(window)
                    }
                    self?.onFullScreenChanged?(false)
                }
            }
            observers = [enterObs, didEnterObs, exitObs]
        }

        @MainActor
        private func configureWindowChrome(_ window: NSWindow) {
            window.styleMask.insert([.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView])
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = false
            window.backgroundColor = .black

            // Always keep native macOS close (red), minimize (yellow), and zoom/fullscreen (green) buttons visible when windowed.
            for buttonType: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                if let button = window.standardWindowButton(buttonType) {
                    button.isHidden = false
                    button.alphaValue = 1.0
                }
            }
        }
    }
}
