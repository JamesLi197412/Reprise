import AppKit
import MPVAdapter
import SwiftUI

/// Bridges the persistent AppKit `MPVVideoNSView` through `NSViewRepresentable`.
/// Explicitly conforms to SwiftUI's `sizeThatFits` proposal and clips bounds tightly
/// so the OpenGL surface never overflows into sidebars or docked control bars.
struct VideoSurfaceView: NSViewRepresentable {
    let engine: MPVPlaybackEngine

    func makeNSView(context: Context) -> MPVVideoNSView {
        engine.makeVideoView()
    }

    func updateNSView(_ nsView: MPVVideoNSView, context: Context) {
        // Persistent surface: geometry & Retina scale changes are handled directly by MPVVideoNSView.
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MPVVideoNSView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 720, height: 450))
    }
}
