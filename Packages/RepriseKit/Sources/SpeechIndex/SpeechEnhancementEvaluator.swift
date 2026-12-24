import Accelerate
import CFFmpeg
import Foundation
import Listening
import PlaybackCore

/// Candidate speech enhancement algorithms evaluated side-by-side on identical noisy speech mixtures.
public enum SpeechEnhancementAlgorithm: String, CaseIterable, Sendable, Hashable {
    case original
    case dialogue
    case night
    case spectralFFT
    case rnnoise
    case voiceIsolation

    public var displayName: String {
        switch self {
        case .original: return "Original (Noisy Bypass)"
        case .dialogue: return "Dialogue (EQ + Comp)"
        case .night: return "Night (Heavy DRC)"
        case .spectralFFT: return "Spectral FFT (afftdn)"
        case .rnnoise: return "RNNoise (Neural RNN)"
        case .voiceIsolation: return "Voice Isolation (RNNoise + EQ/Comp)"
        }
    }

    public func ffmpegFilterGraph(rnnoiseModelPath: String? = ListeningGraphBuilder.bundledRNNoiseModelPath) -> String? {
        switch self {
        case .original:
            return nil
        case .dialogue:
            return ListeningGraphBuilder.ffmpegFilterGraph(parameters: .dialogue, channelLayout: "mono")
        case .night:
            return ListeningGraphBuilder.ffmpegFilterGraph(parameters: .night, channelLayout: "mono")
        case .spectralFFT:
            return ListeningGraphBuilder.spectralDenoiseGraph(
                noiseReductionDB: 16.0,
                noiseFloorDB: -25.0,
                channelLayout: "mono"
            )
        case .rnnoise:
            guard let modelPath = rnnoiseModelPath else { return nil }
            return ListeningGraphBuilder.standaloneRNNoiseGraph(
                modelPath: modelPath,
                mix: 1.0,
                channelLayout: "mono",
                includeHighpass: false
            )
        case .voiceIsolation:
            guard let modelPath = rnnoiseModelPath else { return nil }
            return ListeningGraphBuilder.voiceIsolationFilterGraph(
                modelPath: modelPath,
                mix: ListeningGraphBuilder.defaultNeuralMix,
                shaping: .voiceIsolation,
                channelLayout: "mono"
            )
        }
    }
}

public enum SyntheticNoiseKind: String, CaseIterable, Sendable, Hashable {
    case white
    case pink

    public var displayName: String {
        switch self {
        case .white: return "Broadband White Noise"
        case .pink: return "Pink Ambient Noise (1/f)"
        }
    }
}

/// Complete objective + downstream intelligence metrics for one speech enhancement pipeline.
public struct SpeechEnhancementMetrics: Sendable, Hashable {
    public let algorithm: SpeechEnhancementAlgorithm
    public let noiseKind: SyntheticNoiseKind
    public let targetInputSNRDB: Double
    /// Scale-invariant segmental SNR on VAD-confirmed speech frames (dB).
    public let segmentalSNRDB: Double
    /// Segmental SNR gain relative to the noisy Original baseline (dB).
    public let deltaSegmentalSNRDB: Double
    /// Noise floor reduction on VAD-confirmed non-speech frames relative to noisy Original (dB, higher = quieter background).
    public let noiseFloorSuppressionDB: Double
    /// Net separation gain between active speech RMS and non-speech noise RMS (dB, invariant to overall makeup gain).
    public let speechToNoiseSeparationGainDB: Double
    /// Mean Log-Spectral Distance on active speech frames against clean reference via Accelerate vDSP FFT (dB, lower = cleaner speech).
    public let logSpectralDistanceDB: Double
    /// Frame-level WebRTC VAD (mode 2) F1 agreement with the clean speech ground-truth mask (`0.0...1.0`).
    public let vadF1Score: Double
    /// Active-frame P90 - P10 loudness range (dB).
    public let dynamicRangeDB: Double
    /// Processing wall-clock time divided by audio duration (`< 1.0` = faster than real time).
    public let realTimeFactor: Double
    /// Downstream on-device Apple SpeechAnalyzer Word Error Rate (`0.0...1.0+`, nil if ASR skipped).
    public let asrWordErrorRate: Double?
    /// Raw transcript produced by Apple SpeechAnalyzer on the enhanced signal (nil if ASR skipped).
    public let asrTranscript: String?
}

