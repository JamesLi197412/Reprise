import Foundation
import PlaybackCore

/// Validated DSP specification for an enhanced listening profile (Pages 9–11).
/// Never opens an audio device; produces deterministic, validated FFmpeg filter graphs
/// and structured mpv filter policies for `MPVAdapter`.
public struct ListeningDSPParameters: Sendable, Hashable, Codable {
    public let highpassHz: Double
    public let highpassPoles: Int
    public let eqFrequencyHz: Double
    public let eqQ: Double
    public let eqGainDB: Double
    public let compressorThresholdDB: Double
    public let compressorRatio: Double
    public let compressorAttackMs: Double
    public let compressorReleaseMs: Double
    public let compressorMakeupDB: Double
    public let compressorKnee: Double
    public let limiterCeilingDB: Double
    public let limiterAttackMs: Double
    public let limiterReleaseMs: Double

    public init(
        highpassHz: Double,
        highpassPoles: Int = 2,
        eqFrequencyHz: Double = 2300,
        eqQ: Double = 0.9,
        eqGainDB: Double,
        compressorThresholdDB: Double,
        compressorRatio: Double,
        compressorAttackMs: Double,
        compressorReleaseMs: Double,
        compressorMakeupDB: Double,
        compressorKnee: Double = 2.828,
        limiterCeilingDB: Double,
        limiterAttackMs: Double = 5,
        limiterReleaseMs: Double = 80
    ) {
        self.highpassHz = highpassHz
        self.highpassPoles = highpassPoles
        self.eqFrequencyHz = eqFrequencyHz
        self.eqQ = eqQ
        self.eqGainDB = eqGainDB
        self.compressorThresholdDB = compressorThresholdDB
        self.compressorRatio = compressorRatio
        self.compressorAttackMs = compressorAttackMs
        self.compressorReleaseMs = compressorReleaseMs
        self.compressorMakeupDB = compressorMakeupDB
        self.compressorKnee = compressorKnee
        self.limiterCeilingDB = limiterCeilingDB
        self.limiterAttackMs = limiterAttackMs
        self.limiterReleaseMs = limiterReleaseMs
    }

    /// Converts decibels to linear amplitude (`10^(dB / 20)`).
    public static func linearAmplitude(fromDecibels dB: Double) -> Double {
        pow(10.0, dB / 20.0)
    }

    public var compressorThresholdLinear: Double {
        Self.linearAmplitude(fromDecibels: compressorThresholdDB)
    }

    public var compressorMakeupLinear: Double {
        Self.linearAmplitude(fromDecibels: compressorMakeupDB)
    }

    public var limiterCeilingLinear: Double {
        Self.linearAmplitude(fromDecibels: limiterCeilingDB)
    }

    /// Validates parameter ranges before generating a filter graph.
    public var isValid: Bool {
        highpassHz > 10 && highpassHz < 1000 &&
        (highpassPoles == 1 || highpassPoles == 2) &&
        eqFrequencyHz >= 20 && eqFrequencyHz <= 20_000 &&
        eqQ > 0.1 && eqQ <= 10.0 &&
        eqGainDB >= -12.0 && eqGainDB <= 12.0 &&
        compressorThresholdLinear > 0.0001 && compressorThresholdLinear <= 1.0 &&
        compressorRatio >= 1.0 && compressorRatio <= 20.0 &&
        compressorAttackMs >= 0.01 && compressorAttackMs <= 2000 &&
        compressorReleaseMs >= 0.01 && compressorReleaseMs <= 9000 &&
        compressorMakeupLinear >= 1.0 && compressorMakeupLinear <= 64.0 &&
        compressorKnee >= 1.0 && compressorKnee <= 8.0 &&
        limiterCeilingLinear > 0.0625 && limiterCeilingLinear <= 1.0 &&
        limiterAttackMs >= 0.1 && limiterAttackMs <= 80 &&
        limiterReleaseMs >= 1 && limiterReleaseMs <= 8000
    }

    /// Fixed Dialogue preset parameters from Section 08 & 10.
    public static let dialogue = ListeningDSPParameters(
        highpassHz: 75,
        highpassPoles: 2,
        eqFrequencyHz: 2300,
        eqQ: 0.9,
        eqGainDB: 2.0,
        compressorThresholdDB: -20.0,
        compressorRatio: 1.8,
        compressorAttackMs: 12,
        compressorReleaseMs: 190,
        compressorMakeupDB: 1.5,
        compressorKnee: 2.828,
        limiterCeilingDB: -2.0,
        limiterAttackMs: 5,
        limiterReleaseMs: 80
    )

