import AppKit
import Foundation
import Listening
import LocalStore
import MPVAdapter
import Observation
import PlaybackCore
import SpeechIndex
import UniformTypeIdentifiers

@MainActor
@Observable
public final class PlayerSessionController {
    public enum AISubtitleJobState: Equatable {
        case idle
        case preparingModel(localeName: String, fraction: Double?)
        case transcribing(localeName: String, fraction: Double, cueCount: Int)
        case ready(srtURL: URL, localeName: String, cueCount: Int)
        case failed(message: String)

        public var isRunning: Bool {
            switch self {
            case .preparingModel, .transcribing: return true
            case .idle, .ready, .failed: return false
            }
        }

        public var generatedSRTURL: URL? {
            if case .ready(let url, _, _) = self { return url }
            return nil
        }
    }

    // MARK: - Published Immutable UI State

    public private(set) var snapshot: PlaybackSnapshot
    public private(set) var preferences: UserPreferences
    public private(set) var recentItems: [MediaHistoryRecord] = []
    public private(set) var aiSubtitleState: AISubtitleJobState = .idle
    public private(set) var availableSpeechLocales: [SpeechLocaleOption] = []

    public var isAppleSpeechSupported: Bool {
        AppleAISubtitleTranscriber.isSupportedOnThisMac
    }

    // Panel & HUD visibility state
    public var isRecentLinesSidebarOpen: Bool = false
    public var isExpandedSoundPanelOpen: Bool = false
    public var isAISubtitleSheetPresented: Bool = false
    public var isVideoSummarySheetPresented: Bool = false
    public var isShareClipSheetPresented: Bool = false
    public var lastAISubtitleLocaleIdentifier: String?
    public var isFullScreen: Bool = false
    public var areControlsVisible: Bool = true
    public var isHoveringControls: Bool = false
    public var isMenuOpen: Bool = false
    public var hasFocusedControl: Bool = false

    public var currentMediaFilePath: String? {
        coreState.media?.filePath
    }

    public var currentDemuxerStartTime: MediaTime {
        coreState.demuxerStartTime
    }

    // MARK: - Owned Dependencies (isolated behind module boundaries)

    public let engine: MPVPlaybackEngine
    private var coreState: PlayerState
    private let preferencesStore: PreferencesStore
    private let historyStore: MediaHistoryStore
    private let leaseManager: SecurityScopedLeaseManager
    private var speechAnalyzer: OfflineSpeechAnalyzer?

    // Tasks & timers
    private var eventLoopTask: Task<Void, Never>?
    private var replayTimeoutTasks: [ReplayID: Task<Void, Never>] = [:]
    private var replayBoundaryTasks: [ReplayID: Task<Void, Never>] = [:]
    private var controlsHideTask: Task<Void, Never>?
    private var toastDismissTask: Task<Void, Never>?

    // Coalescing UI updates to ~10 Hz while keeping replay boundary checks at 30 Hz (Page 14)
    private var lastUIPositionPublishTime: ContinuousClock.Instant = .now
    private var uiRefreshPendingTask: Task<Void, Never>?

    // Track active security-scoped URLs per session for bookmarking
    private var activeURLBySession: [SessionID: URL] = [:]
    private var aiSubtitleTask: Task<Void, Never>?
    private var ephemeralAISubtitleURLs: [URL] = []
    private var lastGeneratedAISubtitleURL: URL?
    private var lastAttachedExternalSubtitleURL: URL?

    public static let videoExtensions: Set<String> = [
        "mkv", "mp4", "mov", "m4v", "webm", "avi", "ts", "m2ts", "flv", "wmv", "ogv"
    ]
    public static let subtitleExtensions: Set<String> = [
        "srt", "vtt", "ass", "ssa", "sub"
    ]

