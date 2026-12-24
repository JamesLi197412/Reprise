import Foundation
import Listening
import PlaybackCore

/// Abstraction separating `PlaybackCore` / `RepriseApp` from `libmpv`.
/// Only `MPVAdapter` touches `libmpv` handles, C pointers, and OpenGL/software render contexts.
public protocol PlaybackEngine: AnyObject, Sendable {
    var events: AsyncStream<EngineEvent> { get }

    func loadFile(sessionID: SessionID, filePath: String, startPaused: Bool)
    func stop(sessionID: SessionID)
    func addExternalSubtitle(sessionID: SessionID, filePath: String, title: String?, language: String?)
    func setPaused(sessionID: SessionID, paused: Bool, requestID: RequestID)
    func seek(sessionID: SessionID, target: MediaTime, exact: Bool, requestID: RequestID)
    func setSpeed(sessionID: SessionID, speed: Double, requestID: RequestID)
    func setVolume(sessionID: SessionID, volume: Double, muted: Bool)
    func selectAudioTrack(sessionID: SessionID, trackID: Int)
    func selectSubtitleTrack(sessionID: SessionID, trackID: Int?)
    func setSubtitleVisibility(sessionID: SessionID, visible: Bool)
    func setAudioDelay(sessionID: SessionID, delay: MediaTime)
    func setSubtitleDelay(sessionID: SessionID, delay: MediaTime)
    func applyListeningPolicy(sessionID: SessionID, policy: MPVAudioPolicy, requestID: RequestID)
    func applyVideoPreset(sessionID: SessionID, preset: VideoPreset)
    func applyCaptionAppearance(_ appearance: CaptionAppearanceSettings)
    func queryCurrentPosition(sessionID: SessionID) async -> MediaTime?
    func shutdown()
}
