import AppKit
import CLibMPV
import CoreGraphics
import OpenGL.GL3
import PlaybackCore
import QuartzCore

public enum PreferredRenderMode: Sendable {
    case auto
    case softwareFallback
}

/// Callback target invoked when a new video frame is ready to be drawn.
protocol MPVRenderHost: AnyObject, Sendable {
    func renderContextNeedsRedraw()
    func renderContextDidProduceSoftwareImage(_ image: CGImage)
}

/// Thread-safe owner for `mpv_render_context` (OpenGL or Software Bitmap fallback).
///
/// Key threading guarantees (matching `mpv/render.h`):
/// - All OpenGL `mpv_render_context_*` calls execute directly on the calling thread while its
///   `CGLContextObj` is current, serialized by `renderLock` (never hopping to a different thread
///   that lacks the thread-local OpenGL context!).
/// - Update callbacks NEVER acquire `renderLock` and NEVER perform blocking calls; they only
///   schedule a coalesced redraw signal.
/// - Software fallback rendering executes on a dedicated serial `swQueue`.
/// - On teardown, callbacks are quiesced, render work is drained, and `mpv_render_context_free`
///   runs BEFORE `mpv_terminate_destroy`.
public final class MPVRenderOwner: @unchecked Sendable {
    private final class CallbackBox: @unchecked Sendable {
        weak var owner: MPVRenderOwner?
        init(owner: MPVRenderOwner) {
            self.owner = owner
        }
    }

    private let renderLock = NSLock()
    private let signalLock = NSLock()
    private let swQueue = DispatchQueue(label: "com.jamesli.Reprise.swRender", qos: .userInteractive)

    private var renderContext: OpaquePointer?
    private var callbackBox: CallbackBox?
    private var activeBackend: RenderBackendKind = .unavailable
    private var isShuttingDown = false
    private weak var host: (any MPVRenderHost)?

    // Software fallback backing buffer (accessed under renderLock on swQueue)
    private var swWidth: Int = 640
    private var swHeight: Int = 360
    private var swPixels: [UInt8] = []

    // Counters for diagnostics & integration verification
    private var renderedFrameCount: Int64 = 0

    private let onBackendChanged: @Sendable (RenderBackendKind, String?) -> Void

    public init(onBackendChanged: @escaping @Sendable (RenderBackendKind, String?) -> Void) {
        self.onBackendChanged = onBackendChanged
    }

    func attachHost(_ host: any MPVRenderHost) {
        signalLock.lock()
        self.host = host
        signalLock.unlock()
    }

    func requestHostRedraw() {
        signalLock.lock()
        let currentHost = host
        signalLock.unlock()
        currentHost?.renderContextNeedsRedraw()
    }

    public var backend: RenderBackendKind {
        renderLock.lock()
        defer { renderLock.unlock() }
        return activeBackend
    }

    public var frameCount: Int64 {
        renderLock.lock()
        defer { renderLock.unlock() }
        return renderedFrameCount
    }

    /// Initializes an OpenGL render context directly ON THE CALLING THREAD where `CGLContextObj`
    /// is already locked and current (`CGLSetCurrentContext`).
    func initializeOpenGLOnCurrentThread(mpvHandle: OpaquePointer) -> Bool {
        renderLock.lock()
        guard !isShuttingDown else {
            renderLock.unlock()
            return false
        }
        if renderContext != nil {
            let ok = (activeBackend == .openGL)
            renderLock.unlock()
            return ok
        }

        var ctx: OpaquePointer?
        let err = reprise_mpv_create_gl_render_context(mpvHandle, &ctx)
        guard err >= 0, let created = ctx else {
            renderLock.unlock()
            let msg = String(cString: mpv_error_string(err))
            onBackendChanged(.unavailable, "OpenGL render context failed (\(msg)); switching to software fallback.")
            return false
        }

        installUpdateCallback(on: created)
        self.renderContext = created
        self.activeBackend = .openGL
        renderLock.unlock()

        onBackendChanged(.openGL, nil)
        return true
    }

    /// Initializes the diagnostic/fallback Software Bitmap renderer (`MPV_RENDER_API_TYPE_SW`).
    func initializeSoftwareFallback(mpvHandle: OpaquePointer, warning: String? = nil) -> Bool {
        renderLock.lock()
        guard !isShuttingDown else {
            renderLock.unlock()
            return false
        }
        if renderContext != nil {
            let ok = (activeBackend == .softwareFallback)
            renderLock.unlock()
            return ok
        }

        var ctx: OpaquePointer?
        let err = reprise_mpv_create_sw_render_context(mpvHandle, &ctx)
        guard err >= 0, let created = ctx else {
            self.activeBackend = .unavailable
            renderLock.unlock()
            let msg = String(cString: mpv_error_string(err))
            onBackendChanged(.unavailable, "Video renderer unavailable: \(msg)")
            return false
        }

        installUpdateCallback(on: created)
        self.renderContext = created
        self.activeBackend = .softwareFallback
        renderLock.unlock()

        onBackendChanged(.softwareFallback, warning)
        return true
    }