    /// Fixed Night preset parameters from Section 08 & 10.
    public static let night = ListeningDSPParameters(
        highpassHz: 70,
        highpassPoles: 2,
        eqFrequencyHz: 2300,
        eqQ: 0.9,
        eqGainDB: 1.5,
        compressorThresholdDB: -26.0,
        compressorRatio: 3.2,
        compressorAttackMs: 8,
        compressorReleaseMs: 320,
        compressorMakeupDB: 4.0,
        compressorKnee: 2.828,
        limiterCeilingDB: -4.0,
        limiterAttackMs: 5,
        limiterReleaseMs: 80
    )

    /// Fixed Voice Isolation post-RNNoise shaping parameters (gentle rumble cut + vocal presence + transparent leveling).
    public static let voiceIsolation = ListeningDSPParameters(
        highpassHz: 80,
        highpassPoles: 2,
        eqFrequencyHz: 2300,
        eqQ: 0.9,
        eqGainDB: 1.8,
        compressorThresholdDB: -18.0,
        compressorRatio: 1.5,
        compressorAttackMs: 12,
        compressorReleaseMs: 180,
        compressorMakeupDB: 1.0,
        compressorKnee: 2.828,
        limiterCeilingDB: -2.0,
        limiterAttackMs: 5,
        limiterReleaseMs: 80
    )
}

/// Generates validated FFmpeg `libavfilter` graphs and application-owned mpv audio filter policies.
public enum ListeningGraphBuilder {
    /// Constant application-owned mpv filter label so changes never remove unrelated filters.
    public static let mpvFilterLabel = "reprise-listening"

    /// FFmpeg filter name for the embedded Recurrent Neural Network speech denoiser (RNNoise).
    public static let neuralDenoiserFilterName = "arnndn"

    /// FFmpeg filter name for classical spectral FFT noise reduction (used in evaluation benchmarks).
    public static let spectralDenoiserFilterName = "afftdn"

    /// Default wet/dry blend for real-time Voice Isolation (`1.0` = full RNNoise neural suppression;
    /// mixing even 2% dry signal raises the noise floor by ~10 dB relative to RNNoise's -40 dB floor).
    public static let defaultNeuralMix: Double = 1.0

    /// FFmpeg filters required by enhanced listening modes (checked at capability probe time).
    public static let requiredFFmpegFilters: [String] = [
        "aformat",
        "highpass",
        "equalizer",
        "acompressor",
        "alimiter"
    ]

    /// URL to the bundled BSD-3-Clause RNNoise model (`reprise_rnnoise.rnnn`).
    public static var bundledRNNoiseModelURL: URL? {
        if let url = Bundle.module.url(forResource: "reprise_rnnoise", withExtension: "rnnn") {
            return url
        }
        return Bundle.main.url(forResource: "reprise_rnnoise", withExtension: "rnnn")
    }

    /// Filesystem path to the bundled RNNoise model if present on disk.
    public static var bundledRNNoiseModelPath: String? {
        guard let url = bundledRNNoiseModelURL,
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return url.path
    }

    public static func parameters(for profile: ListeningProfile) -> ListeningDSPParameters? {
        switch profile {
        case .original: return nil
        case .dialogue: return .dialogue
        case .night: return .night
        case .voiceIsolation: return .voiceIsolation
        }
    }

    /// Builds the validated FFmpeg `libavfilter` graph string for any enhanced listening profile,
    /// or returns `nil` for `Original` (bypass) or unavailable neural model.
    public static func ffmpegFilterGraph(
        for profile: ListeningProfile,
        rnnoiseModelPath: String? = bundledRNNoiseModelPath,
        neuralMix: Double = defaultNeuralMix,
        channelLayout: String = "stereo"
    ) -> String? {
        switch profile {
        case .original:
            return nil
        case .dialogue, .night:
            guard let params = parameters(for: profile), params.isValid else {
                return nil
            }
            return ffmpegFilterGraph(parameters: params, channelLayout: channelLayout)
        case .voiceIsolation:
            guard let params = parameters(for: profile), params.isValid,
                  let modelPath = rnnoiseModelPath, !modelPath.isEmpty else {
                return nil
            }
            return voiceIsolationFilterGraph(
                modelPath: modelPath,
                mix: neuralMix,
                shaping: params,
                channelLayout: channelLayout
            )
        }
    }

