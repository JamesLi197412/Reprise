import CFFmpeg
import CLibMPV
import Foundation
import Listening
import PlaybackCore

/// Concrete `PlaybackEngine` owning the sole `mpv_handle` on a dedicated serial engine queue.
///
/// Lifecycle & Threading Contract (Pages 6 & 14):
/// - All `mpv_*` calls execute on `engineQueue`.
/// - Wakeup callback ONLY signals `engineQueue` and returns immediately.
/// - `mpv_wait_event(handle, 0)` is drained until `MPV_EVENT_NONE`; borrowed payloads are copied
///   into owned `Sendable` `EngineEvent`s before the next `mpv_wait_event` call.
/// - Callback context stays alive until shutdown completes.
/// - Teardown quiesces callbacks, drains render work, frees `mpv_render_context` BEFORE
///   calling `mpv_terminate_destroy(handle)`.
public final class MPVPlaybackEngine: PlaybackEngine, @unchecked Sendable {
    private final class WakeupBox: @unchecked Sendable {
        weak var engine: MPVPlaybackEngine?
        init(engine: MPVPlaybackEngine) {
            self.engine = engine
        }
    }

    private struct PendingReply {
        let sessionID: SessionID
        let requestID: RequestID
        let kind: ReplyKind
    }

    private enum ReplyKind {
        case standard
        case audioFilter(profile: ListeningProfile)
    }

    public let events: AsyncStream<EngineEvent>
    public let preferredRenderMode: PreferredRenderMode
    public let renderOwner: MPVRenderOwner

    private let continuation: AsyncStream<EngineEvent>.Continuation
    private let engineQueue = DispatchQueue(label: "com.jamesli.Reprise.mpvEngine", qos: .userInitiated)
    private let handleLock = NSLock()

    private var handle: OpaquePointer?
    private var wakeupBox: WakeupBox?
    private var isShutDown = false

    private struct PendingLoadRequest {
        let sessionID: SessionID
        let filePath: String
        let startPaused: Bool
    }
    private var pendingLoad: PendingLoadRequest?

    private var activeSessionID: SessionID = .none
    private var activeFilename: String = ""
    private var currentVolume: Double = 1.0
    private var currentMuted: Bool = false

    // Command reply matching (`reply_userdata` -> tagged session/request)
    private var nextUserData: UInt64 = 100
    private var pendingReplies: [UInt64: PendingReply] = [:]

    // Cached subtitle cue state to avoid duplicate emissions
    private var lastEmittedSubText: String = ""
    private var lastEmittedSubStartUs: Int64 = -1

    // Decoder telemetry
    private var lastActiveDecoder: String?
    private var lastDroppedFrames: Int64 = 0

    // Optional OpenGL context activation hook for clean teardown
    private var glTeardownHook: (@Sendable (() -> Void) -> Void)?

    private let debugLogToStderr: Bool

    public init(preferredRenderMode: PreferredRenderMode = .auto, debugLogToStderr: Bool = false) {
        self.preferredRenderMode = preferredRenderMode
        self.debugLogToStderr = debugLogToStderr
        var cont: AsyncStream<EngineEvent>.Continuation!
        self.events = AsyncStream<EngineEvent>(bufferingPolicy: .unbounded) { continuation in
            cont = continuation
        }
        self.continuation = cont

        let eventContinuation = cont!
        self.renderOwner = MPVRenderOwner { backend, warning in
            eventContinuation.yield(.renderBackendChanged(backend, warning: warning))
        }

        engineQueue.sync {
            self.createAndInitializeHandle()
        }
    }

    deinit {
        shutdown()
    }

    /// Creates a persistent `MPVVideoNSView` bound to this engine's `renderOwner`.
    @MainActor
    public func makeVideoView() -> MPVVideoNSView {
        MPVVideoNSView(engine: self)
    }

    func registerGLTeardownHook(_ hook: @escaping @Sendable (() -> Void) -> Void) {
        engineQueue.async { [weak self] in
            self?.glTeardownHook = hook
        }
    }

    /// Initializes libmpv's OpenGL render context directly ON THE CALLING THREAD while its
    /// `CGLContextObj` is locked and current (never hopping to `engineQueue`!).
    @discardableResult
    public func attachOpenGLContextOnCurrentThread() -> Bool {
        handleLock.lock()
        let mpv = isShutDown ? nil : handle
        handleLock.unlock()

        guard let mpv else { return false }
        let ok = renderOwner.initializeOpenGLOnCurrentThread(mpvHandle: mpv)
        if ok {
            engineQueue.async { [weak self] in
                self?.flushPendingLoadOnQueue()
            }
        }
        return ok
    }

