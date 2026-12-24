import AppKit
import OpenGL.GL3
import PlaybackCore
import QuartzCore

/// Core Animation OpenGL layer hosting `libmpv`'s OpenGL render API as the backing layer of `MPVVideoNSView`.
/// Ensures `mpv_render_context_create`, `mpv_render_context_render`, and `mpv_render_context_free`
/// ALWAYS execute on a thread where the layer's exact `CGLContextObj` is locked and current.
final class MPVOpenGLLayer: CAOpenGLLayer, @unchecked Sendable {
    private weak var engine: MPVPlaybackEngine?
    private let ctxLock = NSLock()
    private var cglContextRef: CGLContextObj?
    private var didInitializeMPVRender = false
    private var failedOpenGL = false

    init(engine: MPVPlaybackEngine) {
        self.engine = engine
        super.init()
        self.isAsynchronous = false
        self.needsDisplayOnBoundsChange = true
        self.isOpaque = true
        self.masksToBounds = true
        self.backgroundColor = NSColor.black.cgColor
    }

    override init(layer: Any) {
        if let existing = layer as? MPVOpenGLLayer {
            self.engine = existing.engine
            self.cglContextRef = existing.cglContextRef
            self.didInitializeMPVRender = existing.didInitializeMPVRender
            self.failedOpenGL = existing.failedOpenGL
        }
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
        let attributes: [CGLPixelFormatAttribute] = [
            kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
            kCGLPFAAccelerated,
            kCGLPFADoubleBuffer,
            kCGLPFAAllowOfflineRenderers,
            CGLPixelFormatAttribute(0)
        ]
        var pixelFormat: CGLPixelFormatObj?
        var numScreens: GLint = 0
        if CGLChoosePixelFormat(attributes, &pixelFormat, &numScreens) == kCGLNoError, let pf = pixelFormat {
            return pf
        }

        let fallbackAttributes: [CGLPixelFormatAttribute] = [
            kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
            kCGLPFADoubleBuffer,
            CGLPixelFormatAttribute(0)
        ]
        var fallbackPF: CGLPixelFormatObj?
        CGLChoosePixelFormat(fallbackAttributes, &fallbackPF, &numScreens)
        if let fallbackPF {
            return fallbackPF
        }
        return super.copyCGLPixelFormat(forDisplayMask: mask)
    }

    override func copyCGLContext(forPixelFormat pf: CGLPixelFormatObj) -> CGLContextObj {
        let ctx = super.copyCGLContext(forPixelFormat: pf)
        var swapInterval: GLint = 1
        CGLSetParameter(ctx, kCGLCPSwapInterval, &swapInterval)

        ctxLock.lock()
        self.cglContextRef = ctx
        ctxLock.unlock()

        // Initialize libmpv's OpenGL render context immediately while this CGLContext is locked & current.
        CGLLockContext(ctx)
        CGLSetCurrentContext(ctx)
        ensureRenderContextInitializedOnCurrentThread()
        CGLUnlockContext(ctx)

        return ctx
    }

    override func canDraw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) -> Bool {
        true
    }

    override func draw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) {
        // Core Animation holds CGLLockContext(ctx) and binds ctx on this thread before invoking draw().
        CGLSetCurrentContext(ctx)

        ensureRenderContextInitializedOnCurrentThread()

        if didInitializeMPVRender, let engine {
            var fbo: GLint = 0
            glGetIntegerv(GLenum(GL_FRAMEBUFFER_BINDING), &fbo)
            var viewport = [GLint](repeating: 0, count: 4)
            glGetIntegerv(GLenum(GL_VIEWPORT), &viewport)

            let backingW = GLint((bounds.width * contentsScale).rounded())
            let backingH = GLint((bounds.height * contentsScale).rounded())
            let width = viewport[2] > 0 ? viewport[2] : backingW
            let height = viewport[3] > 0 ? viewport[3] : backingH

            if width > 0 && height > 0 {
                glClearColor(0.0, 0.0, 0.0, 1.0)
                glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
                engine.renderOwner.drawOpenGLFrameOnCurrentThread(fbo: fbo, width: width, height: height)
                glBindFramebuffer(GLenum(GL_FRAMEBUFFER), GLuint(fbo))
            }
        }

        super.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: t, displayTime: ts)
    }

    private func ensureRenderContextInitializedOnCurrentThread() {
        guard !didInitializeMPVRender && !failedOpenGL, let engine else { return }
        if engine.attachOpenGLContextOnCurrentThread() {
            didInitializeMPVRender = true
        } else {
            failedOpenGL = true
            engine.activateSoftwareFallback(warning: "OpenGL video output unavailable; using software bitmap fallback.")
        }
    }

    /// Executes `work` with this layer's CGLContext locked and current (used for clean teardown).
    func withLockedCurrentContext(_ work: () -> Void) {
        ctxLock.lock()
        let ctx = cglContextRef
        ctxLock.unlock()

        guard let ctx else {
            work()
            return
        }
        CGLLockContext(ctx)
        CGLSetCurrentContext(ctx)
        work()
        CGLSetCurrentContext(nil)
        CGLUnlockContext(ctx)
    }
}