    /// Builds a real-time Voice Isolation graph: 48 kHz resample -> RNNoise (`arnndn`) -> Dialogue speech shaping.
    public static func voiceIsolationFilterGraph(
        modelPath: String,
        mix: Double = defaultNeuralMix,
        shaping: ListeningDSPParameters = .voiceIsolation,
        channelLayout: String = "stereo"
    ) -> String? {
        guard !modelPath.isEmpty, shaping.isValid else { return nil }
        let clampedMix = max(0.0, min(1.0, mix))
        let escapedPath = escapeFFmpegOptionValue(modelPath)
        let prefix = [
            "aresample=48000",
            "aformat=sample_fmts=fltp:channel_layouts=\(channelLayout)",
            "arnndn=m=\(escapedPath):mix=\(format3(clampedMix))"
        ]
        let stages = postFormatStages(for: shaping)
        return (prefix + stages).joined(separator: ",")
    }

    /// Builds a standalone RNNoise graph (48 kHz) used for pre-transcription speech cleanup and evaluation benchmarks.
    public static func standaloneRNNoiseGraph(
        modelPath: String,
        mix: Double = 1.0,
        channelLayout: String = "mono",
        includeHighpass: Bool = false
    ) -> String? {
        guard !modelPath.isEmpty else { return nil }
        let clampedMix = max(0.0, min(1.0, mix))
        let escapedPath = escapeFFmpegOptionValue(modelPath)
        var stages = [
            "aresample=48000",
            "aformat=sample_fmts=fltp:channel_layouts=\(channelLayout)",
            "arnndn=m=\(escapedPath):mix=\(format3(clampedMix))"
        ]
        if includeHighpass {
            stages.append("highpass=f=80:p=2")
        }
        return stages.joined(separator: ",")
    }

    /// Builds a classical FFT spectral denoising graph (`afftdn` with adaptive noise tracking `tn=1`)
    /// used to benchmark neural vs. classical spectral denoising fairly.
    public static func spectralDenoiseGraph(
        noiseReductionDB: Double = 16.0,
        noiseFloorDB: Double = -25.0,
        channelLayout: String = "mono"
    ) -> String {
        let nr = max(0.01, min(97.0, noiseReductionDB))
        let nf = max(-80.0, min(-20.0, noiseFloorDB))
        return [
            "aresample=48000",
            "aformat=sample_fmts=fltp:channel_layouts=\(channelLayout)",
            "afftdn=nr=\(compactNumber(nr)):nf=\(compactNumber(nf)):tn=1"
        ].joined(separator: ",")
    }

    public static func ffmpegFilterGraph(
        parameters params: ListeningDSPParameters,
        channelLayout: String = "stereo"
    ) -> String? {
        guard params.isValid else { return nil }
        let aformat = "aformat=sample_fmts=fltp:channel_layouts=\(channelLayout)"
        return ([aformat] + postFormatStages(for: params)).joined(separator: ",")
    }

    private static func postFormatStages(for params: ListeningDSPParameters) -> [String] {
        let highpass = "highpass=f=\(compactNumber(params.highpassHz)):p=\(params.highpassPoles)"
        let equalizer = "equalizer=f=\(compactNumber(params.eqFrequencyHz)):t=q:w=\(compactNumber(params.eqQ)):g=\(compactNumber(params.eqGainDB))"
        let acompressor = [
            "threshold=\(format5(params.compressorThresholdLinear))",
            "ratio=\(compactNumber(params.compressorRatio))",
            "attack=\(compactNumber(params.compressorAttackMs))",
            "release=\(compactNumber(params.compressorReleaseMs))",
            "makeup=\(format5(params.compressorMakeupLinear))",
            "knee=\(format3(params.compressorKnee))",
            "link=maximum",
            "detection=rms"
        ].joined(separator: ":")
        let alimiter = [
            "limit=\(format5(params.limiterCeilingLinear))",
            "attack=\(compactNumber(params.limiterAttackMs))",
            "release=\(compactNumber(params.limiterReleaseMs))",
            "level=0",
            "latency=1"
        ].joined(separator: ":")

        return [
            highpass,
            equalizer,
            "acompressor=\(acompressor)",
            "alimiter=\(alimiter)"
        ]
    }

