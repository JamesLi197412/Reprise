import CFFmpeg
import CoreGraphics
import Foundation
import PlaybackCore

// MARK: - Export, Compression & Redaction Models

public enum ClipCompressionPreset: String, CaseIterable, Sendable, Hashable, Codable, Identifiable {
    case highQuality
    case balanced
    case compact720p
    case ultraCompactHEVC
    case audioOnly

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .highQuality: return "High Quality (1080p MP4)"
        case .balanced: return "Balanced Share (1080p MP4)"
        case .compact720p: return "Compact Messaging (720p MP4)"
        case .ultraCompactHEVC: return "Ultra-Compact (720p HEVC)"
        case .audioOnly: return "Audio Clip Only (M4A)"
        }
    }

    public var shortSummary: String {
        switch self {
        case .highQuality: return "H.264 ~6 Mbps · AAC 192 kbps"
        case .balanced: return "H.264 ~3.5 Mbps · AAC 128 kbps"
        case .compact720p: return "720p H.264 ~1.5 Mbps · AAC 96 kbps"
        case .ultraCompactHEVC: return "720p H.265 ~1.0 Mbps · AAC 96 kbps"
        case .audioOnly: return "Audio only · AAC 128 kbps"
        }
    }

    public var fileExtension: String {
        self == .audioOnly ? "m4a" : "mp4"
    }

    public var includesVideo: Bool {
        self != .audioOnly
    }

    public var videoCodecKind: Int32 {
        self == .ultraCompactHEVC ? 1 : 0
    }

    public var maxVideoHeight: Int32 {
        switch self {
        case .highQuality, .balanced: return 1080
        case .compact720p, .ultraCompactHEVC: return 720
        case .audioOnly: return 0
        }
    }

    public var videoBitrateBPS: Int64 {
        switch self {
        case .highQuality: return 6_000_000
        case .balanced: return 3_500_000
        case .compact720p: return 1_500_000
        case .ultraCompactHEVC: return 1_000_000
        case .audioOnly: return 0
        }
    }

    public var audioBitrateBPS: Int64 {
        switch self {
        case .highQuality: return 192_000
        case .balanced, .audioOnly: return 128_000
        case .compact720p, .ultraCompactHEVC: return 96_000
        }
    }

    /// Rough estimated output size in megabytes for a clip of `durationSeconds`.
    public func estimatedSizeMB(durationSeconds: Double, includeAudio: Bool) -> Double {
        let dur = max(0.5, durationSeconds)
        let totalBps = Double(videoBitrateBPS + (includeAudio ? audioBitrateBPS : 0))
        return (totalBps * dur) / (8.0 * 1_000_000.0)
    }
}

public enum VisualRedactionStyle: String, CaseIterable, Sendable, Hashable, Codable, Identifiable {
    case blur
    case pixelate
    case solidBlack

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .blur: return "Blur"
        case .pixelate: return "Pixelate"
        case .solidBlack: return "Black Box"
        }
    }
}

/// Normalized visual redaction rectangle (`0.0...1.0` in video frame coordinates, top-left origin).
public struct VisualRedactionBox: Sendable, Hashable, Codable, Identifiable {
    public let id: UUID
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var style: VisualRedactionStyle

    public init(
        id: UUID = UUID(),
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        style: VisualRedactionStyle = .blur
    ) {
        self.id = id
        let cx = max(0.0, min(0.98, x))
        let cy = max(0.0, min(0.98, y))
        self.x = cx
        self.y = cy
        self.width = max(0.02, min(1.0 - cx, width))
        self.height = max(0.02, min(1.0 - cy, height))
        self.style = style
    }
}

public enum AudioRedactionStyle: String, CaseIterable, Sendable, Hashable, Codable, Identifiable {
    case mute
    case bleep

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .mute: return "Silence"
        case .bleep: return "Bleep (1 kHz)"
        }
    }
}

/// Clip-relative audio redaction range (in seconds from the exported clip's start `0.0`).
public struct AudioRedactionRange: Sendable, Hashable, Codable, Identifiable {
    public let id: UUID
    public var startSeconds: Double
    public var endSeconds: Double
    public var style: AudioRedactionStyle