public enum SpeechEnhancementEvaluationError: LocalizedError, Sendable {
    case decodeFailed(String)
    case filterFailed(String)
    case insufficientAudio

    public var errorDescription: String? {
        switch self {
        case .decodeFailed(let msg): return "Audio decode failed: \(msg)"
        case .filterFailed(let msg): return "Audio filter failed: \(msg)"
        case .insufficientAudio: return "Audio clip is too short for evaluation."
        }
    }
}

/// Objective Speech Enhancement Evaluation Harness combining:
/// 1. `CFFmpeg` (`libavfilter`) filter execution (Dialogue, Night, Spectral FFT `afftdn`, Neural RNNoise `arnndn`, Voice Isolation)
/// 2. `CWebRTCVAD` (mode 2) speech vs. non-speech frame segmentation & VAD F1 scoring
/// 3. Apple `Accelerate` (`vDSP`) FFT Log-Spectral Distance (LSD) measurement
/// 4. Optional live on-device Apple `SpeechAnalyzer` Word Error Rate (WER) evaluation
public enum SpeechEnhancementEvaluator {
    public static let evaluationSampleRate = 48_000

    /// Decodes any audio/video file to mono 48 kHz Float32 PCM using `CFFmpeg`.
    public static func decodeFileToMono48k(path: String, streamIndex: Int = -1) throws -> [Float] {
        var outPtr: UnsafeMutablePointer<Float>?
        var outCount: Int32 = 0
        var errBuf = [CChar](repeating: 0, count: 256)
        let ret = reprise_audio_decode_file_pcm_f32(
            path,
            Int32(streamIndex),
            Int32(evaluationSampleRate),
            &outPtr,
            &outCount,
            &errBuf,
            errBuf.count
        )
        defer { reprise_audio_free_buffer(outPtr) }
        guard ret == 0, let ptr = outPtr, outCount > 0 else {
            let msg = String(decoding: errBuf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            throw SpeechEnhancementEvaluationError.decodeFailed(msg)
        }
        return Array(UnsafeBufferPointer(start: ptr, count: Int(outCount)))
    }

    /// Runs an FFmpeg `libavfilter` audio graph in memory on mono 48 kHz Float32 PCM and measures wall-clock duration.
    public static func applyFFmpegFilter(
        samples: [Float],
        sampleRate: Int = evaluationSampleRate,
        filterGraph: String?
    ) throws -> (output: [Float], elapsedSeconds: Double) {
        let start = CFAbsoluteTimeGetCurrent()
        var outPtr: UnsafeMutablePointer<Float>?
        var outCount: Int32 = 0
        var errBuf = [CChar](repeating: 0, count: 256)

        let ret: Int32 = samples.withUnsafeBufferPointer { buf in
            if let filterGraph, !filterGraph.isEmpty {
                return reprise_audio_filter_pcm_f32(
                    buf.baseAddress,
                    Int32(samples.count),
                    Int32(sampleRate),
                    filterGraph,
                    &outPtr,
                    &outCount,
                    &errBuf,
                    errBuf.count
                )
            } else {
                return reprise_audio_filter_pcm_f32(
                    buf.baseAddress,
                    Int32(samples.count),
                    Int32(sampleRate),
                    nil,
                    &outPtr,
                    &outCount,
                    &errBuf,
                    errBuf.count
                )
            }
        }
        let elapsed = max(0.0, CFAbsoluteTimeGetCurrent() - start)
        defer { reprise_audio_free_buffer(outPtr) }
        guard ret == 0, let ptr = outPtr, outCount > 0 else {
            let msg = String(decoding: errBuf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            throw SpeechEnhancementEvaluationError.filterFailed(msg)
        }
        return (Array(UnsafeBufferPointer(start: ptr, count: Int(outCount))), elapsed)
    }

    /// Mixes clean speech with deterministic white or pink noise calibrated to exact active-speech `targetSNRDB`.
    public static func mixWithNoise(
        cleanSpeech: [Float],
        noiseKind: SyntheticNoiseKind,
        targetSNRDB: Double,
        seed: UInt64 = 0x5245505249534501
    ) -> [Float] {
        guard !cleanSpeech.isEmpty else { return [] }
        let vadMask = computeWebRTCVADMask(samples48k: cleanSpeech)

        // Compute active speech RMS on VAD-positive frames (fallback to full clip if sparse).
        let speechRMS = maskedRMS(samples48k: cleanSpeech, mask: vadMask, wantSpeech: true)
        let refRMS = speechRMS > 1e-6 ? speechRMS : fullRMS(cleanSpeech)

        // Deterministic PRNG (xorshift64*) for 100% reproducible evaluations.
        var rng = seed
        func nextUniform() -> Float {
            rng ^= rng >> 12
            rng ^= rng << 25
            rng ^= rng >> 27
            let val = rng &* 2685821657736338717
            return Float(Double(val >> 11) / Double(1 << 53)) * 2.0 - 1.0
        }

        var noise = [Float](repeating: 0, count: cleanSpeech.count)
        switch noiseKind {
        case .white:
            for i in 0..<cleanSpeech.count {
                noise[i] = nextUniform()
            }
        case .pink:
            // Paul Kellet's refined 1/f pink noise filter (realistic ambient/cafe/wind spectrum).
            var b0: Float = 0, b1: Float = 0, b2: Float = 0
            var b3: Float = 0, b4: Float = 0, b5: Float = 0, b6: Float = 0
            for i in 0..<cleanSpeech.count {
                let w = nextUniform()
                b0 = 0.99886 * b0 + w * 0.0555179
                b1 = 0.99332 * b1 + w * 0.0750759
                b2 = 0.96900 * b2 + w * 0.1538520
                b3 = 0.86650 * b3 + w * 0.3104856
                b4 = 0.55000 * b4 + w * 0.5329522
                b5 = -0.7616 * b5 - w * 0.0168980
                noise[i] = (b0 + b1 + b2 + b3 + b4 + b5 + b6 + w * 0.5362) * 0.11
                b6 = w * 0.115926
            }
        }

        let rawNoiseRMS = max(1e-7, fullRMS(noise))
        let desiredNoiseRMS = refRMS / pow(10.0, targetSNRDB / 20.0)
        let scale = Float(desiredNoiseRMS / rawNoiseRMS)

        var mixed = [Float](repeating: 0, count: cleanSpeech.count)
        for i in 0..<cleanSpeech.count {
            let s = cleanSpeech[i] + noise[i] * scale
            mixed[i] = max(-0.999, min(0.999, s))
        }
        return mixed
    }

    /// Evaluates all specified algorithms on `cleanSpeech` corrupted with `noiseKind` at `targetSNRDB`.
    public static func evaluateSuite(
        cleanSpeech: [Float],
        referenceTranscript: String? = nil,
        noiseKind: SyntheticNoiseKind = .pink,
        targetSNRDB: Double = 5.0,
        algorithms: [SpeechEnhancementAlgorithm] = SpeechEnhancementAlgorithm.allCases,
        runAppleSpeechASR: Bool = false,
        asrLocale: Locale = Locale(identifier: "en-US"),
        rnnoiseModelPath: String? = ListeningGraphBuilder.bundledRNNoiseModelPath
    ) async throws -> [SpeechEnhancementMetrics] {
        guard cleanSpeech.count >= evaluationSampleRate else {
            throw SpeechEnhancementEvaluationError.insufficientAudio
        }

        let cleanVADMask = computeWebRTCVADMask(samples48k: cleanSpeech)
        let strictNoiseMask = erodeNonSpeechMask(cleanVADMask, guardFrames: 4)
        let noisy = mixWithNoise(cleanSpeech: cleanSpeech, noiseKind: noiseKind, targetSNRDB: targetSNRDB)
        let audioDurationSec = Double(noisy.count) / Double(evaluationSampleRate)

        // Baseline measurements on noisy Original input
        let baselineSegSNR = computeScaleInvariantSegSNR(clean: cleanSpeech, test: noisy, vadMask: cleanVADMask)
        let baselineNoiseRMS = max(1e-9, maskedRMS(samples48k: noisy, mask: strictNoiseMask, wantSpeech: false))
        let baselineSpeechRMS = max(1e-9, maskedRMS(samples48k: noisy, mask: cleanVADMask, wantSpeech: true))
        let baselineSNRGapDB = 20.0 * log10(baselineSpeechRMS / baselineNoiseRMS)

        var results: [SpeechEnhancementMetrics] = []
        for algo in algorithms {
            let graph = algo.ffmpegFilterGraph(rnnoiseModelPath: rnnoiseModelPath)
            if algo != .original && graph == nil {
                continue
            }

            let (rawEnhanced, elapsed) = try applyFFmpegFilter(
                samples: noisy,
                sampleRate: evaluationSampleRate,
                filterGraph: graph
            )

            // Align length & compensate constant filter group delay via phase-invariant energy-envelope correlation (±30 ms).
            let aligned = alignLatencyByEnvelope(reference: cleanSpeech, candidate: rawEnhanced, maxShiftSamples: 1440)

            let segSNR = computeScaleInvariantSegSNR(clean: cleanSpeech, test: aligned, vadMask: cleanVADMask)
            let noiseRMS = max(1e-9, maskedRMS(samples48k: aligned, mask: strictNoiseMask, wantSpeech: false))
            let speechRMS = max(1e-9, maskedRMS(samples48k: aligned, mask: cleanVADMask, wantSpeech: true))

            let noiseSuppressionDB = 20.0 * log10(baselineNoiseRMS / noiseRMS)
            let snrGapDB = 20.0 * log10(speechRMS / noiseRMS)
            let separationGainDB = snrGapDB - baselineSNRGapDB
            let lsdDB = computeLogSpectralDistanceDB(clean: cleanSpeech, test: aligned, vadMask: cleanVADMask)
            let testVADMask = computeWebRTCVADMask(samples48k: aligned)
            let vadF1 = computeF1Score(reference: cleanVADMask, predicted: testVADMask)
            let dynamicRange = computeDynamicRangeDB(samples48k: aligned)
            let rtf = elapsed / max(0.001, audioDurationSec)

            var wer: Double?
            var transcript: String?
            if runAppleSpeechASR, let refText = referenceTranscript, !refText.isEmpty {
                if let hyp = try? await AppleAISubtitleTranscriber.transcribeMonoPCM(
                    samples: aligned,
                    sampleRate: Double(evaluationSampleRate),
                    locale: asrLocale
                ) {
                    transcript = hyp
                    wer = computeWordErrorRate(reference: refText, hypothesis: hyp)
                }
            }

            results.append(SpeechEnhancementMetrics(
                algorithm: algo,
                noiseKind: noiseKind,
                targetInputSNRDB: targetSNRDB,
                segmentalSNRDB: segSNR,
                deltaSegmentalSNRDB: segSNR - baselineSegSNR,
                noiseFloorSuppressionDB: noiseSuppressionDB,
                speechToNoiseSeparationGainDB: separationGainDB,
                logSpectralDistanceDB: lsdDB,
                vadF1Score: vadF1,
                dynamicRangeDB: dynamicRange,
                realTimeFactor: rtf,
                asrWordErrorRate: wer,
                asrTranscript: transcript
            ))
        }

        return results
    }

    /// Formats evaluation metrics as a readable Markdown table.
    public static func formatMarkdownTable(_ metrics: [SpeechEnhancementMetrics]) -> String {
        var lines: [String] = []
        lines.append("| Algorithm | ΔSegSNR (dB) | Noise Drop (dB) | Speech/Noise Gain (dB) | LSD (dB ↓) | VAD F1 | Dyn Range (dB) | ASR WER | RTF |")
        lines.append("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
        for m in metrics {
            let werStr: String
            if let wer = m.asrWordErrorRate {
                werStr = String(format: "%.1f%%", wer * 100.0)
            } else {
                werStr = "—"
            }
            lines.append(String(
                format: "| %@ | %+.2f | %+.2f | %+.2f | %.2f | %.3f | %.2f | %@ | %.4fx |",
                m.algorithm.displayName,
                m.deltaSegmentalSNRDB,
                m.noiseFloorSuppressionDB,
                m.speechToNoiseSeparationGainDB,
                m.logSpectralDistanceDB,
                m.vadF1Score,
                m.dynamicRangeDB,
                werStr,
                m.realTimeFactor
            ))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Signal Analysis Primitives (WebRTC VAD + Accelerate vDSP)

    /// Downsamples 48 kHz mono Float32 -> 16 kHz mono Int16 (3:1 averaging decimation) and runs WebRTC VAD (mode 2).
    public static func computeWebRTCVADMask(samples48k: [Float]) -> [Bool] {
        guard let vad = try? WebRTCVADWrapper(mode: WebRTCVADWrapper.defaultMode) else {
            return []
        }
        let frame48k = 960 // 20 ms at 48 kHz
        let frameCount = samples48k.count / frame48k
        var mask = [Bool](repeating: false, count: frameCount)
        var frame16k = [Int16](repeating: 0, count: 320)

        for f in 0..<frameCount {
            let base = f * frame48k
            for i in 0..<320 {
                let idx = base + i * 3
                let avg = (samples48k[idx] + samples48k[idx + 1] + samples48k[idx + 2]) / 3.0
                let scaled = max(-32768.0, min(32767.0, avg * 32767.0))
                frame16k[i] = Int16(scaled)
            }
            mask[f] = (try? vad.isVoiced(samples: frame16k)) ?? false
        }
        return mask
    }

    public static func computeF1Score(reference: [Bool], predicted: [Bool]) -> Double {
        let count = min(reference.count, predicted.count)
        guard count > 0 else { return 0 }
        var tp = 0, fp = 0, fn = 0
        for i in 0..<count {
            switch (reference[i], predicted[i]) {
            case (true, true): tp += 1
            case (false, true): fp += 1
            case (true, false): fn += 1
            case (false, false): break
            }
        }
        let denom = 2 * tp + fp + fn
        return denom > 0 ? Double(2 * tp) / Double(denom) : 1.0
    }

    /// Computes normalized Word Error Rate (WER) using token-level Levenshtein distance.
    public static func computeWordErrorRate(reference: String, hypothesis: String) -> Double {
        let refWords = normalizeWords(reference)
        let hypWords = normalizeWords(hypothesis)
        guard !refWords.isEmpty else { return hypWords.isEmpty ? 0.0 : 1.0 }

        var dp = Array(0...hypWords.count)
        for (i, r) in refWords.enumerated() {
            var prevDiag = dp[0]
            dp[0] = i + 1
            for (j, h) in hypWords.enumerated() {
                let oldUp = dp[j + 1]
                let cost = (r == h) ? 0 : 1
                dp[j + 1] = min(dp[j + 1] + 1, dp[j] + 1, prevDiag + cost)
                prevDiag = oldUp
            }
        }
        return Double(dp[hypWords.count]) / Double(refWords.count)
    }

    private static func normalizeWords(_ text: String) -> [String] {
        let lowered = text.lowercased()
        let cleaned = lowered.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(cleaned).split(separator: " ").map(String.init)
    }

    /// Erodes non-speech regions by `guardFrames` (20 ms each) around speech transitions so IIR decay
    /// and compressor release tails right after speech aren't miscounted as steady background noise floor.
    private static func erodeNonSpeechMask(_ speechMask: [Bool], guardFrames: Int) -> [Bool] {
        var result = speechMask
        for i in 0..<speechMask.count where !speechMask[i] {
            let lo = max(0, i - guardFrames)
            let hi = min(speechMask.count - 1, i + guardFrames)
            for j in lo...hi where speechMask[j] {
                result[i] = true
                break
            }
        }
        return result
    }

    /// Compensates constant filter group delay (e.g. RNNoise 10 ms lookahead + limiter 5 ms lookahead)
    /// using phase-invariant short-time energy envelope cross-correlation so IIR EQ/HPF phase rotation
    /// cannot fool alignment.
    private static func alignLatencyByEnvelope(reference: [Float], candidate: [Float], maxShiftSamples: Int) -> [Float] {
        guard !reference.isEmpty, !candidate.isEmpty else { return candidate }
        let block = 48 // 1 ms envelope resolution at 48 kHz
        let maxShiftBlocks = maxShiftSamples / block
        let refBlocks = reference.count / block
        let candBlocks = candidate.count / block
        let n = min(refBlocks, candBlocks)
        guard n > maxShiftBlocks * 2 + 10 else { return candidate }

        func buildEnvelope(_ x: [Float], blocks: Int) -> [Double] {
            var env = [Double](repeating: 0, count: blocks)
            for b in 0..<blocks {
                let base = b * block
                var e = 0.0
                for i in 0..<block {
                    let s = Double(x[base + i])
                    e += s * s
                }
                env[b] = sqrt(e / Double(block))
            }
            return env
        }

        let refEnv = buildEnvelope(reference, blocks: n)
        let candEnv = buildEnvelope(candidate, blocks: candBlocks)

        // Mean-centered normalized cross-correlation over [-maxShiftBlocks ... +maxShiftBlocks]
        // prevents both overlap-length bias and negative-lag misses (e.g. alimiter latency compensation).
        let startIdx = maxShiftBlocks
        let endIdx = min(n, candBlocks) - maxShiftBlocks
        guard endIdx > startIdx + 10 else { return candidate }
        let fixedCount = endIdx - startIdx

        var refMean = 0.0
        for i in startIdx..<endIdx { refMean += refEnv[i] }
        refMean /= Double(fixedCount)

        var bestBlockShift = 0
        var bestCorr = -Double.infinity
        for shift in (-maxShiftBlocks)...maxShiftBlocks {
            var candMean = 0.0
            for i in startIdx..<endIdx { candMean += candEnv[i + shift] }
            candMean /= Double(fixedCount)

            var num = 0.0
            var denR = 0.0
            var denC = 0.0
            for i in startIdx..<endIdx {
                let dr = refEnv[i] - refMean
                let dc = candEnv[i + shift] - candMean
                num += dr * dc
                denR += dr * dr
                denC += dc * dc
            }
            let corr = num / max(1e-12, sqrt(denR * denC))
            if corr > bestCorr {
                bestCorr = corr
                bestBlockShift = shift
            }
        }

        let coarseSampleShift = bestBlockShift * block

        // Stage 2: Fine sample-accurate refinement within ±block around coarse envelope peak
        let probeStart = max(maxShiftSamples, 0)
        let probeEnd = min(reference.count, candidate.count, evaluationSampleRate * 5) - maxShiftSamples
        var bestSampleShift = coarseSampleShift
        if probeEnd > probeStart + 100 {
            var bestSampleCorr = -Double.infinity
            let lo = max(-maxShiftSamples, coarseSampleShift - block)
            let hi = min(maxShiftSamples, coarseSampleShift + block)
            for shift in lo...hi {
                var sum = 0.0
                var i = probeStart
                while i < probeEnd {
                    sum += Double(reference[i]) * Double(candidate[i + shift])
                    i += 2
                }
                if sum > bestSampleCorr {
                    bestSampleCorr = sum
                    bestSampleShift = shift
                }
            }
        }

        var aligned = [Float](repeating: 0, count: reference.count)
        for i in 0..<reference.count {
            let srcIdx = i + bestSampleShift
            if srcIdx >= 0 && srcIdx < candidate.count {
                aligned[i] = candidate[srcIdx]
            }
        }
        return aligned
    }

    /// Scale-invariant Segmental SNR (SI-SegSNR) across 20 ms VAD-confirmed speech frames, clamped to [-10, 35] dB.
    private static func computeScaleInvariantSegSNR(clean: [Float], test: [Float], vadMask: [Bool]) -> Double {
        let frameSize = 960
        let frameCount = min(clean.count, test.count) / frameSize
        guard frameCount > 0 else { return 0 }

        // Global least-squares scale factor on speech frames so makeup gain does not inflate error.
        var dot = 0.0
        var energyClean = 0.0
        for f in 0..<frameCount {
            if f < vadMask.count && !vadMask[f] { continue }
            let base = f * frameSize
            for i in 0..<frameSize {
                let c = Double(clean[base + i])
                let t = Double(test[base + i])
                dot += t * c
                energyClean += c * c
            }
        }
        let alpha = energyClean > 1e-12 ? (dot / energyClean) : 1.0
        let invAlpha = abs(alpha) > 1e-6 ? (1.0 / alpha) : 1.0

        var snrSum = 0.0
        var usedFrames = 0
        for f in 0..<frameCount {
            if f < vadMask.count && !vadMask[f] { continue }
            let base = f * frameSize
            var sigP = 0.0
            var errP = 0.0
            for i in 0..<frameSize {
                let c = Double(clean[base + i])
                let tNorm = Double(test[base + i]) * invAlpha
                let e = tNorm - c
                sigP += c * c
                errP += e * e
            }
            guard sigP > 1e-8 else { continue }
            let frameSNR = 10.0 * log10(sigP / max(1e-12, errP))
            snrSum += max(-10.0, min(35.0, frameSNR))
            usedFrames += 1
        }
        return usedFrames > 0 ? (snrSum / Double(usedFrames)) : 0.0
    }

    /// Mean Log-Spectral Distance (LSD, dB) across active speech frames using Apple Accelerate (`vDSP`).
    private static func computeLogSpectralDistanceDB(clean: [Float], test: [Float], vadMask: [Bool]) -> Double {
        let fftSize = 1024
        let log2n = vDSP_Length(10)
        let half = fftSize / 2
        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return 0
        }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))

        // Normalize test speech RMS to clean speech RMS so LSD reflects spectral coloration, not volume offset.
        let cleanRMS = max(1e-7, maskedRMS(samples48k: clean, mask: vadMask, wantSpeech: true))
        let testRMS = max(1e-7, maskedRMS(samples48k: test, mask: vadMask, wantSpeech: true))
        let gain = Float(cleanRMS / testRMS)

        let frameStep = 960
        let frameCount = min(clean.count - fftSize, test.count - fftSize) / frameStep
        guard frameCount > 0 else { return 0 }

        var cleanMag = [Float](repeating: 0, count: half)
        var testMag = [Float](repeating: 0, count: half)
        var windowed = [Float](repeating: 0, count: fftSize)
        var realBuf = [Float](repeating: 0, count: half)
        var imagBuf = [Float](repeating: 0, count: half)

        func computePowerSpectrum(source: [Float], offset: Int, scale: Float, into outPower: inout [Float]) {
            for i in 0..<fftSize {
                windowed[i] = source[offset + i] * scale * window[i]
            }
            realBuf.withUnsafeMutableBufferPointer { rPtr in
                imagBuf.withUnsafeMutableBufferPointer { iPtr in
                    var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                    windowed.withUnsafeBufferPointer { wPtr in
                        wPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { complexPtr in
                            vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(half))
                        }
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &outPower, 1, vDSP_Length(half))
                }
            }
        }

        // Speech band bins: 100 Hz ... 7500 Hz at 48 kHz / 1024 (~46.875 Hz/bin -> bins 2...160)
        let minBin = 2
        let maxBin = min(half - 1, 160)
        var lsdSum = 0.0
        var usedFrames = 0

        for f in 0..<frameCount {
            if f < vadMask.count && !vadMask[f] { continue }
            let offset = f * frameStep
            computePowerSpectrum(source: clean, offset: offset, scale: 1.0, into: &cleanMag)
            computePowerSpectrum(source: test, offset: offset, scale: gain, into: &testMag)

            var sqDiffSum = 0.0
            let bins = maxBin - minBin + 1
            for k in minBin...maxBin {
                let lc = 10.0 * log10(Double(cleanMag[k]) + 1e-10)
                let lt = 10.0 * log10(Double(testMag[k]) + 1e-10)
                let diff = lc - lt
                sqDiffSum += diff * diff
            }
            lsdSum += sqrt(sqDiffSum / Double(bins))
            usedFrames += 1
        }
        return usedFrames > 0 ? (lsdSum / Double(usedFrames)) : 0.0
    }

    private static func maskedRMS(samples48k: [Float], mask: [Bool], wantSpeech: Bool) -> Double {
        let frameSize = 960
        let frameCount = min(samples48k.count / frameSize, mask.count)
        var sqSum = 0.0
        var totalSamples = 0
        for f in 0..<frameCount {
            guard mask[f] == wantSpeech else { continue }
            let base = f * frameSize
            for i in 0..<frameSize {
                let s = Double(samples48k[base + i])
                sqSum += s * s
            }
            totalSamples += frameSize
        }
        return totalSamples > 0 ? sqrt(sqSum / Double(totalSamples)) : 0.0
    }

    private static func fullRMS(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        var meanSq: Float = 0
        vDSP_measqv(samples, 1, &meanSq, vDSP_Length(samples.count))
        return sqrt(Double(max(0, meanSq)))
    }

    /// Active-frame quiet-to-loud loudness range (P90 - P10 of 200 ms RMS windows above -60 dBFS).
    private static func computeDynamicRangeDB(samples48k: [Float]) -> Double {
        let win = evaluationSampleRate / 5 // 200 ms
        let count = samples48k.count / win
        guard count > 0 else { return 0 }
        var levelsDB: [Double] = []
        levelsDB.reserveCapacity(count)
        for i in 0..<count {
            let base = i * win
            var sq = 0.0
            for j in 0..<win {
                let s = Double(samples48k[base + j])
                sq += s * s
            }
            let rms = sqrt(sq / Double(win))
            let db = 20.0 * log10(max(1e-9, rms))
            if db > -60.0 {
                levelsDB.append(db)
            }
        }
        guard levelsDB.count >= 2 else { return 0 }
        levelsDB.sort()
        let p10 = levelsDB[Int(Double(levelsDB.count - 1) * 0.10)]
        let p90 = levelsDB[Int(Double(levelsDB.count - 1) * 0.90)]
        return max(0.0, p90 - p10)
    }
}