/// Persistent AppKit `NSView` owning the backing video drawable in backing pixels.
/// Uses `makeBackingLayer()` to host `MPVOpenGLLayer` directly so AppKit/Core Animation manages
/// backing pixels, Retina scaling, resize invalidation, and clean SwiftUI overlay compositing.
public final class MPVVideoNSView: NSView, MPVRenderHost {
    private weak var engine: MPVPlaybackEngine?
    private var glLayer: MPVOpenGLLayer?
    private var softwareLayer: CALayer?
    nonisolated(unsafe) private var displayChangeObserver: NSObjectProtocol?

    public init(engine: MPVPlaybackEngine) {
        self.engine = engine
        super.init(frame: NSRect(x: 0, y: 0, width: 720, height: 450))
        self.wantsLayer = true
        self.clipsToBounds = true
        self.layerContentsRedrawPolicy = .duringViewResize
        self.autoresizingMask = [.width, .height]

        engine.renderOwner.attachHost(self)
        if engine.preferredRenderMode == .softwareFallback {
            engine.activateSoftwareFallback(warning: nil)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let observer = displayChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public override func makeBackingLayer() -> CALayer {
        guard let engine else {
            let fallback = CALayer()
            fallback.backgroundColor = NSColor.black.cgColor
            return fallback
        }

        if engine.preferredRenderMode == .softwareFallback {
            let sw = CALayer()
            sw.contentsGravity = .resizeAspect
            sw.masksToBounds = true
            sw.backgroundColor = NSColor.black.cgColor
            self.softwareLayer = sw
            return sw
        } else {
            let openGL = MPVOpenGLLayer(engine: engine)
            openGL.masksToBounds = true
            openGL.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            self.glLayer = openGL
            engine.registerGLTeardownHook { [weak openGL] work in
                if let openGL {
                    openGL.withLockedCurrentContext(work)
                } else {
                    work()
                }
            }
            return openGL
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer = displayChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            displayChangeObserver = nil
        }
        updateBackingScaleAndGeometry()

        if let window {
            displayChangeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateBackingScaleAndGeometry()
                }
            }
            // Prompt initial OpenGL context creation immediately when added to a window.
            glLayer?.setNeedsDisplay()
            glLayer?.displayIfNeeded()
        }
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingScaleAndGeometry()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateBackingScaleAndGeometry()
    }

    private func updateBackingScaleAndGeometry() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        glLayer?.contentsScale = scale
        softwareLayer?.contentsScale = scale
        CATransaction.commit()

        let backingWidth = Int((bounds.width * scale).rounded())
        let backingHeight = Int((bounds.height * scale).rounded())
        if backingWidth > 0 && backingHeight > 0 {
            engine?.renderOwner.updateSoftwareViewportSize(width: backingWidth, height: backingHeight)
        }
        glLayer?.setNeedsDisplay()
    }

    // MARK: - MPVRenderHost

    nonisolated func renderContextNeedsRedraw() {
        DispatchQueue.main.async { [weak self] in
            self?.glLayer?.setNeedsDisplay()
        }
    }

    nonisolated func renderContextDidProduceSoftwareImage(_ image: CGImage) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.softwareLayer == nil {
                let sw = CALayer()
                sw.frame = self.bounds
                sw.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
                sw.contentsGravity = .resizeAspect
                sw.backgroundColor = NSColor.black.cgColor
                self.layer = sw
                self.glLayer = nil
                self.softwareLayer = sw
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.softwareLayer?.contents = image
            CATransaction.commit()
        }
    }
}