    public init(
        id: UUID = UUID(),
        startSeconds: Double,
        endSeconds: Double,
        style: AudioRedactionStyle = .mute
    ) {
        self.id = id
        let s = max(0.0, min(startSeconds, endSeconds))
        let e = max(s + 0.1, max(startSeconds, endSeconds))
        self.startSeconds = s
        self.endSeconds = e
        self.style = style
    }
}

public struct ClipExportRequest: Sendable, Hashable {
    public let inputPath: String
    public let outputURL: URL
    public let demuxerStartTime: MediaTime
    public let start: MediaTime
    public let end: MediaTime
    public let audioStreamIndex: Int?
    public let preset: ClipCompressionPreset
    public let visualRedactions: [VisualRedactionBox]
    public let muteAudioCompletely: Bool
    public let audioRedactions: [AudioRedactionRange]
    public let stripMetadata: Bool

    public init(
        inputPath: String,
        outputURL: URL,
        demuxerStartTime: MediaTime = .zero,
        start: MediaTime,
        end: MediaTime,
        audioStreamIndex: Int? = nil,
        preset: ClipCompressionPreset = .balanced,
        visualRedactions: [VisualRedactionBox] = [],
        muteAudioCompletely: Bool = false,
        audioRedactions: [AudioRedactionRange] = [],
        stripMetadata: Bool = true
    ) {
        self.inputPath = inputPath
        self.outputURL = outputURL
        self.demuxerStartTime = demuxerStartTime
        self.start = start
        self.end = end
        self.audioStreamIndex = audioStreamIndex
        self.preset = preset
        self.visualRedactions = visualRedactions
        self.muteAudioCompletely = muteAudioCompletely
        self.audioRedactions = audioRedactions
        self.stripMetadata = stripMetadata
    }
}

public struct ClipExportResult: Sendable, Hashable {
    public let outputURL: URL
    public let fileSizeBytes: Int64
    public let durationSeconds: Double
    public let redactionCount: Int

    public var formattedFileSize: String {
        ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
    }
}

public enum ClipExportError: LocalizedError, Sendable {
    case invalidRange
    case cancelled
    case previewFailed(String)
    case exportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidRange:
            return "Clip end time must be at least 0.25 seconds after start time."
        case .cancelled:
            return "Clip export was cancelled."
        case .previewFailed(let msg):
            return "Could not extract video preview frame: \(msg)"
        case .exportFailed(let msg):
            return "Clip export failed: \(msg)"
        }
    }
}

// MARK: - Deterministic FFmpeg Redaction Filter Graph Builder

public enum ClipFilterGraphBuilder {
    /// Builds an FFmpeg video filtergraph implementing blur, pixelate, and solid-black redaction regions
    /// using resolution-independent expressions (`iw`, `ih`) so it works across any source aspect ratio.
    public static func buildVideoRedactionFilterGraph(boxes: [VisualRedactionBox]) -> String? {
        guard !boxes.isEmpty else { return nil }

        // Ensure even dimensions cleanly before boxblur/crop operations.
        var stages: [String] = []
        var currentLabel = ""

        for (index, box) in boxes.enumerated() {
            let xCropExpr = "'trunc(iw*\(fmt4(box.x)))'"
            let yCropExpr = "'trunc(ih*\(fmt4(box.y)))'"
            let xOverlayExpr = "'trunc(W*\(fmt4(box.x)))'"
            let yOverlayExpr = "'trunc(H*\(fmt4(box.y)))'"
            let wExpr = "'max(8,trunc(iw*\(fmt4(box.width))/2)*2)'"
            let hExpr = "'max(8,trunc(ih*\(fmt4(box.height))/2)*2)'"

            let inPrefix = currentLabel.isEmpty ? "" : "[\(currentLabel)]"
            let nextLabel = (index == boxes.count - 1) ? "" : "v\(index)"
            let outSuffix = nextLabel.isEmpty ? "" : "[\(nextLabel)]"

            switch box.style {
            case .solidBlack:
                stages.append("\(inPrefix)drawbox=x=\(xCropExpr):y=\(yCropExpr):w=\(wExpr):h=\(hExpr):color=black@1.0:t=fill\(outSuffix)")

            case .blur:
                let baseLbl = "b\(index)"
                let cropLbl = "c\(index)"
                let blurLbl = "r\(index)"
                stages.append("\(inPrefix)split[\(baseLbl)][\(cropLbl)]")
                // Clamp boxblur radius dynamically so tiny crops never fail min(w,h)/2 validation
                stages.append("[\(cropLbl)]crop=w=\(wExpr):h=\(hExpr):x=\(xCropExpr):y=\(yCropExpr),boxblur=luma_radius='min(18,min(w,h)/4)':luma_power=2:chroma_radius='min(9,min(cw,ch)/4)'[\(blurLbl)]")
                stages.append("[\(baseLbl)][\(blurLbl)]overlay=x=\(xOverlayExpr):y=\(yOverlayExpr)\(outSuffix)")

            case .pixelate:
                let baseLbl = "p\(index)"
                let cropLbl = "pc\(index)"
                let pixLbl = "pr\(index)"
                stages.append("\(inPrefix)split[\(baseLbl)][\(cropLbl)]")
                stages.append("[\(cropLbl)]crop=w=\(wExpr):h=\(hExpr):x=\(xCropExpr):y=\(yCropExpr),scale=w='max(2,trunc(iw/14))':h='max(2,trunc(ih/14))':flags=area,scale=w='iw*14':h='ih*14':flags=neighbor[\(pixLbl)]")
                stages.append("[\(baseLbl)][\(pixLbl)]overlay=x=\(xOverlayExpr):y=\(yOverlayExpr)\(outSuffix)")
            }

            currentLabel = nextLabel
        }

        return stages.joined(separator: ";")
    }