    func updateSoftwareViewportSize(width: Int, height: Int) {
        renderLock.lock()
        if !isShuttingDown {
            swWidth = max(16, min(3840, width))
            swHeight = max(16, min(2160, height))
        }
        renderLock.unlock()
    }

    /// Renders the latest frame directly ON THE CALLING THREAD into the currently bound OpenGL FBO.
    /// Caller MUST have the exact `CGLContextObj` current that created `mpv_render_context`.
    @discardableResult
    public func drawOpenGLFrameOnCurrentThread(fbo: Int32, width: Int32, height: Int32) -> Bool {
        renderLock.lock()
        defer { renderLock.unlock() }

        guard !isShuttingDown,
              activeBackend == .openGL,
              let ctx = renderContext,
              width > 0,
              height > 0 else {
            return false
        }

        _ = mpv_render_context_update(ctx)
        let err = reprise_mpv_render_gl(ctx, fbo, width, height, 1)
        if err >= 0 {
            renderedFrameCount &+= 1
            mpv_render_context_report_swap(ctx)
            return true
        }
        return false
    }

    /// Triggers an immediate software frame render (used both on update callbacks and in headless integration tests).
    public func renderSoftwareFrameIfNeeded(force: Bool = false) {
        swQueue.async { [weak self] in
            self?.renderSoftwareFrameOnSWQueue(force: force)
        }
    }

    /// Quiesces update callbacks, drains all pending render work, and frees `mpv_render_context`.
    /// Must be invoked BEFORE `mpv_terminate_destroy(mpv)`.
    func teardown(withCurrentGLContext: ((() -> Void) -> Void)? = nil) {
        renderLock.lock()
        isShuttingDown = true
        let ctx = renderContext
        let wasOpenGL = (activeBackend == .openGL)
        renderContext = nil
        activeBackend = .unavailable
        renderLock.unlock()

        if let ctx {
            mpv_render_context_set_update_callback(ctx, nil, nil)
        }

        // Drain any in-flight software render tasks.
        swQueue.sync {}

        if let ctx {
            if wasOpenGL, let withCurrentGLContext {
                withCurrentGLContext {
                    mpv_render_context_free(ctx)
                }
            } else {
                mpv_render_context_free(ctx)
            }
        }

        renderLock.lock()
        callbackBox = nil
        swPixels.removeAll(keepingCapacity: false)
        renderLock.unlock()
    }

    private func installUpdateCallback(on ctx: OpaquePointer) {
        let box = CallbackBox(owner: self)
        self.callbackBox = box
        let opaque = Unmanaged.passUnretained(box).toOpaque()
        mpv_render_context_set_update_callback(ctx, { rawPtr in
            guard let rawPtr else { return }
            let box = Unmanaged<CallbackBox>.fromOpaque(rawPtr).takeUnretainedValue()
            box.owner?.signalFrameUpdate()
        }, opaque)
    }

    /// Called by libmpv on an arbitrary thread: NEVER locks `renderLock` or blocks!
    private func signalFrameUpdate() {
        signalLock.lock()
        let currentHost = host
        signalLock.unlock()

        // Dispatch redraw work asynchronously.
        swQueue.async { [weak self] in
            guard let self else { return }
            self.renderLock.lock()
            let shuttingDown = self.isShuttingDown
            let currentBackend = self.activeBackend
            self.renderLock.unlock()
            guard !shuttingDown else { return }

            switch currentBackend {
            case .openGL:
                currentHost?.renderContextNeedsRedraw()
            case .softwareFallback:
                self.renderSoftwareFrameOnSWQueue(force: false)
            case .unavailable:
                break
            }
        }
    }

    private func renderSoftwareFrameOnSWQueue(force: Bool) {
        renderLock.lock()
        guard !isShuttingDown,
              activeBackend == .softwareFallback,
              let ctx = renderContext else {
            renderLock.unlock()
            return
        }

        let flags = mpv_render_context_update(ctx)
        if !force && (flags & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue)) == 0 {
            renderLock.unlock()
            return
        }

        let w = swWidth
        let h = swHeight
        let stride = w * 4
        let byteCount = stride * h
        if swPixels.count != byteCount {
            swPixels = [UInt8](repeating: 0, count: byteCount)
        }

        let err: Int32 = swPixels.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress else { return -1 }
            return reprise_mpv_render_sw(ctx, Int32(w), Int32(h), "bgr0", stride, ptr)
        }
        guard err >= 0 else {
            renderLock.unlock()
            return
        }
        renderedFrameCount &+= 1
        let data = Data(swPixels)
        renderLock.unlock()

        signalLock.lock()
        let currentHost = host
        signalLock.unlock()

        if let currentHost,
           let provider = CGDataProvider(data: data as CFData),
           let image = CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: stride,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
           ) {
            currentHost.renderContextDidProduceSoftwareImage(image)
        }
    }
}