    /// Activates the diagnostic/fallback Software Bitmap renderer (also used in headless integration tests).
    @discardableResult
    public func activateSoftwareFallback(warning: String? = nil) -> Bool {
        handleLock.lock()
        let mpv = isShutDown ? nil : handle
        handleLock.unlock()

        guard let mpv else { return false }
        let ok = renderOwner.initializeSoftwareFallback(mpvHandle: mpv, warning: warning)
        if ok {
            engineQueue.async { [weak self] in
                self?.flushPendingLoadOnQueue()
            }
        }
        return ok
    }

    // MARK: - PlaybackEngine Commands

    public func loadFile(sessionID: SessionID, filePath: String, startPaused: Bool) {
        engineQueue.async { [weak self] in
            guard let self, !self.isShutDown, let mpv = self.handle else { return }

            // Spec Page 6 & mpv/render.h: Create the render context BEFORE loading media!
            if self.renderOwner.backend == .unavailable {
                if self.preferredRenderMode == .softwareFallback {
                    _ = self.renderOwner.initializeSoftwareFallback(mpvHandle: mpv, warning: nil)
                } else {
                    self.pendingLoad = PendingLoadRequest(
                        sessionID: sessionID,
                        filePath: filePath,
                        startPaused: startPaused
                    )
                    // Trigger layer display so CAOpenGLLayer creates its CGLContext immediately.
                    self.renderOwner.requestHostRedraw()
                    // Safety fallback: if OpenGL still hasn't attached within 1.0 s, fall back to SW renderer.
                    self.engineQueue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                        guard let self, !self.isShutDown, let pending = self.pendingLoad, pending.sessionID == sessionID else {
                            return
                        }
                        if self.renderOwner.backend == .unavailable, let mpv = self.handle {
                            _ = self.renderOwner.initializeSoftwareFallback(
                                mpvHandle: mpv,
                                warning: "OpenGL surface did not initialize in time; using software bitmap renderer."
                            )
                        }
                        self.flushPendingLoadOnQueue()
                    }
                    return
                }
            }

            self.executeLoadFileOnQueue(mpv: mpv, sessionID: sessionID, filePath: filePath, startPaused: startPaused)
        }
    }

    private func flushPendingLoadOnQueue() {
        guard !isShutDown, let mpv = handle, let pending = pendingLoad else { return }
        pendingLoad = nil
        executeLoadFileOnQueue(
            mpv: mpv,
            sessionID: pending.sessionID,
            filePath: pending.filePath,
            startPaused: pending.startPaused
        )
    }

    private func executeLoadFileOnQueue(
        mpv: OpaquePointer,
        sessionID: SessionID,
        filePath: String,
        startPaused: Bool
    ) {
        self.activeSessionID = sessionID
        self.activeFilename = URL(fileURLWithPath: filePath).lastPathComponent
        self.lastEmittedSubText = ""
        self.lastEmittedSubStartUs = -1

        // Spec Page 6: Start paused, pass authorized absolute local path as separate argument to loadfile.
        self.setFlagProperty(mpv, name: "pause", value: startPaused)
        self.sendCommandAsync(mpv, args: ["loadfile", filePath, "replace"], reply: nil)
    }

    public func stop(sessionID: SessionID) {
        engineQueue.async { [weak self] in
            guard let self, !self.isShutDown, let mpv = self.handle else { return }
            guard sessionID == self.activeSessionID || self.activeSessionID == .none else { return }
            self.sendCommandAsync(mpv, args: ["stop"], reply: nil)
            self.activeSessionID = .none
            self.lastEmittedSubText = ""
            self.lastEmittedSubStartUs = -1
        }
    }

    public func addExternalSubtitle(
        sessionID: SessionID,
        filePath: String,
        title: String? = nil,
        language: String? = nil
    ) {
        engineQueue.async { [weak self] in
            guard let self, !self.isShutDown, let mpv = self.handle, sessionID == self.activeSessionID else { return }
            var args = ["sub-add", filePath, "select"]
            if let title, !title.isEmpty {
                args.append(title)
                if let language, !language.isEmpty {
                    args.append(language)
                }
            }
            self.sendCommandAsync(mpv, args: args, reply: nil)
        }
    }

    public func setPaused(sessionID: SessionID, paused: Bool, requestID: RequestID) {
        engineQueue.async { [weak self] in
            guard let self, !self.isShutDown, let mpv = self.handle, sessionID == self.activeSessionID else { return }
            let ud = self.registerReply(PendingReply(sessionID: sessionID, requestID: requestID, kind: .standard))
            var flag: Int32 = paused ? 1 : 0
            let err = mpv_set_property_async(mpv, ud, "pause", MPV_FORMAT_FLAG, &flag)
            if err < 0 {
                self.pendingReplies.removeValue(forKey: ud)
                self.continuation.yield(.commandReply(
                    sessionID: sessionID,
                    requestID: requestID,
                    succeeded: false,
                    errorMessage: String(cString: mpv_error_string(err))
                ))
            }
        }
    }

    public func seek(sessionID: SessionID, target: MediaTime, exact: Bool, requestID: RequestID) {
        engineQueue.async { [weak self] in
            guard let self, !self.isShutDown, let mpv = self.handle, sessionID == self.activeSessionID else { return }
            let targetStr = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), target.seconds)
            let mode = exact ? "absolute+exact" : "absolute"
            let reply = PendingReply(sessionID: sessionID, requestID: requestID, kind: .standard)
            self.sendCommandAsync(mpv, args: ["seek", targetStr, mode], reply: reply)
        }
    }

    public func setSpeed(sessionID: SessionID, speed: Double, requestID: RequestID) {
        engineQueue.async { [weak self] in
            guard let self, !self.isShutDown, let mpv = self.handle, sessionID == self.activeSessionID else { return }
            let ud = self.registerReply(PendingReply(sessionID: sessionID, requestID: requestID, kind: .standard))
            var val = speed
            let err = mpv_set_property_async(mpv, ud, "speed", MPV_FORMAT_DOUBLE, &val)
            if err < 0 {
                self.pendingReplies.removeValue(forKey: ud)
                self.continuation.yield(.commandReply(
                    sessionID: sessionID,
                    requestID: requestID,
                    succeeded: false,
                    errorMessage: String(cString: mpv_error_string(err))
                ))
            }
        }
    }

    public func setVolume(sessionID: SessionID, volume: Double, muted: Bool) {
        engineQueue.async { [weak self] in
            guard let self, !self.isShutDown, let mpv = self.handle else { return }
            // Keep app volume strictly at or below unity (0...100 in mpv scale).
            let clamped = max(0.0, min(1.0, volume))
            self.currentVolume = clamped
            self.currentMuted = muted
            var mpvVol = clamped * 100.0
            _ = mpv_set_property(mpv, "volume", MPV_FORMAT_DOUBLE, &mpvVol)
            self.setFlagProperty(mpv, name: "mute", value: muted)
        }
    }

    public func selectAudioTrack(sessionID: SessionID, trackID: Int) {
        engineQueue.async { [weak self] in
            guard let self, !self.isShutDown, let mpv = self.handle, sessionID == self.activeSessionID else { return }
            var idVal = Int64(trackID)
            _ = mpv_set_property(mpv, "aid", MPV_FORMAT_INT64, &idVal)
        }
    }

    public func selectSubtitleTrack(sessionID: SessionID, trackID: Int?) {
        engineQueue.async { [weak self] in
            guard let self, !self.isShutDown, let mpv = self.handle, sessionID == self.activeSessionID else { return }
            self.lastEmittedSubText = ""
            self.lastEmittedSubStartUs = -1
            if let trackID {
                var idVal = Int64(trackID)
                _ = mpv_set_property(mpv, "sid", MPV_FORMAT_INT64, &idVal)
            } else {
                _ = mpv_set_property_string(mpv, "sid", "no")
            }
        }
    }

    public func setSubtitleVisibility(sessionID: SessionID, visible: Bool) {
        engineQueue.async { [weak self] in
            guard let self, !self.isShutDown, let mpv = self.handle, sessionID == self.activeSessionID else { return }
            self.setFlagProperty(mpv, name: "sub-visibility", value: visible)
        }
    }

    public func setAudioDelay(sessionID: SessionID, delay: MediaTime) {
        engineQueue.async { [weak self] in
            guard let self, !self.isShutDown, let mpv = self.handle, sessionID == self.activeSessionID else { return }
            var secs = delay.seconds
            _ = mpv_set_property(mpv, "audio-delay", MPV_FORMAT_DOUBLE, &secs)
        }
    }

    public func setSubtitleDelay(sessionID: SessionID, delay: MediaTime) {
        engineQueue.async { [weak self] in
            guard let self, !self.isShutDown, let mpv = self.handle, sessionID == self.activeSessionID else { return }
            self.lastEmittedSubText = ""
            self.lastEmittedSubStartUs = -1
            var secs = delay.seconds
            _ = mpv_set_property(mpv, "sub-delay", MPV_FORMAT_DOUBLE, &secs)
        }
    }

    public func applyListeningPolicy(sessionID: SessionID, policy: MPVAudioPolicy, requestID: RequestID) {
        engineQueue.async { [weak self] in
            guard let self, !self.isShutDown, let mpv = self.handle, sessionID == self.activeSessionID else { return }

            let shouldFade = policy.useManualFade && !self.currentMuted && self.currentVolume > 0.01
            let savedVolume = self.currentVolume * 100.0

            if shouldFade {
                var ducked = savedVolume * 0.15
                _ = mpv_set_property(mpv, "volume", MPV_FORMAT_DOUBLE, &ducked)
                usleep(useconds_t(policy.fadeHalfDurationMs * 1000))
            }

            // Always remove only Reprise's application-owned filter label first.
            _ = self.sendCommandSync(mpv, args: policy.mpvRemoveCommand)

            if let addCmd = policy.mpvAddCommand {
                let err = self.sendCommandSync(mpv, args: addCmd)
                if err < 0 {
                    // Spec Page 11: A rejected graph falls back to Original cleanly.
                    _ = self.sendCommandSync(mpv, args: policy.mpvRemoveCommand)
                    let msg = String(cString: mpv_error_string(err))
                    self.continuation.yield(.audioFilterRejected(
                        sessionID: sessionID,
                        profile: policy.profile,
                        reason: msg
                    ))
                    self.continuation.yield(.commandReply(
                        sessionID: sessionID,
                        requestID: requestID,
                        succeeded: false,
                        errorMessage: msg
                    ))
                } else {
                    self.continuation.yield(.commandReply(
                        sessionID: sessionID,
                        requestID: requestID,
                        succeeded: true,
                        errorMessage: nil
                    ))
                }
            } else {
                self.continuation.yield(.commandReply(
                    sessionID: sessionID,
                    requestID: requestID,
                    succeeded: true,
                    errorMessage: nil
                ))
            }

            if shouldFade {
                usleep(useconds_t(policy.fadeHalfDurationMs * 1000))
                var restoreVol = self.currentVolume * 100.0
                _ = mpv_set_property(mpv, "volume", MPV_FORMAT_DOUBLE, &restoreVol)
            }
        }
    }

    public func applyVideoPreset(sessionID: SessionID, preset: VideoPreset) {
        engineQueue.async { [weak self] in
            guard let self, !self.isShutDown, let mpv = self.handle else { return }
            let policy = MPVVideoPolicy.makePolicy(for: preset)

            self.setFlagProperty(mpv, name: "deband", value: policy.debandEnabled)
            var iters = Int64(policy.debandIterations)
            _ = mpv_set_property(mpv, "deband-iterations", MPV_FORMAT_INT64, &iters)
            var threshold = policy.debandThreshold
            _ = mpv_set_property(mpv, "deband-threshold", MPV_FORMAT_DOUBLE, &threshold)
            var range = policy.debandRange
            _ = mpv_set_property(mpv, "deband-range", MPV_FORMAT_DOUBLE, &range)
            var grain = policy.debandGrain
            _ = mpv_set_property(mpv, "deband-grain", MPV_FORMAT_DOUBLE, &grain)

            var sharpen = policy.sharpen
            _ = mpv_set_property(mpv, "sharpen", MPV_FORMAT_DOUBLE, &sharpen)
            var contrast = policy.contrast
            _ = mpv_set_property(mpv, "contrast", MPV_FORMAT_DOUBLE, &contrast)
            var saturation = policy.saturation
            _ = mpv_set_property(mpv, "saturation", MPV_FORMAT_DOUBLE, &saturation)

            _ = mpv_set_property_string(mpv, "scale", policy.lumaScaler)
            _ = mpv_set_property_string(mpv, "cscale", policy.chromaScaler)
            self.setFlagProperty(mpv, name: "sigmoid-upscaling", value: policy.sigmoidUpscaling)
        }
    }

    public func applyCaptionAppearance(_ appearance: CaptionAppearanceSettings) {
        engineQueue.async { [weak self] in
            guard let self, !self.isShutDown, let mpv = self.handle else { return }
            var fontSize = Int64(appearance.fontSize)
            _ = mpv_set_property(mpv, "sub-font-size", MPV_FORMAT_INT64, &fontSize)

            // Safe-area bottom position: 100 - bottomSafeAreaPercent keeps clear space above transport.
            var subPos = Int64(max(70, min(100, 100 - appearance.bottomSafeAreaPercent)))
            _ = mpv_set_property(mpv, "sub-pos", MPV_FORMAT_INT64, &subPos)

            let alpha = max(0.0, min(1.0, appearance.backgroundOpacity))
            let bgColor = String(format: "0.0/0.0/0.0/%.2f", locale: Locale(identifier: "en_US_POSIX"), alpha)
            _ = mpv_set_property_string(mpv, "sub-back-color", bgColor)
            _ = mpv_set_property_string(mpv, "sub-ass-override", appearance.preserveASSLayout ? "no" : "force")
        }
    }

    public func queryCurrentPosition(sessionID: SessionID) async -> MediaTime? {
        await withCheckedContinuation { continuation in
            engineQueue.async { [weak self] in
                guard let self,
                      !self.isShutDown,
                      let mpv = self.handle,
                      sessionID == self.activeSessionID else {
                    continuation.resume(returning: nil)
                    return
                }
                var seconds: Double = 0
                let err = mpv_get_property(mpv, "time-pos", MPV_FORMAT_DOUBLE, &seconds)
                if err >= 0 && seconds.isFinite {
                    continuation.resume(returning: MediaTime(seconds: seconds))
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Spec Page 6 Close ordering:
    /// Stop playback -> quiesce callbacks -> drain render work -> free render context -> destroy mpv core.
    public func shutdown() {
        engineQueue.sync {
            guard !isShutDown else { return }
            handleLock.lock()
            isShutDown = true
            let mpv = handle
            handleLock.unlock()

            pendingLoad = nil

            if let mpv {
                _ = sendCommandSync(mpv, args: ["stop"])
                mpv_set_wakeup_callback(mpv, nil, nil)
            }

            let hook = glTeardownHook
            glTeardownHook = nil
            renderOwner.teardown(withCurrentGLContext: hook)

            if let mpv {
                handleLock.lock()
                handle = nil
                handleLock.unlock()
                mpv_terminate_destroy(mpv)
            }

            wakeupBox = nil
            pendingReplies.removeAll()
            continuation.yield(.shutdown)
            continuation.finish()
        }
    }

    // MARK: - Initialization & Capability Probe

    private func createAndInitializeHandle() {
        // libmpv requires C locale for numeric formatting.
        setlocale(LC_NUMERIC, "C")

        guard let mpv = mpv_create() else {
            continuation.yield(.renderBackendChanged(.unavailable, warning: "Failed to create libmpv handle."))
            return
        }

        // Spec Page 6 & 17 Create: Disable user config, all built-in Lua/JS scripts (avoids LuaJIT under
        // Hardened Runtime), URL helpers, auto-loading adjacent files, and built-in controls.
        let options: [(String, String)] = [
            ("config", "no"),
            ("load-scripts", "no"),
            ("load-auto-profiles", "no"),
            ("load-commands", "no"),
            ("load-console", "no"),
            ("load-context-menu", "no"),
            ("load-positioning", "no"),
            ("load-select", "no"),
            ("load-stats-overlay", "no"),
            ("autoload-files", "no"),
            ("ytdl", "no"),
            ("sub-auto", "no"),
            ("audio-file-auto", "no"),
            ("osc", "no"),
            ("osd-bar", "no"),
            ("osd-level", "0"),
            ("input-default-bindings", "no"),
            ("input-vo-keyboard", "no"),
            ("terminal", "no"),
            ("vo", "libmpv"),
            ("idle", "yes"),
            ("keep-open", "yes"),
            ("pause", "yes"),
            ("audio-channels", "stereo"),
            ("audio-spdif", ""),
            ("audio-pitch-correction", "yes"),
            ("hwdec", "videotoolbox-copy"),
            ("hwdec-codecs", "all"),
            ("sub-speed", "1.0"),
            ("sub-ass", "yes"),
            ("sub-ass-override", "no"),
            ("volume-max", "100"),
            ("demuxer-max-bytes", "64MiB")
        ]
        for (key, value) in options {
            _ = mpv_set_option_string(mpv, key, value)
        }

        let initErr = mpv_initialize(mpv)
        guard initErr >= 0 else {
            let errText = String(cString: mpv_error_string(initErr))
            mpv_terminate_destroy(mpv)
            continuation.yield(.renderBackendChanged(.unavailable, warning: "Failed to initialize libmpv: \(errText)"))
            return
        }

        handleLock.lock()
        self.handle = mpv
        handleLock.unlock()
        _ = mpv_request_log_messages(mpv, debugLogToStderr ? "v" : "warn")

        // Observe core transport, track, subtitle, and telemetry properties.
        mpv_observe_property(mpv, 1, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(mpv, 2, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(mpv, 3, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(mpv, 4, "track-list", MPV_FORMAT_NODE)
        mpv_observe_property(mpv, 5, "sub-text", MPV_FORMAT_STRING)
        mpv_observe_property(mpv, 6, "hwdec-current", MPV_FORMAT_STRING)
        mpv_observe_property(mpv, 7, "frame-drop-count", MPV_FORMAT_INT64)

        let box = WakeupBox(engine: self)
        self.wakeupBox = box
        let opaque = Unmanaged.passUnretained(box).toOpaque()
        mpv_set_wakeup_callback(mpv, { rawPtr in
            guard let rawPtr else { return }
            let box = Unmanaged<WakeupBox>.fromOpaque(rawPtr).takeUnretainedValue()
            box.engine?.scheduleEventDrain()
        }, opaque)

        if preferredRenderMode == .softwareFallback {
            _ = renderOwner.initializeSoftwareFallback(mpvHandle: mpv, warning: nil)
        }

        let capabilities = probeCapabilities(mpv: mpv)
        continuation.yield(.capabilitiesDetected(capabilities))
    }

    private func probeCapabilities(mpv: OpaquePointer) -> EngineCapabilities {
        let apiRaw = mpv_client_api_version()
        let major = (apiRaw >> 16) & 0xFFFF
        let minor = apiRaw & 0xFFFF
        let apiStr = "\(major).\(minor)"

        let mpvVer = getStringProperty(mpv, name: "mpv-version") ?? "Unknown"
        var ffBuf = [CChar](repeating: 0, count: 256)
        reprise_ffmpeg_version_summary(&ffBuf, ffBuf.count)
        let ffSummary = String(
            decoding: ffBuf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )

        let missingFilters = ListeningGraphBuilder.requiredFFmpegFilters.filter { filterName in
            !reprise_ffmpeg_has_filter(filterName)
        }

        let hasVT = reprise_ffmpeg_has_videotoolbox()
        let hasNeural = reprise_ffmpeg_has_filter(ListeningGraphBuilder.neuralDenoiserFilterName) &&
            (ListeningGraphBuilder.bundledRNNoiseModelPath != nil)
        var subAssFlag: Int32 = 0
        let hasLibass = mpv_get_property(mpv, "sub-ass", MPV_FORMAT_FLAG, &subAssFlag) >= 0

        return EngineCapabilities(
            mpvClientAPIVersion: apiStr,
            mpvVersion: mpvVer,
            ffmpegSummary: ffSummary,
            hasLibass: hasLibass,
            hasVideoToolbox: hasVT,
            hasNeuralDenoiser: hasNeural,
            missingAudioFilters: missingFilters,
            renderBackend: renderOwner.backend,
            activeDecoder: nil,
            droppedFrames: 0
        )
    }

    // MARK: - Event Loop (Page 14)

    private func scheduleEventDrain() {
        engineQueue.async { [weak self] in
            self?.drainEventsOnQueue()
        }
    }

    private func drainEventsOnQueue() {
        guard !isShutDown, let mpv = handle else { return }

        while !isShutDown {
            guard let eventPtr = mpv_wait_event(mpv, 0) else { break }
            let event = eventPtr.pointee
            if event.event_id == MPV_EVENT_NONE {
                break
            }
            handleEventOnQueue(mpv: mpv, eventPtr: eventPtr)
        }
    }

    private func handleEventOnQueue(mpv: OpaquePointer, eventPtr: UnsafePointer<mpv_event>) {
        let event = eventPtr.pointee
        switch event.event_id {
        case MPV_EVENT_FILE_LOADED:
            handleFileLoadedEvent(mpv: mpv)

        case MPV_EVENT_PLAYBACK_RESTART:
            let pos = getDoubleProperty(mpv, name: "time-pos").map { MediaTime(seconds: $0) }
            if activeSessionID != .none {
                continuation.yield(.playbackRestart(sessionID: activeSessionID, position: pos))
            }

        case MPV_EVENT_SEEK:
            if activeSessionID != .none {
                continuation.yield(.seekCompleted(sessionID: activeSessionID))
            }

        case MPV_EVENT_COMMAND_REPLY, MPV_EVENT_SET_PROPERTY_REPLY:
            let ud = event.reply_userdata
            if let pending = pendingReplies.removeValue(forKey: ud) {
                let succeeded = event.error >= 0
                let errMsg = succeeded ? nil : String(cString: mpv_error_string(event.error))
                if case .audioFilter(let profile) = pending.kind, !succeeded {
                    continuation.yield(.audioFilterRejected(
                        sessionID: pending.sessionID,
                        profile: profile,
                        reason: errMsg ?? "Unknown filter error"
                    ))
                }
                continuation.yield(.commandReply(
                    sessionID: pending.sessionID,
                    requestID: pending.requestID,
                    succeeded: succeeded,
                    errorMessage: errMsg
                ))
            }

        case MPV_EVENT_PROPERTY_CHANGE:
            guard let dataPtr = event.data else { return }
            let prop = dataPtr.assumingMemoryBound(to: mpv_event_property.self)
            handlePropertyChangeEvent(mpv: mpv, prop: prop)

        case MPV_EVENT_END_FILE:
            let reason = reprise_mpv_event_end_file_reason(eventPtr)
            let errCode = reprise_mpv_event_end_file_error(eventPtr)
            guard activeSessionID != .none else { return }
            if reason == Int32(MPV_END_FILE_REASON_EOF.rawValue) {
                continuation.yield(.endOfFile(sessionID: activeSessionID))
            } else if reason == Int32(MPV_END_FILE_REASON_ERROR.rawValue) {
                let reasonText = errCode != 0
                    ? String(cString: mpv_error_string(errCode))
                    : "The file could not be opened or decoded."
                continuation.yield(.fileLoadFailed(
                    sessionID: activeSessionID,
                    filename: activeFilename,
                    reason: reasonText
                ))
            }

        case MPV_EVENT_QUEUE_OVERFLOW:
            // Spec Page 14: Resynchronize properties after event overflow.
            resynchronizeProperties(mpv: mpv)

        case MPV_EVENT_LOG_MESSAGE:
            if let textPtr = reprise_mpv_event_log_text(eventPtr) {
                let msg = String(cString: textPtr)
                if debugLogToStderr {
                    let prefix = reprise_mpv_event_log_prefix(eventPtr).map { String(cString: $0) } ?? "mpv"
                    fputs("[\(prefix)] \(msg)", stderr)
                }
                if activeSessionID != .none {
                    let lowered = msg.lowercased()
                    if lowered.contains("error decoding audio") ||
                        lowered.contains("could not open audio decoder") ||
                        lowered.contains("failed to initialize an audio decoder") {
                        continuation.yield(.audioTrackDecodeFailed(
                            sessionID: activeSessionID,
                            trackID: nil,
                            reason: msg.trimmingCharacters(in: .whitespacesAndNewlines)
                        ))
                    }
                }
            }

        case MPV_EVENT_SHUTDOWN:
            continuation.yield(.shutdown)

        default:
            break
        }
    }

    private func handleFileLoadedEvent(mpv: OpaquePointer) {
        guard activeSessionID != .none else { return }
        let tracks = fetchTrackList(mpv: mpv)
        let duration = getDoubleProperty(mpv, name: "duration").map { MediaTime(seconds: $0) } ?? .zero
        let seekable = getFlagProperty(mpv, name: "seekable") ?? false
        let startTime = getDoubleProperty(mpv, name: "demuxer-start-time").map { MediaTime(seconds: $0) } ?? .zero

        continuation.yield(.fileLoaded(
            sessionID: activeSessionID,
            tracks: tracks,
            duration: duration,
            isSeekable: seekable,
            demuxerStartTime: startTime
        ))
    }

    private func handlePropertyChangeEvent(mpv: OpaquePointer, prop: UnsafePointer<mpv_event_property>) {
        guard activeSessionID != .none, let namePtr = prop.pointee.name else { return }
        let name = String(cString: namePtr)

        switch name {
        case "time-pos":
            var seconds: Double = 0
            if reprise_mpv_event_property_double(prop, &seconds), seconds.isFinite {
                continuation.yield(.positionChanged(
                    sessionID: activeSessionID,
                    position: MediaTime(seconds: seconds)
                ))
            }

        case "pause":
            var flag = false
            if reprise_mpv_event_property_flag(prop, &flag) {
                continuation.yield(.pauseStateChanged(sessionID: activeSessionID, isPaused: flag))
            }

        case "paused-for-cache":
            var flag = false
            if reprise_mpv_event_property_flag(prop, &flag) {
                continuation.yield(.bufferingChanged(sessionID: activeSessionID, isBuffering: flag))
            }

        case "track-list":
            if let node = reprise_mpv_event_property_node(prop) {
                let tracks = MPVTrackParser.parseTrackList(from: node)
                continuation.yield(.tracksChanged(sessionID: activeSessionID, tracks: tracks))
            }

        case "sub-text":
            if let textPtr = reprise_mpv_event_property_string(prop) {
                let text = String(cString: textPtr).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                let rawStartSec = getDoubleProperty(mpv, name: "sub-start")
                    ?? getDoubleProperty(mpv, name: "time-pos")
                    ?? 0
                let rawEndSec = getDoubleProperty(mpv, name: "sub-end")
                let startTime = MediaTime(seconds: rawStartSec)
                let endTime = rawEndSec.flatMap { endSec -> MediaTime? in
                    guard endSec.isFinite && endSec >= rawStartSec else { return nil }
                    return MediaTime(seconds: endSec)
                }
                // Deduplicate identical cue updates while allowing updated end timestamps.
                if text != lastEmittedSubText || startTime.microseconds != lastEmittedSubStartUs {
                    lastEmittedSubText = text
                    lastEmittedSubStartUs = startTime.microseconds
                    continuation.yield(.subtitleCueObserved(
                        sessionID: activeSessionID,
                        rawStart: startTime,
                        rawEnd: endTime,
                        plainText: text
                    ))
                }
            }

        case "hwdec-current":
            if let ptr = reprise_mpv_event_property_string(prop) {
                let decoder = String(cString: ptr)
                lastActiveDecoder = decoder.isEmpty || decoder == "no" ? "software" : decoder
                continuation.yield(.decoderStatsChanged(
                    sessionID: activeSessionID,
                    activeDecoder: lastActiveDecoder,
                    droppedFrames: lastDroppedFrames
                ))
            }

        case "frame-drop-count":
            var count: Int64 = 0
            if reprise_mpv_event_property_int64(prop, &count) {
                lastDroppedFrames = count
                continuation.yield(.decoderStatsChanged(
                    sessionID: activeSessionID,
                    activeDecoder: lastActiveDecoder,
                    droppedFrames: lastDroppedFrames
                ))
            }

        default:
            break
        }
    }

    private func resynchronizeProperties(mpv: OpaquePointer) {
        guard activeSessionID != .none else { return }
        if let pos = getDoubleProperty(mpv, name: "time-pos") {
            continuation.yield(.positionChanged(sessionID: activeSessionID, position: MediaTime(seconds: pos)))
        }
        if let paused = getFlagProperty(mpv, name: "pause") {
            continuation.yield(.pauseStateChanged(sessionID: activeSessionID, isPaused: paused))
        }
        if let buffering = getFlagProperty(mpv, name: "paused-for-cache") {
            continuation.yield(.bufferingChanged(sessionID: activeSessionID, isBuffering: buffering))
        }
        let tracks = fetchTrackList(mpv: mpv)
        if !tracks.isEmpty {
            continuation.yield(.tracksChanged(sessionID: activeSessionID, tracks: tracks))
        }
    }

    // MARK: - libmpv Low-Level Helpers

    private func fetchTrackList(mpv: OpaquePointer) -> [MediaTrack] {
        var node = mpv_node()
        let err = mpv_get_property(mpv, "track-list", MPV_FORMAT_NODE, &node)
        guard err >= 0 else { return [] }
        defer { mpv_free_node_contents(&node) }
        return withUnsafePointer(to: &node) { ptr in
            MPVTrackParser.parseTrackList(from: ptr)
        }
    }

    private func getStringProperty(_ mpv: OpaquePointer, name: String) -> String? {
        guard let cStr = mpv_get_property_string(mpv, name) else { return nil }
        defer { mpv_free(cStr) }
        return String(cString: cStr)
    }

    private func getDoubleProperty(_ mpv: OpaquePointer, name: String) -> Double? {
        var value: Double = 0
        guard mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &value) >= 0, value.isFinite else {
            return nil
        }
        return value
    }

    private func getFlagProperty(_ mpv: OpaquePointer, name: String) -> Bool? {
        var value: Int32 = 0
        guard mpv_get_property(mpv, name, MPV_FORMAT_FLAG, &value) >= 0 else {
            return nil
        }
        return value != 0
    }

    private func setFlagProperty(_ mpv: OpaquePointer, name: String, value: Bool) {
        var flag: Int32 = value ? 1 : 0
        _ = mpv_set_property(mpv, name, MPV_FORMAT_FLAG, &flag)
    }

    private func registerReply(_ reply: PendingReply) -> UInt64 {
        let ud = nextUserData
        nextUserData &+= 1
        pendingReplies[ud] = reply
        return ud
    }

    private func sendCommandAsync(_ mpv: OpaquePointer, args: [String], reply: PendingReply?) {
        let ud = reply.map { registerReply($0) } ?? 0
        var cStrings: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cStrings.append(nil)
        defer {
            for ptr in cStrings where ptr != nil {
                free(ptr)
            }
        }
        let err: Int32 = cStrings.withUnsafeMutableBufferPointer { buf in
            let constPtr = UnsafeMutableRawPointer(buf.baseAddress)?.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
            return mpv_command_async(mpv, ud, constPtr)
        }
        if err < 0, let reply {
            pendingReplies.removeValue(forKey: ud)
            continuation.yield(.commandReply(
                sessionID: reply.sessionID,
                requestID: reply.requestID,
                succeeded: false,
                errorMessage: String(cString: mpv_error_string(err))
            ))
        }
    }

    @discardableResult
    private func sendCommandSync(_ mpv: OpaquePointer, args: [String]) -> Int32 {
        var cStrings: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cStrings.append(nil)
        defer {
            for ptr in cStrings where ptr != nil {
                free(ptr)
            }
        }
        return cStrings.withUnsafeMutableBufferPointer { buf in
            let constPtr = UnsafeMutableRawPointer(buf.baseAddress)?.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
            return mpv_command(mpv, constPtr)
        }
    }
}