    /// Builds a clip-relative FFmpeg audio redaction filtergraph (`between(t, start, end)`) supporting
    /// both silent muting and 1 kHz censor bleeps.
    public static func buildAudioRedactionFilterGraph(ranges: [AudioRedactionRange]) -> String? {
        guard !ranges.isEmpty else { return nil }

        let allMuteCondition = ranges
            .map { "between(t,\(fmt3($0.startSeconds)),\(fmt3($0.endSeconds)))" }
            .joined(separator: "+")

        let bleepRanges = ranges.filter { $0.style == .bleep }
        if bleepRanges.isEmpty {
            return "volume=0:enable='\(allMuteCondition)'"
        }

        let bleepCondition = bleepRanges
            .map { "between(t,\(fmt3($0.startSeconds)),\(fmt3($0.endSeconds)))" }
            .joined(separator: "+")

        // Mute all redacted intervals, synthesize a clean 1 kHz -18 dBFS tone (FFmpeg sine defaults to 0.125 amplitude)
        // gated strictly to bleep intervals, and mix.
        return "volume=0:enable='\(allMuteCondition)'[muted];" +
            "sine=frequency=1000:sample_rate=48000,aformat=sample_fmts=fltp:channel_layouts=stereo," +
            "volume=0:enable='not(\(bleepCondition))'[beep];" +
            "[muted][beep]amix=inputs=2:duration=first:dropout_transition=0:normalize=0"
    }

    private static func fmt4(_ value: Double) -> String {
        String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func fmt3(_ value: Double) -> String {
        String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}

// MARK: - In-Process App-Sandbox-Safe Clip Exporter

private final class ExportCancelFlag: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<Bool>
    init() {
        pointer = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
        pointer.initialize(to: false)
    }
    func cancel() {
        pointer.pointee = true
    }
    deinit {
        pointer.deinitialize(count: 1)
        pointer.deallocate()
    }
}

private final class ExportBridgeContext: @unchecked Sendable {
    let onProgress: @Sendable (Double) -> Void
    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }
}

private let cExportProgressTrampoline: RepriseExportProgressCallback = { fraction, userData in
    guard let userData else { return }
    let ctx = Unmanaged<ExportBridgeContext>.fromOpaque(userData).takeUnretainedValue()
    ctx.onProgress(Double(fraction))
}