    /// Escapes special FFmpeg `libavfilter` option separators in file paths cleanly.
    public static func escapeFFmpegOptionValue(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count + 8)
        for ch in raw {
            switch ch {
            case "\\", ":", "'", ",", ";", "[", "]":
                out.append("\\")
                out.append(ch)
            default:
                out.append(ch)
            }
        }
        return out
    }

    private static func format5(_ value: Double) -> String {
        String(format: "%.5f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func format3(_ value: Double) -> String {
        String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func compactNumber(_ value: Double) -> String {
        if value == value.rounded() {
            return String(Int(value))
        }
        return String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}

/// Structured audio policy handed from `Listening` to `MPVAdapter`.
/// Keeps mpv's command encoding separate from the FFmpeg graph string.
public struct MPVAudioPolicy: Sendable, Hashable {
    public let profile: ListeningProfile
    public let filterLabel: String
    /// Raw FFmpeg `libavfilter` graph string, or `nil` for bypass (`Original`).
    public let lavfiGraph: String?
    /// Whether `MPVAdapter` should perform a brief app-level volume dip/restore around the swap.
    public let useManualFade: Bool
    /// Duration of each half of the manual switch fade in milliseconds.
    public let fadeHalfDurationMs: Int

    public init(
        profile: ListeningProfile,
        filterLabel: String = ListeningGraphBuilder.mpvFilterLabel,
        lavfiGraph: String?,
        useManualFade: Bool,
        fadeHalfDurationMs: Int = 35
    ) {
        self.profile = profile
        self.filterLabel = filterLabel
        self.lavfiGraph = lavfiGraph
        self.useManualFade = useManualFade
        self.fadeHalfDurationMs = fadeHalfDurationMs
    }

    /// Builds a validated `MPVAudioPolicy` for the requested profile.
    /// Any invalid graph or missing neural model falls back safely to `Original` (bypass).
    public static func makePolicy(
        for profile: ListeningProfile,
        useManualFade: Bool,
        rnnoiseModelPath: String? = ListeningGraphBuilder.bundledRNNoiseModelPath
    ) -> MPVAudioPolicy {
        if profile == .original {
            return MPVAudioPolicy(profile: .original, lavfiGraph: nil, useManualFade: useManualFade)
        }
        guard let graph = ListeningGraphBuilder.ffmpegFilterGraph(
            for: profile,
            rnnoiseModelPath: rnnoiseModelPath
        ) else {
            return MPVAudioPolicy(profile: .original, lavfiGraph: nil, useManualFade: false)
        }
        return MPVAudioPolicy(profile: profile, lavfiGraph: graph, useManualFade: useManualFade)
    }

    /// Command arguments to remove only Reprise's application-owned filter label.
    public var mpvRemoveCommand: [String] {
        ["af", "remove", "@\(filterLabel)"]
    }

    /// Command arguments to install Reprise's filter graph as a labeled `lavfi` entry,
    /// keeping mpv command argument separation cleanly distinct from FFmpeg graph syntax.
    public var mpvAddCommand: [String]? {
        guard let lavfiGraph else { return nil }
        return ["af", "add", "@\(filterLabel):lavfi=[\(lavfiGraph)]"]
    }
}

/// Structured GPU video enhancement policy applied directly via `libmpv`'s OpenGL shader pipeline.
/// Runs on the Apple Silicon GPU with near-zero CPU overhead and instant real-time preset switching.
public struct MPVVideoPolicy: Sendable, Hashable {
    public let preset: VideoPreset
    public let debandEnabled: Bool
    public let debandIterations: Int
    public let debandThreshold: Double
    public let debandRange: Double
    public let debandGrain: Double
    public let sharpen: Double
    public let contrast: Double
    public let saturation: Double
    public let lumaScaler: String
    public let chromaScaler: String
    public let sigmoidUpscaling: Bool

    public static func makePolicy(for preset: VideoPreset) -> MPVVideoPolicy {
        switch preset {
        case .original:
            return MPVVideoPolicy(
                preset: .original,
                debandEnabled: false,
                debandIterations: 1,
                debandThreshold: 48,
                debandRange: 16,
                debandGrain: 0,
                sharpen: 0.0,
                contrast: 0.0,
                saturation: 0.0,
                lumaScaler: "lanczos",
                chromaScaler: "bilinear",
                sigmoidUpscaling: false
            )
        case .crisp:
            return MPVVideoPolicy(
                preset: .crisp,
                debandEnabled: true,
                debandIterations: 1,
                debandThreshold: 35,
                debandRange: 16,
                debandGrain: 16,
                sharpen: 0.35,
                contrast: 0.0,
                saturation: 0.0,
                lumaScaler: "ewa_lanczossharp",
                chromaScaler: "spline36",
                sigmoidUpscaling: true
            )
        case .cinema:
            return MPVVideoPolicy(
                preset: .cinema,
                debandEnabled: true,
                debandIterations: 2,
                debandThreshold: 48,
                debandRange: 16,
                debandGrain: 24,
                sharpen: 0.15,
                contrast: 4.0,
                saturation: 5.0,
                lumaScaler: "ewa_lanczossharp",
                chromaScaler: "spline36",
                sigmoidUpscaling: true
            )
        }
    }
}
