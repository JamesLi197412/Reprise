import AVFoundation
import CFFmpeg
import CoreMedia
import Foundation
import Listening
import PlaybackCore
import Speech

public struct SpeechLocaleOption: Sendable, Hashable, Identifiable {
    public var id: String { identifier }
    public let identifier: String
    public let displayName: String
    public let isInstalled: Bool

    public init(identifier: String, displayName: String, isInstalled: Bool) {
        self.identifier = identifier
        self.displayName = displayName
        self.isInstalled = isInstalled
    }
}

public enum AITranscriptionProgress: Sendable, Hashable {
    case preparingModel(localeName: String, fraction: Double?)
    case transcribing(localeName: String, fraction: Double, cueCount: Int)
    case completed(srtURL: URL, localeName: String, cueCount: Int)
}

public enum AITranscriptionError: LocalizedError, Sendable {
    case osVersionUnsupported
    case appleSpeechUnavailable
    case localeUnsupported(String)
    case modelDownloadFailed(String)
    case audioTrackUnavailable(String)
    case audioFormatNegotiationFailed
    case cancelled
    case noSpeechDetected

    public var errorDescription: String? {
        switch self {
        case .osVersionUnsupported:
            return "On-device Apple SpeechAnalyzer requires macOS 26 or newer. Playback and Replay continue working normally."
        case .appleSpeechUnavailable:
            return "Apple on-device SpeechTranscriber is unavailable on this Mac."
        case .localeUnsupported(let name):
            return "On-device Apple Speech does not support \(name) on this Mac."
        case .modelDownloadFailed(let detail):
            return "Could not prepare the on-device Apple Speech model: \(detail)"
        case .audioTrackUnavailable(let detail):
            return "Could not decode the selected audio track for transcription: \(detail)"
        case .audioFormatNegotiationFailed:
            return "Could not negotiate a compatible PCM format for Apple SpeechAnalyzer."
        case .cancelled:
            return "Subtitle generation was cancelled."
        case .noSpeechDetected:
            return "No spoken dialogue was recognized in the selected audio track."
        }
    }
}