public enum ClipExporter {
    /// Extracts a `CGImage` video preview frame at `position` for interactive visual redaction box drawing.
    public static func extractPreviewFrame(
        filePath: String,
        demuxerStartTime: MediaTime = .zero,
        at position: MediaTime,
        maxWidth: Int = 720
    ) async throws -> CGImage {
        try await Task.detached(priority: .userInitiated) {
            var rgbaPtr: UnsafeMutablePointer<UInt8>?
            var width: Int32 = 0
            var height: Int32 = 0
            var errBuf = [CChar](repeating: 0, count: 256)

            let ret = reprise_extract_preview_frame_rgba(
                filePath,
                demuxerStartTime.microseconds,
                position.microseconds,
                Int32(maxWidth),
                &rgbaPtr,
                &width,
                &height,
                &errBuf,
                errBuf.count
            )
            defer { reprise_audio_free_buffer(rgbaPtr) }

            guard ret == 0, let ptr = rgbaPtr, width > 0, height > 0 else {
                let msg = String(decoding: errBuf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                throw ClipExportError.previewFailed(msg)
            }

            let byteCount = Int(width) * Int(height) * 4
            let data = Data(bytes: ptr, count: byteCount)
            guard let provider = CGDataProvider(data: data as CFData),
                  let image = CGImage(
                      width: Int(width),
                      height: Int(height),
                      bitsPerComponent: 8,
                      bitsPerPixel: 32,
                      bytesPerRow: Int(width) * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                      provider: provider,
                      decode: nil,
                      shouldInterpolate: true,
                      intent: .defaultIntent
                  ) else {
                throw ClipExportError.previewFailed("Could not create CGImage from RGBA preview buffer.")
            }
            return image
        }.value
    }

    /// Exports a clipped, compressed, and optionally redacted video/audio file locally inside App Sandbox.
    /// Supports structured Swift Task cancellation cleanly.
    public static func exportClip(
        request: ClipExportRequest,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> ClipExportResult {
        let clipDuration = request.end - request.start
        guard clipDuration >= MediaTime(milliseconds: 250) else {
            throw ClipExportError.invalidRange
        }

        let cancelBox = ExportCancelFlag()

        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                let includeVideo = request.preset.includesVideo
                let includeAudio = !request.muteAudioCompletely || !includeVideo

                let videoFilter = includeVideo
                    ? ClipFilterGraphBuilder.buildVideoRedactionFilterGraph(boxes: request.visualRedactions)
                    : nil
                let audioFilter = includeAudio
                    ? ClipFilterGraphBuilder.buildAudioRedactionFilterGraph(ranges: request.audioRedactions)
                    : nil

                let bridgeCtx = ExportBridgeContext(onProgress: onProgress)
                let opaqueCtx = Unmanaged.passUnretained(bridgeCtx).toOpaque()
                var errBuf = [CChar](repeating: 0, count: 256)

                let ret: Int32 = request.inputPath.withCString { inCStr in
                    request.outputURL.path.withCString { outCStr in
                        withOptionalCString(videoFilter) { vFltCStr in
                            withOptionalCString(audioFilter) { aFltCStr in
                                var cfg = RepriseClipExportConfig(
                                    input_path: inCStr,
                                    output_path: outCStr,
                                    engine_origin_us: request.demuxerStartTime.microseconds,
                                    start_us: request.start.microseconds,
                                    end_us: request.end.microseconds,
                                    audio_stream_index: Int32(request.audioStreamIndex ?? -1),
                                    include_video: includeVideo,
                                    include_audio: includeAudio,
                                    video_codec: request.preset.videoCodecKind,
                                    max_video_height: request.preset.maxVideoHeight,
                                    video_bitrate_bps: request.preset.videoBitrateBPS,
                                    audio_bitrate_bps: request.preset.audioBitrateBPS,
                                    video_filter_desc: vFltCStr,
                                    audio_filter_desc: aFltCStr,
                                    strip_metadata: request.stripMetadata
                                )
                                return reprise_export_clip(
                                    &cfg,
                                    cExportProgressTrampoline,
                                    opaqueCtx,
                                    cancelBox.pointer,
                                    &errBuf,
                                    errBuf.count
                                )
                            }
                        }
                    }
                }

                if ret == 1 || Task.isCancelled {
                    throw ClipExportError.cancelled
                }
                guard ret == 0 else {
                    let msg = String(decoding: errBuf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    throw ClipExportError.exportFailed(msg)
                }

                let attrs = try? FileManager.default.attributesOfItem(atPath: request.outputURL.path)
                let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                let redactionCount = request.visualRedactions.count +
                    request.audioRedactions.count +
                    (request.muteAudioCompletely ? 1 : 0)

                return ClipExportResult(
                    outputURL: request.outputURL,
                    fileSizeBytes: fileSize,
                    durationSeconds: clipDuration.seconds,
                    redactionCount: redactionCount
                )
            }.value
        } onCancel: {
            cancelBox.cancel()
        }
    }

    private static func withOptionalCString<R>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        if let string {
            return string.withCString { body($0) }
        }
        return body(nil)
    }
}