    public init(
        engine: MPVPlaybackEngine = MPVPlaybackEngine(preferredRenderMode: .auto),
        preferencesStore: PreferencesStore = PreferencesStore(),
        historyStore: MediaHistoryStore? = nil,
        leaseManager: SecurityScopedLeaseManager = SecurityScopedLeaseManager()
    ) {
        let loadedPrefs = preferencesStore.load()
        self.engine = engine
        self.preferencesStore = preferencesStore
        self.preferences = loadedPrefs
        // Never persist viewing history, recent filenames, or bookmarks across launches.
        MediaHistoryStore.purgePersistedHistoryOnDisk()
        NSDocumentController.shared.clearRecentDocuments(nil)
        self.historyStore = historyStore ?? MediaHistoryStore(privateSessionEnabled: true)
        self.leaseManager = leaseManager

        let initialCore = PlayerState(preferences: loadedPrefs)
        self.coreState = initialCore
        self.snapshot = initialCore.snapshot

        self.speechAnalyzer = OfflineSpeechAnalyzer { [weak self] evidence in
            Task { @MainActor [weak self] in
                self?.process(.speechEvidenceUpdated(evidence))
            }
        }

        purgeCachedSubtitlesOnDisk()
        startEngineEventLoop()
        Task {
            await self.historyStore.clearHistory()
            availableSpeechLocales = await AppleAISubtitleTranscriber.availableLocales()
        }
    }

    // MARK: - Public User Intents

    public func send(_ intent: Intent) {
        if case .replayLine(let isRepeat) = intent, !isRepeat {
            registerUserInteraction()
        }
        switch intent {
        case .close, .selectAudioTrack:
            cancelAISubtitleGeneration()
            if case .close = intent {
                lastGeneratedAISubtitleURL = nil
                lastAttachedExternalSubtitleURL = nil
            }
        default:
            break
        }
        process(.intent(intent))
    }

    public func presentAISubtitleLanguagePicker() {
        registerUserInteraction()
        isAISubtitleSheetPresented = true
    }

    public func presentVideoSummarySheet() {
        guard snapshot.hasLoadedMedia else { return }
        registerUserInteraction()
        isVideoSummarySheetPresented = true
    }

    public func presentShareClipSheet() {
        guard snapshot.hasLoadedMedia else { return }
        registerUserInteraction()
        isShareClipSheetPresented = true
    }

    /// Resolves the best available timed subtitle transcript for AI summarization:
    /// 1. Generated on-device AI `.srt`  2. Attached external `.srt`/`.vtt`  3. Embedded text subtitle stream  4. Observed cues in RAM.
    public func resolveTranscriptForSummary() async -> (text: String, sourceLabel: String) {
        if let aiURL = aiSubtitleState.generatedSRTURL ?? lastGeneratedAISubtitleURL,
           FileManager.default.fileExists(atPath: aiURL.path),
           let parsed = try? SubtitleTranscriptLoader.loadTimedTranscript(fromSubtitleFile: aiURL),
           !parsed.isEmpty {
            let lines = parsed.components(separatedBy: "\n").count
            return (parsed, "AI Subtitles · \(lines) lines")
        }

        if let extURL = lastAttachedExternalSubtitleURL,
           FileManager.default.fileExists(atPath: extURL.path),
           let parsed = try? SubtitleTranscriptLoader.loadTimedTranscript(fromSubtitleFile: extURL),
           !parsed.isEmpty {
            let lines = parsed.components(separatedBy: "\n").count
            return (parsed, "External Subtitles · \(lines) lines")
        }

        if let filePath = coreState.media?.filePath {
            let preferredSubIdx = snapshot.selectedSubtitleTrack?.isTimedTextTrack == true
                ? (snapshot.selectedSubtitleTrack?.ffIndex ?? -1)
                : -1
            let origin = coreState.demuxerStartTime
            let embedded: String? = await Task.detached(priority: .userInitiated) {
                SubtitleTranscriptLoader.extractEmbeddedSubtitles(
                    filePath: filePath,
                    streamIndex: preferredSubIdx,
                    demuxerStartTime: origin
                )
            }.value
            if let embedded, !embedded.isEmpty {
                let lines = embedded.components(separatedBy: "\n").count
                return (embedded, "Embedded Subtitles · \(lines) lines")
            }
        }

        if !snapshot.observedCues.isEmpty {
            let formatted = SubtitleTranscriptLoader.formatObservedCues(snapshot.observedCues)
            return (formatted, "Observed Lines · \(snapshot.observedCues.count) lines")
        }

        return ("", "No text subtitles")
    }

    public func refreshAvailableSpeechLocales() async {
        availableSpeechLocales = await AppleAISubtitleTranscriber.availableLocales()
    }

