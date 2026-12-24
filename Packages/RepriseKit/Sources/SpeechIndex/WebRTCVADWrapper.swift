import CWebRTCVAD
import Foundation

public enum VADError: Error, Sendable {
    case initializationFailed
    case invalidConfiguration
    case invalidFrameLength(Int)
    case processingFailed
}

/// Safe Swift wrapper around vendored upstream WebRTC VAD (`libfvad`).
/// Configured to Page 12 defaults: 16 kHz mono s16le, 20 ms frames (320 samples), mode 2.
public final class WebRTCVADWrapper {
    public static let sampleRate: Int32 = 16_000
    public static let frameSampleCount: Int = 320 // 20 ms @ 16 kHz
    public static let defaultMode: Int32 = 2

    private var handle: OpaquePointer?
    private let mode: Int32

    public init(mode: Int32 = WebRTCVADWrapper.defaultMode) throws {
        guard let inst = fvad_new() else {
            throw VADError.initializationFailed
        }
        self.handle = inst
        self.mode = mode
        do {
            try configure()
        } catch {
            fvad_free(inst)
            self.handle = nil
            throw error
        }
    }

    deinit {
        if let handle {
            fvad_free(handle)
        }
    }

    public func reset() throws {
        guard let handle else { throw VADError.initializationFailed }
        fvad_reset(handle)
        try configure()
    }

    private func configure() throws {
        guard let handle else { throw VADError.initializationFailed }
        guard fvad_set_sample_rate(handle, Self.sampleRate) == 0,
              fvad_set_mode(handle, mode) == 0 else {
            throw VADError.invalidConfiguration
        }
    }

    /// Classifies a single 20 ms (320-sample) mono 16 kHz signed 16-bit PCM frame.
    /// Returns `true` for active voice, `false` for non-voice, or throws on error (invalidating VAD evidence).
    public func isVoiced(frame: UnsafePointer<Int16>, count: Int = WebRTCVADWrapper.frameSampleCount) throws -> Bool {
        guard let handle else { throw VADError.initializationFailed }
        guard count == Self.frameSampleCount else {
            throw VADError.invalidFrameLength(count)
        }
        let result = fvad_process(handle, frame, count)
        if result < 0 {
            throw VADError.processingFailed
        }
        return result == 1
    }

    public func isVoiced(samples: [Int16]) throws -> Bool {
        try samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else {
                throw VADError.invalidFrameLength(0)
            }
            return try isVoiced(frame: base, count: buffer.count)
        }
    }
}