/// On-device Apple AI subtitle generator backed by Apple's `SpeechAnalyzer` + `SpeechTranscriber`
/// (macOS 26+) fed directly from Reprise's read-only `CFFmpeg` audio decoder.
///
/// Key properties:
/// - Runs 100% on-device using Apple Silicon Neural Engine (no cloud upload, no API key).
/// - Works across EVERY container and codec supported by FFmpeg/libmpv (MKV, WebM, MP4, MOV, AC-3, E-AC-3, Opus, AAC, FLAC).
/// - Writes derived UTF-8 `.srt` tracks into Reprise's cache/temp directory, never modifying the original media file.
/// - Fully cancellable with live model-asset & transcription progress reporting.
public enum AppleAISubtitleTranscriber {
    public static var isSupportedOnThisMac: Bool {
        if #available(macOS 26.0, *) {
            return SpeechTranscriber.isAvailable
        }
        return false
    }

    /// Lists available on-device Apple Speech locales sorted with installed models first.
    public static func availableLocales() async -> [SpeechLocaleOption] {
        guard #available(macOS 26.0, *), SpeechTranscriber.isAvailable else {
            return []
        }

        let supported = await SpeechTranscriber.supportedLocales
        let installed = Set((await SpeechTranscriber.installedLocales).map { $0.identifier(.bcp47).lowercased() })

        var seen = Set<String>()
        var options: [SpeechLocaleOption] = []
        for locale in supported {
            let bcp47 = locale.identifier(.bcp47)
            let key = bcp47.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)

            let name = Locale.current.localizedString(forIdentifier: bcp47) ?? bcp47
            options.append(SpeechLocaleOption(
                identifier: bcp47,
                displayName: name,
                isInstalled: installed.contains(key)
            ))
        }

        return options.sorted { lhs, rhs in
            if lhs.isInstalled != rhs.isInstalled {
                return lhs.isInstalled && !rhs.isInstalled
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    /// Resolves the best on-device Apple Speech locale matching an audio track's ISO-639 language tag.
    public static func recommendedLocale(forAudioLanguage languageTag: String?) async -> Locale {
        let fallback = Locale.current
        guard #available(macOS 26.0, *), SpeechTranscriber.isAvailable else {
            return fallback
        }

        if let canonical = TrackSelectionPolicy.canonicalLanguage(languageTag) {
            let candidate: Locale
            switch canonical {
            case "en": candidate = Locale(identifier: "en-US")
            case "de": candidate = Locale(identifier: "de-DE")
            case "fr": candidate = Locale(identifier: "fr-FR")
            case "es": candidate = Locale(identifier: "es-ES")
            case "it": candidate = Locale(identifier: "it-IT")
            case "ja": candidate = Locale(identifier: "ja-JP")
            case "ko": candidate = Locale(identifier: "ko-KR")
            case "zh": candidate = Locale(identifier: "zh-CN")
            case "pt": candidate = Locale(identifier: "pt-BR")
            default: candidate = Locale(identifier: canonical)
            }
            if let matched = await SpeechTranscriber.supportedLocale(equivalentTo: candidate) {
                return matched
            }
        }

        if let currentMatched = await SpeechTranscriber.supportedLocale(equivalentTo: fallback) {
            return currentMatched
        }
        if let installedFirst = (await SpeechTranscriber.installedLocales).first {
            return installedFirst
        }
        if let supportedFirst = (await SpeechTranscriber.supportedLocales).first {
            return supportedFirst
        }
        return Locale(identifier: "en-US")
    }

    /// Transcribes `track` from `filePath` on-device into a timed UTF-8 `.srt` file at `outputURL`.
    /// When `denoiseSpeech` is `true` and the bundled RNNoise model + `arnndn` filter are available,
    /// decoded audio is pre-cleaned through neural RNNoise + 80 Hz highpass before entering Apple SpeechAnalyzer.
    public static func generateSRT(
        filePath: String,
        track: MediaTrack,
        demuxerStartTime: MediaTime,
        duration: MediaTime,
        locale: Locale,
        outputURL: URL,
        denoiseSpeech: Bool = true,
        onProgress: @escaping @Sendable (AITranscriptionProgress) -> Void
    ) async throws -> (srtURL: URL, cueCount: Int) {
        guard #available(macOS 26.0, *) else {
            throw AITranscriptionError.osVersionUnsupported
        }
        return try await generateSRTMacOS26(
            filePath: filePath,
            track: track,
            demuxerStartTime: demuxerStartTime,
            duration: duration,
            locale: locale,
            outputURL: outputURL,
            denoiseSpeech: denoiseSpeech,
            onProgress: onProgress
        )
    }

    /// Transcribes in-memory mono Float32 PCM samples directly on-device using Apple SpeechAnalyzer.
    /// Used by `SpeechEnhancementEvaluator` to measure real ASR Word Error Rate (WER) across enhancement pipelines.
    public static func transcribeMonoPCM(
        samples: [Float],
        sampleRate: Double,
        locale: Locale = Locale(identifier: "en-US")
    ) async throws -> String {
        guard #available(macOS 26.0, *) else {
            throw AITranscriptionError.osVersionUnsupported
        }
        guard SpeechTranscriber.isAvailable else {
            throw AITranscriptionError.appleSpeechUnavailable
        }
        guard let resolvedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw AITranscriptionError.localeUnsupported(locale.identifier)
        }

        let transcriber = SpeechTranscriber(
            locale: resolvedLocale,
            preset: .timeIndexedTranscriptionWithAlternatives
        )
        let assetStatus = await AssetInventory.status(forModules: [transcriber])
        guard assetStatus == .installed else {
            throw AITranscriptionError.localeUnsupported("Model not installed for \(resolvedLocale.identifier)")
        }

        guard let sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw AITranscriptionError.audioFormatNegotiationFailed
        }
        let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: sourceFormat
        ) ?? sourceFormat
        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw AITranscriptionError.audioFormatNegotiationFailed
        }

        let analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: SpeechAnalyzer.Options(priority: .utility, modelRetention: .whileInUse)
        )
        try await analyzer.prepareToAnalyze(in: targetFormat)

        var inputContinuation: AsyncStream<AnalyzerInput>.Continuation!
        let inputStream = AsyncStream<AnalyzerInput>(bufferingPolicy: .unbounded) { cont in
            inputContinuation = cont
        }
        let feedCont = inputContinuation!

        let collector = Task<[String], Error> {
            var parts: [String] = []
            for try await result in transcriber.results {
                guard result.isFinal else { continue }
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    parts.append(text)
                }
            }
            return parts
        }

        let feeder = Task.detached(priority: .utility) {
            defer { feedCont.finish() }
            let chunkFrames = max(1, Int(sampleRate * 0.5))
            var offset = 0
            var nextStartUs: Int64 = 0
            while offset < samples.count {
                let count = min(chunkFrames, samples.count - offset)
                guard let srcBuf = AVAudioPCMBuffer(
                    pcmFormat: sourceFormat,
                    frameCapacity: AVAudioFrameCount(count)
                ) else { break }
                srcBuf.frameLength = AVAudioFrameCount(count)
                if let ch = srcBuf.floatChannelData?[0] {
                    samples.withUnsafeBufferPointer { raw in
                        if let base = raw.baseAddress {
                            ch.update(from: base.advanced(by: offset), count: count)
                        }
                    }
                }

                let outputBuffer: AVAudioPCMBuffer
                if sourceFormat == targetFormat {
                    outputBuffer = srcBuf
                } else {
                    let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
                    let outCap = AVAudioFrameCount(ceil(Double(count) * ratio)) + 64
                    guard let dstBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else {
                        offset += count
                        continue
                    }
                    var consumed = false
                    var convErr: NSError?
                    let status = converter.convert(to: dstBuf, error: &convErr) { _, outStatus in
                        if consumed {
                            outStatus.pointee = .noDataNow
                            return nil
                        }
                        consumed = true
                        outStatus.pointee = .haveData
                        return srcBuf
                    }
                    if status == .error || dstBuf.frameLength == 0 {
                        offset += count
                        continue
                    }
                    outputBuffer = dstBuf
                }

                let rawStartUs = Int64((Double(offset) / sampleRate) * 1_000_000.0)
                let safeStartUs = max(nextStartUs, rawStartUs)
                let startCM = CMTime(value: safeStartUs, timescale: 1_000_000)
                feedCont.yield(AnalyzerInput(buffer: outputBuffer, bufferStartTime: startCM))
                let durUs = Int64((Double(outputBuffer.frameLength) / targetFormat.sampleRate * 1_000_000.0).rounded())
                nextStartUs = safeStartUs + max(1, durUs)
                offset += count
            }
        }

        _ = try await analyzer.analyzeSequence(inputStream)
        await feeder.value
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        let parts = try await collector.value
        return parts.joined(separator: " ")
    }

    @available(macOS 26.0, *)
    private static func generateSRTMacOS26(
        filePath: String,
        track: MediaTrack,
        demuxerStartTime: MediaTime,
        duration: MediaTime,
        locale: Locale,
        outputURL: URL,
        denoiseSpeech: Bool,
        onProgress: @escaping @Sendable (AITranscriptionProgress) -> Void
    ) async throws -> (srtURL: URL, cueCount: Int) {
        guard SpeechTranscriber.isAvailable else {
            throw AITranscriptionError.appleSpeechUnavailable
        }

        guard let resolvedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            let name = Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
            throw AITranscriptionError.localeUnsupported(name)
        }
        let localeName = Locale.current.localizedString(forIdentifier: resolvedLocale.identifier(.bcp47))
            ?? resolvedLocale.identifier

        let transcriber = SpeechTranscriber(
            locale: resolvedLocale,
            preset: .timeIndexedTranscriptionWithAlternatives
        )

        // Ensure on-device model asset is installed (100% local when already installed; uses Apple system
        // AssetInventory installer if the language asset hasn't been fetched yet).
        let assetStatus = await AssetInventory.status(forModules: [transcriber])
        switch assetStatus {
        case .unsupported:
            throw AITranscriptionError.localeUnsupported(localeName)
        case .installed:
            break
        case .supported, .downloading:
            onProgress(.preparingModel(localeName: localeName, fraction: nil))
            do {
                if let installer = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    let installProgress = installer.progress
                    let pollTask = Task {
                        while !Task.isCancelled && !installProgress.isFinished {
                            onProgress(.preparingModel(
                                localeName: localeName,
                                fraction: installProgress.fractionCompleted
                            ))
                            try? await Task.sleep(for: .milliseconds(250))
                        }
                    }
                    defer { pollTask.cancel() }
                    try await installer.downloadAndInstall()
                }
            } catch is CancellationError {
                throw AITranscriptionError.cancelled
            } catch {
                throw AITranscriptionError.modelDownloadFailed(error.localizedDescription)
            }
        @unknown default:
            break
        }

        try Task.checkCancellation()

        // Validate audio stream index & open read-only FFmpeg decoder.
        guard let ffIndex = track.ffIndex else {
            throw AITranscriptionError.audioTrackUnavailable("Audio track has no FFmpeg stream index.")
        }

        guard let sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ) else {
            throw AITranscriptionError.audioFormatNegotiationFailed
        }

        let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: sourceFormat
        ) ?? sourceFormat

        guard AVAudioConverter(from: sourceFormat, to: targetFormat) != nil else {
            throw AITranscriptionError.audioFormatNegotiationFailed
        }

        let analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: SpeechAnalyzer.Options(priority: .utility, modelRetention: .whileInUse)
        )
        try await analyzer.prepareToAnalyze(in: targetFormat)

        let totalUs = max(1, duration.microseconds)
        onProgress(.transcribing(localeName: localeName, fraction: 0.0, cueCount: 0))

        // Build input AsyncStream fed by a background FFmpeg decode task.
        var inputContinuation: AsyncStream<AnalyzerInput>.Continuation!
        let inputStream = AsyncStream<AnalyzerInput>(bufferingPolicy: .unbounded) { cont in
            inputContinuation = cont
        }
        let feedCont = inputContinuation!

        // Collect finalized timed transcript segments concurrently while feeding audio.
        let segmentCollector = Task<[TimedTranscriptSegment], Error> {
            var segments: [TimedTranscriptSegment] = []
            for try await result in transcriber.results {
                try Task.checkCancellation()
                guard result.isFinal else { continue }
                let extracted = Self.extractTimedSegments(from: result)
                if !extracted.isEmpty {
                    segments.append(contentsOf: extracted)
                    let lastUs = extracted.last?.end.microseconds ?? 0
                    let frac = min(0.99, max(0.0, Double(lastUs) / Double(totalUs)))
                    onProgress(.transcribing(
                        localeName: localeName,
                        fraction: frac,
                        cueCount: segments.count
                    ))
                }
            }
            return segments
        }

        // Decode audio via CFFmpeg on a dedicated utility task and yield 0.5 s chunks to SpeechAnalyzer.
        let decoderTask = Task.detached(priority: .utility) {
            defer { feedCont.finish() }

            guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
                throw AITranscriptionError.audioFormatNegotiationFailed
            }

            var streamInfo = RepriseAudioStreamInfo()
            var errBuf = [CChar](repeating: 0, count: 256)
            guard let dec = reprise_audio_decoder_open(
                filePath,
                Int32(ffIndex),
                track.codec ?? "",
                track.language ?? "",
                Int32(track.channelCount ?? 0),
                demuxerStartTime.microseconds,
                &streamInfo,
                &errBuf,
                errBuf.count
            ) else {
                let errMsg = String(
                    decoding: errBuf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) },
                    as: UTF8.self
                )
                throw AITranscriptionError.audioTrackUnavailable(errMsg)
            }
            defer { reprise_audio_decoder_close(dec) }

            // Optional neural RNNoise speech pre-denoising before Apple SpeechAnalyzer.
            if denoiseSpeech,
               reprise_ffmpeg_has_filter(ListeningGraphBuilder.neuralDenoiserFilterName),
               let modelPath = ListeningGraphBuilder.bundledRNNoiseModelPath,
               let denoiseGraph = ListeningGraphBuilder.standaloneRNNoiseGraph(
                   modelPath: modelPath,
                   mix: ListeningGraphBuilder.defaultNeuralMix,
                   channelLayout: "mono",
                   includeHighpass: true
               ) {
                var fltErr = [CChar](repeating: 0, count: 256)
                _ = reprise_audio_decoder_set_filter_graph(dec, denoiseGraph, &fltErr, fltErr.count)
            }

            let framesPerChunk = 25 // 25 * 20 ms = 0.5 s = 8,000 samples @ 16 kHz
            let chunkSampleCapacity = framesPerChunk * 320
            var chunkSamples = [Int16]()
            chunkSamples.reserveCapacity(chunkSampleCapacity)
            var chunkStartUs: Int64 = 0
            var hasChunkStart = false
            var lastBufferEndUs: Int64 = 0

            var frame20ms = [Int16](repeating: 0, count: 320)
            var ptsUs: Int64 = 0
            var discontinuity = false

            func flushChunk() throws {
                guard !chunkSamples.isEmpty else { return }
                let sampleCount = chunkSamples.count
                guard let srcBuf = AVAudioPCMBuffer(
                    pcmFormat: sourceFormat,
                    frameCapacity: AVAudioFrameCount(sampleCount)
                ) else { return }
                srcBuf.frameLength = AVAudioFrameCount(sampleCount)
                if let ch = srcBuf.int16ChannelData?[0] {
                    chunkSamples.withUnsafeBufferPointer { raw in
                        if let base = raw.baseAddress {
                            ch.update(from: base, count: sampleCount)
                        }
                    }
                }

                let outputBuffer: AVAudioPCMBuffer
                if sourceFormat == targetFormat {
                    outputBuffer = srcBuf
                } else {
                    let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
                    let outCap = AVAudioFrameCount(ceil(Double(sampleCount) * ratio)) + 64
                    guard let dstBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else {
                        return
                    }
                    var consumed = false
                    var convErr: NSError?
                    let status = converter.convert(to: dstBuf, error: &convErr) { _, outStatus in
                        if consumed {
                            outStatus.pointee = .noDataNow
                            return nil
                        }
                        consumed = true
                        outStatus.pointee = .haveData
                        return srcBuf
                    }
                    if status == .error || dstBuf.frameLength == 0 {
                        return
                    }
                    outputBuffer = dstBuf
                }

                // Enforce strictly monotonic, non-overlapping timestamps for Apple SpeechAnalyzer
                // (prevents negative lookahead PTS from RNNoise or resampler jitter from failing Code=17).
                let safeStartUs = max(lastBufferEndUs, max(0, chunkStartUs))
                let startCM = CMTime(value: safeStartUs, timescale: 1_000_000)
                feedCont.yield(AnalyzerInput(buffer: outputBuffer, bufferStartTime: startCM))
                let durUs = Int64((Double(outputBuffer.frameLength) / targetFormat.sampleRate * 1_000_000.0).rounded())
                lastBufferEndUs = safeStartUs + max(1, durUs)

                let progressFrac = min(0.98, max(0.0, Double(safeStartUs) / Double(totalUs)))
                onProgress(.transcribing(localeName: localeName, fraction: progressFrac, cueCount: 0))

                chunkSamples.removeAll(keepingCapacity: true)
                hasChunkStart = false
            }

            while !Task.isCancelled {
                let status = frame20ms.withUnsafeMutableBufferPointer { buf -> Int32 in
                    reprise_audio_decoder_read_frame_20ms(dec, buf.baseAddress, &ptsUs, &discontinuity)
                }
                if status < 0 {
                    throw AITranscriptionError.audioTrackUnavailable("Decode error while transcribing audio.")
                }
                if status == 0 {
                    try flushChunk()
                    break
                }
                if !hasChunkStart {
                    chunkStartUs = ptsUs
                    hasChunkStart = true
                }
                chunkSamples.append(contentsOf: frame20ms)
                if chunkSamples.count >= chunkSampleCapacity {
                    try flushChunk()
                }
            }
        }

        do {
            _ = try await analyzer.analyzeSequence(inputStream)
            try await decoderTask.value
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch is CancellationError {
            decoderTask.cancel()
            segmentCollector.cancel()
            await analyzer.cancelAndFinishNow()
            throw AITranscriptionError.cancelled
        } catch {
            decoderTask.cancel()
            segmentCollector.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }

        let rawSegments = try await segmentCollector.value
        let cues = SRTSubtitleFormatter.buildCues(from: rawSegments)
        guard !cues.isEmpty else {
            throw AITranscriptionError.noSpeechDetected
        }

        let srtText = SRTSubtitleFormatter.renderSRT(cues: cues)
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try srtText.write(to: outputURL, atomically: true, encoding: .utf8)

        onProgress(.completed(srtURL: outputURL, localeName: localeName, cueCount: cues.count))
        return (outputURL, cues.count)
    }

    @available(macOS 26.0, *)
    private static func extractTimedSegments(from result: SpeechTranscriber.Result) -> [TimedTranscriptSegment] {
        var segments: [TimedTranscriptSegment] = []

        // Prefer word/phrase-level `audioTimeRange` runs for tight cinema subtitle timing.
        for run in result.text.runs {
            let slice = String(result.text[run.range].characters)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !slice.isEmpty else { continue }
            if let cmRange = run.audioTimeRange,
               cmRange.start.isValid && cmRange.end.isValid {
                let startSec = CMTimeGetSeconds(cmRange.start)
                let endSec = CMTimeGetSeconds(cmRange.end)
                if startSec.isFinite && endSec.isFinite {
                    segments.append(TimedTranscriptSegment(
                        start: MediaTime(seconds: max(0, startSec)),
                        end: MediaTime(seconds: max(startSec, endSec)),
                        text: slice
                    ))
                }
            }
        }

        if !segments.isEmpty {
            return segments
        }

        // Fallback to the result's utterance-level range.
        let fullText = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fullText.isEmpty, result.range.start.isValid, result.range.end.isValid else {
            return []
        }
        let startSec = CMTimeGetSeconds(result.range.start)
        let endSec = CMTimeGetSeconds(result.range.end)
        guard startSec.isFinite && endSec.isFinite else { return [] }
        return [
            TimedTranscriptSegment(
                start: MediaTime(seconds: max(0, startSec)),
                end: MediaTime(seconds: max(startSec, endSec)),
                text: fullText
            )
        ]
    }
}