    public func setFullScreen(_ fullScreen: Bool) {
        isFullScreen = fullScreen
        isHoveringControls = false
        registerUserInteraction()
    }

    // MARK: - On-Device Apple AI Subtitles (SpeechAnalyzer)

    public func generateAISubtitles(localeIdentifier: String? = nil) {
        guard snapshot.hasLoadedMedia,
              let media = coreState.media,
              let audioTrack = snapshot.selectedAudioTrack else {
            aiSubtitleState = .failed(message: "Open a video with an audio track before generating AI subtitles.")
            return
        }

        cancelAISubtitleGeneration()
        if let localeIdentifier {
            lastAISubtitleLocaleIdentifier = localeIdentifier
        }

        let sessionID = snapshot.sessionID
        let filePath = media.filePath
        let fingerprintStr = media.fingerprint?.rawValue ?? UUID().uuidString
        let demuxerStart = coreState.demuxerStartTime
        let duration = snapshot.duration
        let isPrivate = preferences.privateSessionEnabled
        let shouldDenoise = preferences.denoiseBeforeAITranscription && snapshot.capabilities.neuralDenoiserAvailable

        aiSubtitleTask = Task { [weak self] in
            guard let self else { return }

            let chosenLocale: Locale
            if let localeIdentifier {
                chosenLocale = Locale(identifier: localeIdentifier)
            } else {
                chosenLocale = await AppleAISubtitleTranscriber.recommendedLocale(
                    forAudioLanguage: audioTrack.language
                )
            }

            let safeLang = chosenLocale.identifier(.bcp47)
                .replacingOccurrences(of: "/", with: "_")
            let localeDisplayName = Locale.current.localizedString(forIdentifier: safeLang) ?? safeLang
            let outURL = self.makeAISubtitleOutputURL(
                fingerprint: fingerprintStr,
                localeTag: safeLang,
                isPrivate: isPrivate
            )

            do {
                let result = try await AppleAISubtitleTranscriber.generateSRT(
                    filePath: filePath,
                    track: audioTrack,
                    demuxerStartTime: demuxerStart,
                    duration: duration,
                    locale: chosenLocale,
                    outputURL: outURL,
                    denoiseSpeech: shouldDenoise
                ) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.snapshot.sessionID == sessionID else { return }
                        switch progress {
                        case .preparingModel(let localeName, let frac):
                            self.aiSubtitleState = .preparingModel(localeName: localeName, fraction: frac)
                        case .transcribing(let localeName, let frac, let count):
                            self.aiSubtitleState = .transcribing(
                                localeName: localeName,
                                fraction: frac,
                                cueCount: count
                            )
                        case .completed(let srtURL, let localeName, let count):
                            self.aiSubtitleState = .ready(
                                srtURL: srtURL,
                                localeName: localeName,
                                cueCount: count
                            )
                        }
                    }
                }

                guard !Task.isCancelled, self.snapshot.sessionID == sessionID else { return }
                self.lastGeneratedAISubtitleURL = result.srtURL
                // Attach with clean human-readable title and BCP-47 language tag (never raw SHA-256 filename).
                self.attachSubtitleURL(
                    result.srtURL,
                    title: "AI Subtitles (\(localeDisplayName))",
                    language: safeLang
                )
                if self.snapshot.captionMode == .off {
                    self.send(.setCaptionMode(.onReplay))
                }
            } catch is CancellationError {
                self.aiSubtitleState = .idle
            } catch let aiErr as AITranscriptionError {
                if case .cancelled = aiErr {
                    self.aiSubtitleState = .idle
                } else {
                    self.aiSubtitleState = .failed(message: aiErr.localizedDescription)
                }
            } catch {
                self.aiSubtitleState = .failed(message: error.localizedDescription)
            }
        }
    }

    public func cancelAISubtitleGeneration() {
        aiSubtitleTask?.cancel()
        aiSubtitleTask = nil
        if aiSubtitleState.isRunning {
            aiSubtitleState = .idle
        }
    }

    public func dismissAISubtitleBanner() {
        if case .failed = aiSubtitleState {
            aiSubtitleState = .idle
        } else if case .ready = aiSubtitleState {
            // Keep generated URL available only via menu/export? Reset banner cleanly.
            aiSubtitleState = .idle
        }
    }

    public func exportGeneratedSRT() {
        guard let sourceURL = aiSubtitleState.generatedSRTURL,
              FileManager.default.fileExists(atPath: sourceURL.path) else {
            return
        }

        let panel = NSSavePanel()
        panel.title = "Export AI Subtitles"
        panel.prompt = "Export"
        if let srtType = UTType(filenameExtension: "srt") {
            panel.allowedContentTypes = [srtType]
        }
        let baseName = (snapshot.filename as NSString?)?.deletingPathExtension ?? "Reprise"
        panel.nameFieldStringValue = "\(baseName).srt"

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let destURL = panel.url else { return }
            try? FileManager.default.removeItem(at: destURL)
            try? FileManager.default.copyItem(at: sourceURL, to: destURL)
        }
        if let window = NSApp.mainWindow ?? NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            panel.begin(completionHandler: handleResponse)
        }
    }

    private func makeAISubtitleOutputURL(fingerprint: String, localeTag: String, isPrivate: Bool) -> URL {
        // Always write generated AI subtitles to an ephemeral temp directory that is deleted on close/quit
        // so no trace of watched video names or transcripts lingers on disk.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("reprise-ai-\(UUID().uuidString)", isDirectory: true)
        let url = dir.appendingPathComponent("AI Subtitles (\(localeTag)).srt")
        ephemeralAISubtitleURLs.append(dir)
        return url
    }

    private func cleanupEphemeralAISubtitles() {
        for url in ephemeralAISubtitleURLs {
            try? FileManager.default.removeItem(at: url)
        }
        ephemeralAISubtitleURLs.removeAll()
    }

    private func purgeCachedSubtitlesOnDisk() {
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let subsDir = caches
                .appendingPathComponent("Reprise", isDirectory: true)
                .appendingPathComponent("Subtitles", isDirectory: true)
            try? FileManager.default.removeItem(at: subsDir)
        }
    }

    public func toggleRecentLinesSidebar() {
        isRecentLinesSidebarOpen.toggle()
        registerUserInteraction()
    }

    public func toggleExpandedSoundPanel() {
        isExpandedSoundPanelOpen.toggle()
        registerUserInteraction()
    }

    /// Presents a native read-only macOS Open panel for selecting a local video file.
    public func presentOpenVideoPanel() {
        let panel = NSOpenPanel()
        panel.title = "Open Video"
        panel.prompt = "Open"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = Self.allowedVideoContentTypes

        let hostWindow = NSApp.mainWindow ?? NSApp.keyWindow
        let previousResponder = hostWindow?.firstResponder
        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if response == .OK, let url = panel.url {
                    await self.openMediaURL(url)
                }
                if let previousResponder, let hostWindow {
                    hostWindow.makeFirstResponder(previousResponder)
                }
            }
        }
        if let hostWindow {
            panel.beginSheetModal(for: hostWindow, completionHandler: handleResponse)
        } else {
            panel.begin(completionHandler: handleResponse)
        }
    }

    /// Presents a native read-only macOS Open panel for attaching an external subtitle track (⌘⇧O).
    public func presentAddSubtitlePanel() {
        guard snapshot.hasLoadedMedia else { return }
        let panel = NSOpenPanel()
        panel.title = "Add Subtitles"
        panel.prompt = "Add"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = Self.allowedSubtitleContentTypes

        let hostWindow = NSApp.mainWindow ?? NSApp.keyWindow
        let previousResponder = hostWindow?.firstResponder
        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if response == .OK, let url = panel.url {
                    self.attachSubtitleURL(url)
                }
                // Spec Page 17: Restore focus when the subtitle picker closes.
                if let previousResponder, let hostWindow {
                    hostWindow.makeFirstResponder(previousResponder)
                }
            }
        }
        if let hostWindow {
            panel.beginSheetModal(for: hostWindow, completionHandler: handleResponse)
        } else {
            panel.begin(completionHandler: handleResponse)
        }
    }

    /// Opens a local video or attaches a dropped subtitle track.
    public func handleDroppedURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        for url in urls {
            let ext = url.pathExtension.lowercased()
            if Self.subtitleExtensions.contains(ext) {
                if snapshot.hasLoadedMedia {
                    attachSubtitleURL(url)
                }
            } else {
                Task {
                    await openMediaURL(url)
                }
                break
            }
        }
    }

    public func openMediaURL(_ url: URL) async {
        cancelAISubtitleGeneration()
        cleanupEphemeralAISubtitles()
        aiSubtitleState = .idle
        let standardized = url.standardizedFileURL
        guard standardized.isFileURL else { return }

        // Acquire temporary access to compute read-only fingerprint before session starts.
        // Zero-history privacy: never persist bookmarks, filenames, or viewing records to disk.
        let startedTemp = standardized.startAccessingSecurityScopedResource()
        let fingerprint = try? FileFingerprinter.compute(for: standardized)
        if startedTemp {
            standardized.stopAccessingSecurityScopedResource()
        }

        let upcomingSession = coreState.nextSessionID
        leaseManager.acquire(url: standardized, for: upcomingSession)
        activeURLBySession[upcomingSession] = standardized
        lastGeneratedAISubtitleURL = nil
        lastAttachedExternalSubtitleURL = nil

        process(.intent(.open(
            filePath: standardized.path,
            filename: standardized.lastPathComponent,
            fingerprint: fingerprint,
            resumePosition: nil,
            rememberedAudioTrack: nil,
            rememberedSubtitleTrack: nil
        )))
        registerUserInteraction()
    }

    public func openRecentRecord(_ record: MediaHistoryRecord) async {
        if let bookmarkData = record.bookmarkData,
           let resolved = leaseManager.resolveBookmark(bookmarkData) {
            if let renewed = resolved.renewedBookmarkData {
                await historyStore.updateBookmark(fingerprint: record.fingerprint, bookmarkData: renewed)
            }
            await openMediaURL(resolved.url)
            return
        }

        if let path = record.fallbackPath, FileManager.default.isReadableFile(atPath: path) {
            await openMediaURL(URL(fileURLWithPath: path))
            return
        }

        // Bookmark stale or inaccessible: invite user to reauthorize via standard Open panel.
        presentOpenVideoPanel()
    }

    public func attachSubtitleURL(_ url: URL, title: String? = nil, language: String? = nil) {
        let standardized = url.standardizedFileURL
        guard snapshot.sessionID != .none else { return }
        leaseManager.acquire(url: standardized, for: snapshot.sessionID)
        lastAttachedExternalSubtitleURL = standardized
        process(.intent(.attachExternalSubtitle(
            filePath: standardized.path,
            title: title,
            language: language
        )))
    }

    // MARK: - Preferences, Privacy & Diagnostics

    public func updatePreferences(_ updated: UserPreferences) {
        let privacyChanged = updated.privateSessionEnabled != preferences.privateSessionEnabled
        preferences = updated
        preferencesStore.save(updated)
        process(.intent(.updatePreferences(updated)))

        if privacyChanged {
            Task {
                await historyStore.setPrivateSession(updated.privateSessionEnabled)
                await reloadRecentItems()
            }
        }
    }

    public func togglePrivateSession() {
        var next = preferences
        next.privateSessionEnabled.toggle()
        updatePreferences(next)
    }

    /// Clears any residual history records, recent documents, and temporary subtitle caches.
    /// An already-open file keeps its active security-scoped lease until close.
    public func clearHistory() async {
        await historyStore.clearHistory()
        MediaHistoryStore.purgePersistedHistoryOnDisk()
        NSDocumentController.shared.clearRecentDocuments(nil)
        recentItems = []
        cleanupEphemeralAISubtitles()
        purgeCachedSubtitlesOnDisk()
    }

    public func reloadRecentItems() async {
        recentItems = []
    }

    /// Generates a privacy-safe diagnostic summary with all paths and caption text redacted (Page 17).
    public func redactedDiagnosticsReport() -> String {
        let caps = snapshot.capabilities
        let lines = [
            "Reprise Diagnostics (Redacted)",
            "libmpv Client API: \(caps.mpvClientAPIVersion)",
            "mpv Version: \(caps.mpvVersion)",
            "FFmpeg: \(caps.ffmpegSummary)",
            "Render Backend: \(caps.renderBackend.displayName)",
            "libass Available: \(caps.hasLibass ? "Yes" : "No")",
            "VideoToolbox Available: \(caps.hasVideoToolbox ? "Yes" : "No")",
            "Active Decoder: \(caps.activeDecoder ?? "None")",
            "Dropped Frames: \(caps.droppedFrames)",
            "Missing Audio Filters: \(caps.missingAudioFilters.isEmpty ? "None" : caps.missingAudioFilters.joined(separator: ", "))",
            "Neural Speech Denoiser (RNNoise arnndn): \(caps.neuralDenoiserAvailable ? "Available" : "Unavailable")",
            "Listening Profile: \(snapshot.effectiveProfile.displayName) (User: \(snapshot.userProfile.displayName))",
            "Video Preset (GPU): \(snapshot.videoPreset.displayName)",
            "Caption Mode: \(snapshot.captionMode.displayName)",
            "Zero-History Privacy: Always On",
            "Active Security-Scoped Leases: \(leaseManager.activeLeaseCount)"
        ]
        return DiagnosticRedactor.redact(lines.joined(separator: "\n"))
    }

    // MARK: - Controls Auto-Hide (1.5 s in full screen, 2.5 s windowed)

    public func registerUserInteraction() {
        areControlsVisible = true
        scheduleControlsHideIfAppropriate()
    }

    public func scheduleControlsHideIfAppropriate() {
        controlsHideTask?.cancel()
        controlsHideTask = nil

        // Keep controls visible when paused, focused, sheet/menu open, or recovery paused.
        // In full screen, even a stationary cursor parked over the controls auto-hides after 1.5 s.
        let mustStayVisible =
            !snapshot.hasLoadedMedia ||
            snapshot.isPaused ||
            (!isFullScreen && isHoveringControls) ||
            isMenuOpen ||
            isAISubtitleSheetPresented ||
            isVideoSummarySheetPresented ||
            isShareClipSheetPresented ||
            hasFocusedControl ||
            (!isFullScreen && (isRecentLinesSidebarOpen || isExpandedSoundPanelOpen)) ||
            snapshot.replayState.isRecoveryPaused

        if mustStayVisible {
            areControlsVisible = true
            return
        }

        // Full screen hides quickly (1.5 s) along with the cursor for an unobstructed cinema view.
        let hideDelayMs = isFullScreen ? 1500 : 2500

        controlsHideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(hideDelayMs))
            guard !Task.isCancelled, let self else { return }
            let stillActive = self.snapshot.hasLoadedMedia &&
                !self.snapshot.isPaused &&
                (self.isFullScreen || !self.isHoveringControls) &&
                !self.isMenuOpen &&
                !self.isAISubtitleSheetPresented &&
                !self.isVideoSummarySheetPresented &&
                !self.isShareClipSheetPresented &&
                !self.hasFocusedControl &&
                (!self.isFullScreen ? (!self.isRecentLinesSidebarOpen && !self.isExpandedSoundPanelOpen) : true) &&
                !self.snapshot.replayState.isRecoveryPaused
            if stillActive {
                self.areControlsVisible = false
                if self.isFullScreen {
                    NSCursor.setHiddenUntilMouseMoves(true)
                }
            }
        }
    }

    // MARK: - Application Shutdown (Page 6 Close Order)

    public func shutdownCleanly() {
        cancelAISubtitleGeneration()
        cleanupEphemeralAISubtitles()
        purgeCachedSubtitlesOnDisk()
        MediaHistoryStore.purgePersistedHistoryOnDisk()
        NSDocumentController.shared.clearRecentDocuments(nil)
        recentItems = []
        process(.intent(.close))
        eventLoopTask?.cancel()
        controlsHideTask?.cancel()
        toastDismissTask?.cancel()
        uiRefreshPendingTask?.cancel()
        for task in replayTimeoutTasks.values { task.cancel() }
        replayTimeoutTasks.removeAll()
        for task in replayBoundaryTasks.values { task.cancel() }
        replayBoundaryTasks.removeAll()

        speechAnalyzer?.cancel(sessionID: nil)
        engine.shutdown()
        leaseManager.releaseAll()
    }

    // MARK: - Core Reducer Dispatch & Effect Runner

    private func process(_ event: CoreEvent) {
        let previousNotice = coreState.statusNotice
        let previousPaused = coreState.enginePaused
        let previousPhase = coreState.phase

        let effects = PlaybackReducer.reduce(state: &coreState, event: event)

        // Coalesce high-frequency position-only updates to ~10 Hz for UI smoothness (Page 14),
        // while immediately publishing all structural state transitions.
        let isPositionOnlyUpdate: Bool = {
            if case .engine(.positionChanged) = event {
                return effects.allSatisfy {
                    if case .updateSpeechAnalysisPlayhead = $0 { return true }
                    return false
                }
            }
            return false
        }()

        if isPositionOnlyUpdate {
            publishSnapshotCoalesced()
        } else {
            publishSnapshotImmediately()
        }

        if coreState.statusNotice != previousNotice, coreState.statusNotice != nil {
            scheduleToastDismiss()
        }
        if coreState.enginePaused != previousPaused || coreState.phase != previousPhase {
            scheduleControlsHideIfAppropriate()
        }

        for effect in effects {
            execute(effect)
        }
    }

    private func publishSnapshotImmediately() {
        uiRefreshPendingTask?.cancel()
        uiRefreshPendingTask = nil
        lastUIPositionPublishTime = .now
        snapshot = coreState.snapshot
    }

    private func publishSnapshotCoalesced() {
        let now = ContinuousClock.now
        if now - lastUIPositionPublishTime >= .milliseconds(100) {
            publishSnapshotImmediately()
        } else if uiRefreshPendingTask == nil {
            uiRefreshPendingTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self else { return }
                self.publishSnapshotImmediately()
            }
        }
    }

    private func execute(_ effect: Effect) {
        switch effect {
        case .engineLoadFile(let sessionID, let filePath, let startPaused):
            engine.loadFile(sessionID: sessionID, filePath: filePath, startPaused: startPaused)

        case .engineStop(let sessionID):
            engine.stop(sessionID: sessionID)

        case .engineAddExternalSubtitle(let sessionID, let filePath, let title, let language):
            engine.addExternalSubtitle(sessionID: sessionID, filePath: filePath, title: title, language: language)

        case .engineSetPaused(let sessionID, let paused, let requestID):
            engine.setPaused(sessionID: sessionID, paused: paused, requestID: requestID)

        case .engineSeek(let sessionID, let target, let exact, _, let requestID):
            engine.seek(sessionID: sessionID, target: target, exact: exact, requestID: requestID)

        case .engineSetSpeed(let sessionID, let speed, let requestID):
            engine.setSpeed(sessionID: sessionID, speed: speed, requestID: requestID)

        case .engineSetVolume(let sessionID, let volume, let muted):
            engine.setVolume(sessionID: sessionID, volume: volume, muted: muted)

        case .engineSelectAudioTrack(let sessionID, let trackID):
            engine.selectAudioTrack(sessionID: sessionID, trackID: trackID)

        case .engineSelectSubtitleTrack(let sessionID, let trackID):
            engine.selectSubtitleTrack(sessionID: sessionID, trackID: trackID)

        case .engineSetSubtitleVisibility(let sessionID, let visible):
            engine.setSubtitleVisibility(sessionID: sessionID, visible: visible)

        case .engineSetAudioDelay(let sessionID, let delay):
            engine.setAudioDelay(sessionID: sessionID, delay: delay)

        case .engineSetSubtitleDelay(let sessionID, let delay):
            engine.setSubtitleDelay(sessionID: sessionID, delay: delay)

        case .engineApplyListeningProfile(let sessionID, let profile, let useManualFade, let requestID):
            let policy = MPVAudioPolicy.makePolicy(for: profile, useManualFade: useManualFade)
            engine.applyListeningPolicy(sessionID: sessionID, policy: policy, requestID: requestID)

        case .engineApplyVideoPreset(let sessionID, let preset):
            engine.applyVideoPreset(sessionID: sessionID, preset: preset)

        case .engineApplyCaptionAppearance(let appearance):
            engine.applyCaptionAppearance(appearance)

        case .engineQueryCurrentPosition(let sessionID, let replayID):
            Task { [weak self] in
                guard let self, let pos = await self.engine.queryCurrentPosition(sessionID: sessionID) else { return }
                self.process(.replayBoundaryCheck(sessionID: sessionID, replayID: replayID, observedPosition: pos))
            }

        case .scheduleReplaySeekTimeout(let sessionID, let replayID, let ms):
            replayTimeoutTasks[replayID]?.cancel()
            replayTimeoutTasks[replayID] = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(ms))
                guard !Task.isCancelled, let self else { return }
                self.process(.replaySeekTimedOut(sessionID: sessionID, replayID: replayID))
            }

        case .cancelReplaySeekTimeout(_, let replayID):
            replayTimeoutTasks.removeValue(forKey: replayID)?.cancel()

        case .startReplayBoundaryMonitor(let sessionID, let replayID, _):
            replayBoundaryTasks[replayID]?.cancel()
            // Spec Page 8 & 14: Check engine position at up to 30 Hz during replay, independent of UI refresh,
            // so even a hidden or throttled window restores accurately at anchor A.
            replayBoundaryTasks[replayID] = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(33))
                    guard !Task.isCancelled, let self else { break }
                    if let pos = await self.engine.queryCurrentPosition(sessionID: sessionID) {
                        self.process(.replayBoundaryCheck(
                            sessionID: sessionID,
                            replayID: replayID,
                            observedPosition: pos
                        ))
                    }
                    if case .replaying(let activePlan, _, _, _, _) = self.coreState.replayState,
                       activePlan.id == replayID {
                        continue
                    } else {
                        break
                    }
                }
            }

        case .stopReplayBoundaryMonitor(_, let replayID):
            replayBoundaryTasks.removeValue(forKey: replayID)?.cancel()

        case .startSpeechAnalysis(let sessionID, let rev, let filePath, let track, let startTime, let initialPos):
            speechAnalyzer?.start(
                sessionID: sessionID,
                trackRevision: rev,
                filePath: filePath,
                track: track,
                demuxerStartTime: startTime,
                initialPosition: initialPos,
                denoiseBeforeVAD: coreState.userProfile == .voiceIsolation
            )

        case .updateSpeechAnalysisPlayhead(let sessionID, let rev, let position, let isSeek):
            speechAnalyzer?.updatePlayhead(
                sessionID: sessionID,
                trackRevision: rev,
                position: position,
                isSeek: isSeek
            )

        case .cancelSpeechAnalysis(let sessionID):
            speechAnalyzer?.cancel(sessionID: sessionID)

        case .persistResumeProgress:
            // Zero-history privacy: never persist resume progress or watched file records.
            break

        case .persistTrackSelection:
            // Zero-history privacy: never persist per-file track records.
            break

        case .releaseSessionLease(let sessionID):
            activeURLBySession.removeValue(forKey: sessionID)
            // Delay slightly after stop/cancel dispatch so background decoder closes file handle first.
            let manager = leaseManager
            Task {
                try? await Task.sleep(for: .milliseconds(150))
                manager.release(sessionID: sessionID)
            }

        case .announceVoiceOver(let announcement):
            // Spec Page 17: Announce replay once without reading playhead at every update.
            let info: [NSAccessibility.NotificationUserInfoKey: Any] = [
                .announcement: announcement,
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ]
            if let window = NSApp.keyWindow {
                NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: info)
            }
        }
    }

    // MARK: - Background Loops

    private func startEngineEventLoop() {
        eventLoopTask = Task { [weak self] in
            guard let self else { return }
            for await engineEvent in self.engine.events {
                if Task.isCancelled { break }
                self.process(.engine(engineEvent))
            }
        }
    }

    private func scheduleToastDismiss() {
        toastDismissTask?.cancel()
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2200))
            guard !Task.isCancelled, let self else { return }
            self.process(.intent(.dismissNotice))
        }
    }

    // MARK: - Supported Content Types

    private static var allowedVideoContentTypes: [UTType] {
        var types: [UTType] = [.movie, .mpeg4Movie, .quickTimeMovie, .avi]
        if let mkv = UTType(filenameExtension: "mkv") { types.append(mkv) }
        if let webm = UTType(filenameExtension: "webm") { types.append(webm) }
        if let m4v = UTType(filenameExtension: "m4v") { types.append(m4v) }
        return types
    }

    private static var allowedSubtitleContentTypes: [UTType] {
        var types: [UTType] = []
        for ext in ["srt", "vtt", "ass", "ssa"] {
            if let t = UTType(filenameExtension: ext) {
                types.append(t)
            }
        }
        return types.isEmpty ? [.plainText] : types
    }
}
