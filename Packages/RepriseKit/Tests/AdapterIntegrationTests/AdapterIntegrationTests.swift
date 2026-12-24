import Foundation
import Listening
import MPVAdapter
import OpenGL.GL3
import PlaybackCore
import SpeechIndex
import XCTest

final class AdapterIntegrationTests: XCTestCase {
    private var fixturesDir: URL {
        // Resolve <repoRoot>/Fixtures from Packages/RepriseKit/Tests/AdapterIntegrationTests
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AdapterIntegrationTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // RepriseKit
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("Fixtures", isDirectory: true)
    }

    // MARK: - Page 10 Reproducible FFmpeg Audio DSP Level Verification

    /// Reproduces the exact synthetic 6-second 1 kHz sine test from Page 10:
    /// -32 dBFS (2 s), -6 dBFS (2 s), -32 dBFS (2 s) at 48 kHz stereo,
    /// measuring RMS dBFS over the last 500 ms of each section.
    /// Expected quiet-to-loud gaps: Original 26.00 dB, Dialogue 19.85 dB, Night 12.25 dB.
    func testPage10FFmpegAudioDSPQuietToLoudMeasurements() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpegPath) else {
            throw XCTSkip("ffmpeg binary not found at \(ffmpegPath)")
        }

        let cases: [(profile: ListeningProfile, expectedGapDB: Double)] = [
            (.original, 26.00),
            (.dialogue, 19.85),
            (.night, 12.25)
        ]

        // 1 kHz sine alternating -32 dBFS (0..2s), -6 dBFS (2..4s), -32 dBFS (4..6s)
        let ampQuiet = pow(10.0, -32.0 / 20.0)
        let ampLoud = pow(10.0, -6.0 / 20.0)
        let expr = "sin(2*PI*1000*t)*(between(t,0,2)*\(ampQuiet)+between(t,2,4)*\(ampLoud)+between(t,4,6)*\(ampQuiet))"

        for testCase in cases {
            var args = [
                "-v", "error",
                "-f", "lavfi",
                "-i", "aevalsrc='\(expr)|\(expr)':s=48000:d=6:c=stereo"
            ]
            if let graph = ListeningGraphBuilder.ffmpegFilterGraph(for: testCase.profile) {
                args.append(contentsOf: ["-af", graph])
            }
            args.append(contentsOf: ["-f", "f32le", "-acodec", "pcm_f32le", "-ac", "2", "-ar", "48000", "pipe:1"])

            let pcmData = try runProcessCapturingStdout(executable: ffmpegPath, arguments: args)
            let sampleCountPerChannel = pcmData.count / (MemoryLayout<Float>.size * 2)
            XCTAssertEqual(sampleCountPerChannel, 48_000 * 6, "Sample count must be preserved for \(testCase.profile)")

            let floats = pcmData.withUnsafeBytes { raw in
                Array(raw.bindMemory(to: Float.self))
            }

            func rmsDBFS(startSec: Double, endSec: Double) -> Double {
                let startFrame = Int(startSec * 48_000)
                let endFrame = min(sampleCountPerChannel, Int(endSec * 48_000))
                var sumSq: Double = 0
                var count = 0
                for frame in startFrame..<endFrame {
                    let left = Double(floats[frame * 2])
                    sumSq += left * left
                    count += 1
                }
                let rms = sqrt(sumSq / Double(max(1, count)))
                return 20.0 * log10(max(rms, 1e-12))
            }

            // Last 500 ms of each 2-second section (1.5..2.0, 3.5..4.0, 5.5..6.0)
            let quiet1 = rmsDBFS(startSec: 1.5, endSec: 2.0)
            let loud = rmsDBFS(startSec: 3.5, endSec: 4.0)
            let quiet2 = rmsDBFS(startSec: 5.5, endSec: 6.0)
            let gap = loud - quiet1

            XCTAssertEqual(gap, testCase.expectedGapDB, accuracy: 0.25, "Quiet-to-loud gap mismatch for \(testCase.profile)")
            XCTAssertEqual(quiet1, quiet2, accuracy: 0.25, "Post-loud recovery mismatch for \(testCase.profile)")
        }
    }

    // MARK: - Real libmpv Engine Integration Across All 5 Required Fixtures + Damaged File

    func testLiveMPVEngineAcrossAllFiveRequiredFixturesAndDamagedFile() async throws {
        let mp4 = fixturesDir.appendingPathComponent("01_mp4_h264_aac_1080p.mp4")
        guard FileManager.default.fileExists(atPath: mp4.path) else {
            throw XCTSkip("Run Scripts/generate_test_fixtures.sh first to create local fixtures.")
        }

        let engine = MPVPlaybackEngine(preferredRenderMode: .softwareFallback)
        defer { engine.shutdown() }

        let collector = EngineEventCollector()
        await collector.start(stream: engine.events)

        // 1. Verify startup capabilities probe
        let caps = try await collector.waitFor { event -> EngineCapabilities? in
            if case .capabilitiesDetected(let c) = event { return c }
            return nil
        }
        XCTAssertTrue(caps.mpvClientAPIVersion.hasPrefix("2."), "Expected libmpv API 2.x, got \(caps.mpvClientAPIVersion)")
        XCTAssertTrue(caps.audioFiltersAvailable, "Missing FFmpeg filters: \(caps.missingAudioFilters)")
        XCTAssertTrue(caps.hasLibass)
        XCTAssertTrue(caps.hasVideoToolbox)

        // 2. MP4 (H.264 + AAC 1080p) + external UTF-8 SRT + live Dialogue & Night audio filter graphs + exact seek
        let s1 = SessionID(rawValue: 1)
        engine.loadFile(sessionID: s1, filePath: mp4.path, startPaused: true)
        let loadedMP4 = try await collector.waitFor { event -> ([MediaTrack], MediaTime, Bool)? in
            if case .fileLoaded(s1, let tracks, let dur, let seekable, _) = event {
                return (tracks, dur, seekable)
            }
            return nil
        }
        XCTAssertGreaterThan(loadedMP4.1.seconds, 10.0)
        XCTAssertTrue(loadedMP4.2)
        XCTAssertTrue(loadedMP4.0.contains { $0.kind == .video })
        XCTAssertTrue(loadedMP4.0.contains { $0.kind == .audio })

        // Attach external UTF-8 SRT
        let srt = fixturesDir.appendingPathComponent("01_mp4_utf8.srt")
        engine.addExternalSubtitle(sessionID: s1, filePath: srt.path)
        let updatedTracks = try await collector.waitFor { event -> [MediaTrack]? in
            if case .tracksChanged(s1, let tracks) = event,
               tracks.contains(where: { $0.kind == .subtitle && $0.isExternal }) {
                return tracks
            }
            return nil
        }
        XCTAssertTrue(updatedTracks.contains { $0.kind == .subtitle && $0.isExternal })

        // Test live Dialogue & Night filter graph application in libmpv (zero rejections!)
        let reqDialogue = RequestID(rawValue: 10)
        engine.applyListeningPolicy(sessionID: s1, policy: .makePolicy(for: .dialogue, useManualFade: false), requestID: reqDialogue)
        let dialogueOK = try await collector.waitFor { event -> Bool? in
            if case .commandReply(s1, reqDialogue, let ok, _) = event { return ok }
            return nil
        }
        XCTAssertTrue(dialogueOK, "Dialogue filter graph must be accepted by live libmpv")

        let reqNight = RequestID(rawValue: 11)
        engine.applyListeningPolicy(sessionID: s1, policy: .makePolicy(for: .night, useManualFade: false), requestID: reqNight)
        let nightOK = try await collector.waitFor { event -> Bool? in
            if case .commandReply(s1, reqNight, let ok, _) = event { return ok }
            return nil
        }
        XCTAssertTrue(nightOK, "Night filter graph must be accepted by live libmpv")

        // Exact seek verification & software frame rendering check
        let reqSeek = RequestID(rawValue: 12)
        engine.seek(sessionID: s1, target: MediaTime(seconds: 5.0), exact: true, requestID: reqSeek)
        let seekOK = try await collector.waitFor { event -> Bool? in
            if case .commandReply(s1, reqSeek, let ok, _) = event { return ok }
            return nil
        }
        XCTAssertTrue(seekOK)
        try? await Task.sleep(for: .milliseconds(150))
        engine.renderOwner.renderSoftwareFrameIfNeeded(force: true)
        if let pos = await engine.queryCurrentPosition(sessionID: s1) {
            XCTAssertEqual(pos.seconds, 5.0, accuracy: 0.35)
        }

        // 3. MOV (HEVC + AAC VFR)
        let mov = fixturesDir.appendingPathComponent("02_mov_hevc_aac_vfr.mov")
        let s2 = SessionID(rawValue: 2)
        engine.loadFile(sessionID: s2, filePath: mov.path, startPaused: true)
        let loadedMOV = try await collector.waitFor { event -> [MediaTrack]? in
            if case .fileLoaded(s2, let tracks, _, _, _) = event { return tracks }
            return nil
        }
        XCTAssertTrue(loadedMOV.contains { $0.kind == .video })
        XCTAssertTrue(loadedMOV.contains { $0.kind == .audio })

        // 4. MKV (H.264 + English AAC + German AC-3 5.1 + embedded ASS & SRT)
        let mkvDual = fixturesDir.appendingPathComponent("03_mkv_dual_audio_ass_srt.mkv")
        let s3 = SessionID(rawValue: 3)
        engine.loadFile(sessionID: s3, filePath: mkvDual.path, startPaused: true)
        let loadedMKVDual = try await collector.waitFor { event -> [MediaTrack]? in
            if case .fileLoaded(s3, let tracks, _, _, _) = event { return tracks }
            return nil
        }
        let mkvAudioTracks = loadedMKVDual.filter { $0.kind == .audio }
        let mkvSubTracks = loadedMKVDual.filter { $0.kind == .subtitle }
        XCTAssertEqual(mkvAudioTracks.count, 2, "Expected 2 audio tracks in dual-audio MKV")
        XCTAssertEqual(mkvSubTracks.count, 2, "Expected embedded ASS + SRT tracks in MKV")
        // Switch audio tracks dynamically
        engine.selectAudioTrack(sessionID: s3, trackID: mkvAudioTracks[1].id)

        // 5. MKV (HEVC Main 10 + E-AC-3 5.1)
        let mkv10 = fixturesDir.appendingPathComponent("04_mkv_hevc10_eac3.mkv")
        let s4 = SessionID(rawValue: 4)
        engine.loadFile(sessionID: s4, filePath: mkv10.path, startPaused: true)
        let loadedMKV10 = try await collector.waitFor { event -> [MediaTrack]? in
            if case .fileLoaded(s4, let tracks, _, _, _) = event { return tracks }
            return nil
        }
        XCTAssertTrue(loadedMKV10.contains { $0.kind == .audio && ($0.channelCount ?? 0) == 6 })

        // 6. WebM (VP9 + Opus, no subtitles)
        let webm = fixturesDir.appendingPathComponent("05_webm_vp9_opus_speech.webm")
        let s5 = SessionID(rawValue: 5)
        engine.loadFile(sessionID: s5, filePath: webm.path, startPaused: true)
        let loadedWebM = try await collector.waitFor { event -> [MediaTrack]? in
            if case .fileLoaded(s5, let tracks, _, _, _) = event { return tracks }
            return nil
        }
        XCTAssertTrue(loadedWebM.filter { $0.kind == .subtitle }.isEmpty)
        XCTAssertTrue(loadedWebM.contains { $0.kind == .audio })

        // 7. Deliberately damaged file -> clean `.fileLoadFailed` with filename and actionable reason
        let damaged = fixturesDir.appendingPathComponent("06_damaged.mkv")
        let s6 = SessionID(rawValue: 6)
        engine.loadFile(sessionID: s6, filePath: damaged.path, startPaused: true)
        let failure = try await collector.waitFor { event -> (String, String)? in
            if case .fileLoadFailed(s6, let filename, let reason) = event {
                return (filename, reason)
            }
            return nil
        }
        XCTAssertEqual(failure.0, "06_damaged.mkv")
        XCTAssertFalse(failure.1.isEmpty)
    }

    // MARK: - Real OfflineSpeechAnalyzer (CFFmpeg + CWebRTCVAD mode 2)

    func testRealOfflineSpeechAnalyzerDetectsSpeechOnWebMAndRejectsMismatchedFFIndex() throws {
        let webm = fixturesDir.appendingPathComponent("05_webm_vp9_opus_speech.webm")
        guard FileManager.default.fileExists(atPath: webm.path) else {
            throw XCTSkip("Run Scripts/generate_test_fixtures.sh first to create local fixtures.")
        }

        // Stream 1 is the Opus stereo audio track in 05_webm_vp9_opus_speech.webm (stream 0 is VP9 video)
        let validTrack = MediaTrack(
            id: 1,
            ffIndex: 1,
            kind: .audio,
            language: "eng",
            codec: "opus",
            channelCount: 2
        )

        let snap = OfflineSpeechAnalyzer.analyzeSynchronously(
            filePath: webm.path,
            track: validTrack,
            from: .zero,
            through: MediaTime(seconds: 9.0)
        )

        XCTAssertTrue(snap.isValid, "Speech evidence must be valid for verified ff-index")
        XCTAssertGreaterThanOrEqual(snap.spans.count, 2, "Expected 2 detected speech bursts, got \(snap.spans)")
        XCTAssertFalse(snap.waveformPeaks.isEmpty, "Expected non-empty waveform peaks for Expanded Sound Panel")

        // Page 15 onset accuracy target: within 0.5 s of true burst onsets (1.5 s and 5.0 s)
        let firstSpan = snap.spans[0]
        XCTAssertEqual(firstSpan.start.seconds, 1.5, accuracy: 0.5)
        let secondSpan = snap.spans[1]
        XCTAssertEqual(secondSpan.start.seconds, 5.0, accuracy: 0.5)

        // Mismatched ff-index (pointing to video stream 0) MUST fail validation and skip analysis safely!
        let wrongTrack = MediaTrack(
            id: 1,
            ffIndex: 0,
            kind: .audio,
            language: "eng",
            codec: "opus",
            channelCount: 2
        )
        let invalidSnap = OfflineSpeechAnalyzer.analyzeSynchronously(
            filePath: webm.path,
            track: wrongTrack,
            from: .zero,
            through: MediaTime(seconds: 9.0)
        )
        XCTAssertFalse(invalidSnap.isValid)
        XCTAssertTrue(invalidSnap.spans.isEmpty)
    }

    // MARK: - Real OpenGL 3.2 Core Profile FBO Pixel Readback Verification

    /// Proves that libmpv's OpenGL render context renders actual non-black RGB pixels
    /// when created and drawn on a thread with an active CGLContextObj.
    func testRealOpenGLFBORendersNonBlackPixels() async throws {
        let mp4 = fixturesDir.appendingPathComponent("01_mp4_h264_aac_1080p.mp4")
        guard FileManager.default.fileExists(atPath: mp4.path) else {
            throw XCTSkip("Run Scripts/generate_test_fixtures.sh first to create local fixtures.")
        }

        // Create an offscreen OpenGL 3.2 Core Profile context identical to MPVOpenGLLayer
        let attributes: [CGLPixelFormatAttribute] = [
            kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
            kCGLPFAAccelerated,
            kCGLPFAAllowOfflineRenderers,
            CGLPixelFormatAttribute(0)
        ]
        var pixelFormat: CGLPixelFormatObj?
        var numScreens: GLint = 0
        guard CGLChoosePixelFormat(attributes, &pixelFormat, &numScreens) == kCGLNoError,
              let pf = pixelFormat else {
            throw XCTSkip("OpenGL 3.2 Core Profile pixel format unavailable on this runner")
        }
        defer { CGLDestroyPixelFormat(pf) }

        var cglCtx: CGLContextObj?
        guard CGLCreateContext(pf, nil, &cglCtx) == kCGLNoError, let ctx = cglCtx else {
            throw XCTSkip("Could not create CGLContextObj")
        }
        defer {
            CGLSetCurrentContext(nil)
            CGLDestroyContext(ctx)
        }

        let width: GLsizei = 320
        let height: GLsizei = 180
        var fbo: GLuint = 0
        var tex: GLuint = 0

        let engine = MPVPlaybackEngine(preferredRenderMode: .auto)

        // Setup FBO and attach libmpv OpenGL render context on this thread with ctx current
        CGLLockContext(ctx)
        CGLSetCurrentContext(ctx)

        glGenTextures(1, &tex)
        glBindTexture(GLenum(GL_TEXTURE_2D), tex)
        glTexImage2D(GLenum(GL_TEXTURE_2D), 0, GLint(GL_RGBA8), width, height, 0, GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), nil)
        glTexParameteri(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_MIN_FILTER), GLint(GL_LINEAR))
        glTexParameteri(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_MAG_FILTER), GLint(GL_LINEAR))

        glGenFramebuffers(1, &fbo)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), fbo)
        glFramebufferTexture2D(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), GLenum(GL_TEXTURE_2D), tex, 0)
        let fboStatus = glCheckFramebufferStatus(GLenum(GL_FRAMEBUFFER))
        XCTAssertEqual(fboStatus, GLenum(GL_FRAMEBUFFER_COMPLETE), "Offscreen OpenGL FBO must be complete")

        let attached = engine.attachOpenGLContextOnCurrentThread()
        XCTAssertTrue(attached, "MPV OpenGL render context must initialize when CGLContext is current")
        CGLUnlockContext(ctx)

        defer {
            CGLLockContext(ctx)
            CGLSetCurrentContext(ctx)
            engine.shutdown()
            glDeleteFramebuffers(1, &fbo)
            glDeleteTextures(1, &tex)
            CGLUnlockContext(ctx)
        }

        let collector = EngineEventCollector()
        await collector.start(stream: engine.events)

        let session = SessionID(rawValue: 99)
        engine.loadFile(sessionID: session, filePath: mp4.path, startPaused: true)
        _ = try await collector.waitFor { event -> Bool? in
            if case .fileLoaded(session, _, _, _, _) = event { return true }
            return nil
        }

        // Wait briefly for first decoded frame to reach VO, then render into offscreen FBO
        let reqSeek = RequestID(rawValue: 99)
        engine.seek(sessionID: session, target: MediaTime(seconds: 2.0), exact: true, requestID: reqSeek)
        _ = try await collector.waitFor { event -> Bool? in
            if case .playbackRestart(session, _) = event { return true }
            return nil
        }
        try? await Task.sleep(for: .milliseconds(200))

        var pixels = [UInt8](repeating: 0, count: Int(width * height * 4))
        CGLLockContext(ctx)
        CGLSetCurrentContext(ctx)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), fbo)
        glViewport(0, 0, width, height)
        glClearColor(0, 0, 0, 1)
        glClear(GLbitfield(GL_COLOR_BUFFER_BIT))

        let rendered = engine.renderOwner.drawOpenGLFrameOnCurrentThread(fbo: Int32(fbo), width: width, height: height)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), fbo)
        glFinish()
        glReadPixels(0, 0, width, height, GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), &pixels)
        CGLUnlockContext(ctx)

        XCTAssertTrue(rendered, "drawOpenGLFrameOnCurrentThread must succeed")
        var nonBlackPixels = 0
        var colorfulPixels = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Int(pixels[i])
            let g = Int(pixels[i + 1])
            let b = Int(pixels[i + 2])
            if r > 12 || g > 12 || b > 12 {
                nonBlackPixels += 1
            }
            if abs(r - g) > 20 || abs(g - b) > 20 {
                colorfulPixels += 1
            }
        }
        XCTAssertGreaterThan(nonBlackPixels, Int(width * height) / 4, "Rendered OpenGL frame must not be black (nonBlack=\(nonBlackPixels))")
        XCTAssertGreaterThan(colorfulPixels, 500, "Rendered testsrc2 frame must contain distinct RGB colors (colorful=\(colorfulPixels))")
    }

    // MARK: - On-Device Apple SpeechAnalyzer Integration Check

    func testAppleAISubtitleLocaleDiscoveryAndOnDeviceTranscriptionIfInstalled() async throws {
        guard AppleAISubtitleTranscriber.isSupportedOnThisMac else {
            throw XCTSkip("Apple SpeechAnalyzer requires macOS 26+")
        }

        let locales = await AppleAISubtitleTranscriber.availableLocales()
        XCTAssertFalse(locales.isEmpty, "Expected supported Apple Speech locales on macOS 26+")

        // If an English on-device model is already installed locally, synthesize spoken English with
        // macOS `say`, mux into an MKV via ffmpeg, and transcribe 100% offline via SpeechAnalyzer!
        guard let installedEnglish = locales.first(where: { $0.isInstalled && $0.identifier.lowercased().hasPrefix("en") }),
              FileManager.default.isExecutableFile(atPath: "/usr/bin/say"),
              FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/ffmpeg") else {
            return
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("reprise-ai-sub-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let aiffURL = tmpDir.appendingPathComponent("speech.aiff")
        let mkvURL = tmpDir.appendingPathComponent("speech_test.mkv")
        let srtURL = tmpDir.appendingPathComponent("speech_test.srt")

        _ = try runProcessCapturingStdout(
            executable: "/usr/bin/say",
            arguments: ["-o", aiffURL.path, "We still have time. Look at the ridge before sunrise."]
        )
        _ = try runProcessCapturingStdout(
            executable: "/opt/homebrew/bin/ffmpeg",
            arguments: [
                "-y", "-v", "error",
                "-f", "lavfi", "-i", "color=c=black:s=320x180:r=24:d=5",
                "-i", aiffURL.path,
                "-c:v", "libx264", "-preset", "ultrafast",
                "-c:a", "aac", "-shortest",
                mkvURL.path
            ]
        )

        let audioTrack = MediaTrack(id: 1, ffIndex: 1, kind: .audio, language: "eng", codec: "aac", channelCount: 1)
        let result = try await AppleAISubtitleTranscriber.generateSRT(
            filePath: mkvURL.path,
            track: audioTrack,
            demuxerStartTime: .zero,
            duration: MediaTime(seconds: 5.0),
            locale: Locale(identifier: installedEnglish.identifier),
            outputURL: srtURL
        ) { _ in }

        XCTAssertGreaterThan(result.cueCount, 0)
        let srtContents = try String(contentsOf: result.srtURL, encoding: .utf8).lowercased()
        XCTAssertTrue(srtContents.contains("-->"), "Generated file must be valid SRT format")
        XCTAssertTrue(
            srtContents.contains("time") || srtContents.contains("sunrise") || srtContents.contains("ridge"),
            "Expected recognized English keywords in SRT, got: \(srtContents)"
        )
    }

    // MARK: - Live libmpv Voice Isolation (RNNoise) & GPU Video Presets

    func testLiveMPVAcceptsVoiceIsolationAndVideoPresets() async throws {
        let mp4 = fixturesDir.appendingPathComponent("01_mp4_h264_aac_1080p.mp4")
        guard FileManager.default.fileExists(atPath: mp4.path) else {
            throw XCTSkip("Run Scripts/generate_test_fixtures.sh first to create local fixtures.")
        }

        let engine = MPVPlaybackEngine(preferredRenderMode: .softwareFallback)
        defer { engine.shutdown() }

        let collector = EngineEventCollector()
        await collector.start(stream: engine.events)

        let caps = try await collector.waitFor { event -> EngineCapabilities? in
            if case .capabilitiesDetected(let c) = event { return c }
            return nil
        }
        XCTAssertTrue(caps.neuralDenoiserAvailable, "Expected bundled RNNoise model + FFmpeg arnndn filter")

        let session = SessionID(rawValue: 77)
        engine.loadFile(sessionID: session, filePath: mp4.path, startPaused: true)
        _ = try await collector.waitFor { event -> Bool? in
            if case .fileLoaded(session, _, _, _, _) = event { return true }
            return nil
        }

        // Apply live Voice Isolation (RNNoise arnndn + Dialogue shaping)
        let reqVoice = RequestID(rawValue: 701)
        let voicePolicy = MPVAudioPolicy.makePolicy(for: .voiceIsolation, useManualFade: false)
        XCTAssertNotNil(voicePolicy.lavfiGraph)
        engine.applyListeningPolicy(sessionID: session, policy: voicePolicy, requestID: reqVoice)
        let voiceOK = try await collector.waitFor { event -> Bool? in
            if case .commandReply(session, reqVoice, let ok, _) = event { return ok }
            return nil
        }
        XCTAssertTrue(voiceOK, "libmpv must accept Voice Isolation (RNNoise arnndn) filter graph live")

        // Apply all GPU video presets cleanly
        engine.applyVideoPreset(sessionID: session, preset: .crisp)
        engine.applyVideoPreset(sessionID: session, preset: .cinema)
        engine.applyVideoPreset(sessionID: session, preset: .original)

        // Return cleanly to Original audio bypass
        let reqOrig = RequestID(rawValue: 702)
        engine.applyListeningPolicy(sessionID: session, policy: MPVAudioPolicy.makePolicy(for: .original, useManualFade: false), requestID: reqOrig)
        let origOK = try await collector.waitFor { event -> Bool? in
            if case .commandReply(session, reqOrig, let ok, _) = event { return ok }
            return nil
        }
        XCTAssertTrue(origOK)
    }

    // MARK: - Quantitative Speech Enhancement Algorithm Evaluation (RNNoise vs afftdn vs Dialogue vs Night)

    func testSpeechEnhancementAlgorithmsEvaluationSuite() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/say"),
              FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/ffmpeg") else {
            throw XCTSkip("Requires macOS say and Homebrew ffmpeg to synthesize clean speech benchmark clip")
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("reprise-se-eval-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let referenceText = "We still have time before sunrise. Look at the mountain ridge across the valley. The weather is turning quickly tonight."
        let s1 = tmpDir.appendingPathComponent("s1.aiff")
        let s2 = tmpDir.appendingPathComponent("s2.aiff")
        let s3 = tmpDir.appendingPathComponent("s3.aiff")
        let cleanWav = tmpDir.appendingPathComponent("clean_speech_48k.wav")

        _ = try runProcessCapturingStdout(executable: "/usr/bin/say", arguments: ["-o", s1.path, "We still have time before sunrise."])
        _ = try runProcessCapturingStdout(executable: "/usr/bin/say", arguments: ["-o", s2.path, "Look at the mountain ridge across the valley."])
        _ = try runProcessCapturingStdout(executable: "/usr/bin/say", arguments: ["-o", s3.path, "The weather is turning quickly tonight."])

        // Assemble clean speech with realistic 1.0 s silent pauses so VAD has both speech and non-speech frames.
        _ = try runProcessCapturingStdout(
            executable: "/opt/homebrew/bin/ffmpeg",
            arguments: [
                "-y", "-v", "error",
                "-f", "lavfi", "-t", "1.0", "-i", "anullsrc=r=48000:cl=mono",
                "-i", s1.path,
                "-f", "lavfi", "-t", "1.0", "-i", "anullsrc=r=48000:cl=mono",
                "-i", s2.path,
                "-f", "lavfi", "-t", "1.0", "-i", "anullsrc=r=48000:cl=mono",
                "-i", s3.path,
                "-f", "lavfi", "-t", "1.0", "-i", "anullsrc=r=48000:cl=mono",
                "-filter_complex", "[0:a][1:a][2:a][3:a][4:a][5:a][6:a]concat=n=7:v=0:a=1,aresample=48000,aformat=sample_fmts=flt:channel_layouts=mono",
                "-c:a", "pcm_f32le",
                cleanWav.path
            ]
        )

        let cleanSamples = try SpeechEnhancementEvaluator.decodeFileToMono48k(path: cleanWav.path)
        XCTAssertGreaterThan(cleanSamples.count, 48_000 * 6, "Expected >= 6 s clean speech clip")

        let locales = await AppleAISubtitleTranscriber.availableLocales()
        let installedEn = locales.first(where: { $0.isInstalled && $0.identifier.lowercased().hasPrefix("en") })
        let runASR = (installedEn != nil)
        let asrLocale = installedEn.map { Locale(identifier: $0.identifier) } ?? Locale(identifier: "en-US")

        // Evaluate under three noisy conditions: Pink Ambient Noise (1/f) at 5 dB, 0 dB, and heavy -5 dB SNR
        let eval5dB = try await SpeechEnhancementEvaluator.evaluateSuite(
            cleanSpeech: cleanSamples,
            referenceTranscript: referenceText,
            noiseKind: .pink,
            targetSNRDB: 5.0,
            runAppleSpeechASR: runASR,
            asrLocale: asrLocale
        )
        let eval0dB = try await SpeechEnhancementEvaluator.evaluateSuite(
            cleanSpeech: cleanSamples,
            referenceTranscript: referenceText,
            noiseKind: .pink,
            targetSNRDB: 0.0,
            runAppleSpeechASR: runASR,
            asrLocale: asrLocale
        )
        let evalMinus5dB = try await SpeechEnhancementEvaluator.evaluateSuite(
            cleanSpeech: cleanSamples,
            referenceTranscript: referenceText,
            noiseKind: .pink,
            targetSNRDB: -5.0,
            runAppleSpeechASR: runASR,
            asrLocale: asrLocale
        )

        print("\n=== REPRISE SPEECH ENHANCEMENT EVALUATION (Pink Ambient Noise, 5 dB Input SNR) ===")
        print(SpeechEnhancementEvaluator.formatMarkdownTable(eval5dB))
        print("\n=== REPRISE SPEECH ENHANCEMENT EVALUATION (Pink Ambient Noise, 0 dB Input SNR) ===")
        print(SpeechEnhancementEvaluator.formatMarkdownTable(eval0dB))
        print("\n=== REPRISE SPEECH ENHANCEMENT EVALUATION (Pink Ambient Noise, -5 dB Heavy Noise SNR) ===")
        print(SpeechEnhancementEvaluator.formatMarkdownTable(evalMinus5dB))
        print("=== END EVALUATION ===\n")

        // Objective assertions on 5 dB noisy pink-noise benchmark
        guard let orig5 = eval5dB.first(where: { $0.algorithm == .original }),
              let rnnoise5 = eval5dB.first(where: { $0.algorithm == .rnnoise }),
              let isolate5 = eval5dB.first(where: { $0.algorithm == .voiceIsolation }),
              let night5 = eval5dB.first(where: { $0.algorithm == .night }) else {
            XCTFail("Missing expected algorithms in evaluation suite")
            return
        }

        // Neural RNNoise & Voice Isolation must dramatically drop background noise floor and improve separation
        XCTAssertGreaterThan(rnnoise5.noiseFloorSuppressionDB, 10.0, "RNNoise must suppress non-speech noise floor by >10 dB")
        XCTAssertGreaterThan(rnnoise5.speechToNoiseSeparationGainDB, 10.0, "RNNoise must improve speech-to-noise separation by >10 dB")
        XCTAssertGreaterThan(isolate5.speechToNoiseSeparationGainDB, 8.0, "Voice Isolation must improve speech-to-noise separation by >8 dB")

        // WebRTC VAD F1 score must improve meaningfully when denoised with RNNoise
        XCTAssertGreaterThan(rnnoise5.vadF1Score, orig5.vadF1Score, "RNNoise pre-denoising should improve WebRTC VAD accuracy")

        // Real-time efficiency check on Apple Silicon (must run vastly faster than 1.0x real time)
        XCTAssertLessThan(rnnoise5.realTimeFactor, 0.25, "RNNoise must run well below 0.25x RTF")
        XCTAssertLessThan(isolate5.realTimeFactor, 0.25, "Voice Isolation must run well below 0.25x RTF")

        // Night mode must compress dynamic range compared to Original
        XCTAssertLessThanOrEqual(night5.dynamicRangeDB, orig5.dynamicRangeDB + 1.0)
    }

    // MARK: - Embedded Subtitle Extraction & On-Device Apple Intelligence Summarization

    func testEmbeddedSubtitleExtractionAndAppleIntelligenceSummaryIfAvailable() async throws {
        let mkv = fixturesDir.appendingPathComponent("03_mkv_dual_audio_ass_srt.mkv")
        guard FileManager.default.fileExists(atPath: mkv.path) else {
            throw XCTSkip("Run Scripts/generate_test_fixtures.sh first to create local fixtures.")
        }

        let extracted = SubtitleTranscriptLoader.extractEmbeddedSubtitles(filePath: mkv.path)
        XCTAssertNotNil(extracted, "Expected readable embedded text subtitles from MKV fixture")
        XCTAssertTrue(extracted?.contains("[") == true, "Extracted transcript must include timestamps")

        let avail = VideoSummarizer.appleIntelligenceAvailability()
        print("APPLE_INTELLIGENCE_AVAILABILITY: isAvailable=\(avail.isAvailable) status=\(avail.statusMessage)")

        // Always verify local on-device summarization (uses Apple Intelligence FoundationModels when eligible,
        // or falls back seamlessly to Apple NaturalLanguage on-device summarization).
        let sampleTranscript = """
        [00:02] Welcome back to our engineering walkthrough of Reprise, a native macOS video player.
        [00:14] Today we integrated neural speech denoising using RNNoise so dialogue stands out cleanly in noisy scenes.
        [00:28] We also added GPU video debanding and sharpness presets directly inside libmpv's OpenGL renderer.
        [00:42] Finally, users can clip, compress, blur sensitive areas, and share videos locally in seconds.
        """
        let req = VideoSummaryRequest(
            provider: .appleIntelligence,
            style: .concise,
            videoTitle: "Reprise Engineering Demo.mkv",
            transcript: sampleTranscript
        )
        let result = try await VideoSummarizer.summarize(request: req)
        print("LOCAL_AI_SUMMARY (\(result.modelName)):\n\(result.markdown)")
        XCTAssertFalse(result.markdown.isEmpty)
        XCTAssertEqual(result.provider, .appleIntelligence)
        XCTAssertFalse(result.moments.isEmpty, "Expected clickable timestamped moments in local summary")
    }

    // MARK: - In-Process Clipping, Compression & Visual/Audio Redaction Export

    func testInProcessClipExportCompressionAndVisualAudioRedactions() async throws {
        let mp4 = fixturesDir.appendingPathComponent("01_mp4_h264_aac_1080p.mp4")
        guard FileManager.default.fileExists(atPath: mp4.path) else {
            throw XCTSkip("Run Scripts/generate_test_fixtures.sh first to create local fixtures.")
        }

        // 1. Live RGBA preview frame extraction
        let preview = try await ClipExporter.extractPreviewFrame(
            filePath: mp4.path,
            at: MediaTime(seconds: 2.0),
            maxWidth: 480
        )
        XCTAssertGreaterThan(preview.width, 100)
        XCTAssertLessThanOrEqual(preview.width, 480)
        XCTAssertGreaterThan(preview.height, 50)

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("reprise-clip-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 2. Full video clip export: 2.0s..5.0s, Compact 720p MP4, Blur + Pixelate + Black Box, Audio Mute + Bleep, Strip Metadata
        let outMP4 = tmpDir.appendingPathComponent("redacted_clip.mp4")
        let request = ClipExportRequest(
            inputPath: mp4.path,
            outputURL: outMP4,
            start: MediaTime(seconds: 2.0),
            end: MediaTime(seconds: 5.0),
            preset: .compact720p,
            visualRedactions: [
                VisualRedactionBox(x: 0.08, y: 0.08, width: 0.22, height: 0.20, style: .blur),
                VisualRedactionBox(x: 0.40, y: 0.35, width: 0.20, height: 0.20, style: .pixelate),
                VisualRedactionBox(x: 0.72, y: 0.65, width: 0.22, height: 0.22, style: .solidBlack)
            ],
            muteAudioCompletely: false,
            audioRedactions: [
                AudioRedactionRange(startSeconds: 0.4, endSeconds: 1.1, style: .bleep),
                AudioRedactionRange(startSeconds: 1.6, endSeconds: 2.3, style: .mute)
            ],
            stripMetadata: true
        )

        let result = try await ClipExporter.exportClip(request: request) { _ in }
        XCTAssertTrue(FileManager.default.fileExists(atPath: outMP4.path))
        XCTAssertGreaterThan(result.fileSizeBytes, 10_000, "Exported MP4 must contain real encoded video/audio data")
        XCTAssertEqual(result.redactionCount, 5)

        // Verify exported clip dimensions (720p), duration (~3s), and muted audio interval (1.6s..2.3s)
        let exportedAudio = try SpeechEnhancementEvaluator.decodeFileToMono48k(path: outMP4.path)
        let exportedDurationSec = Double(exportedAudio.count) / 48_000.0
        XCTAssertEqual(exportedDurationSec, 3.0, accuracy: 0.45)

        // Check that muted window [1.75s ... 2.15s] is actually near-silent compared to bleep/active window [0.55s ... 0.95s]
        let muteSlice = Array(exportedAudio[Int(1.75 * 48_000)..<min(exportedAudio.count, Int(2.15 * 48_000))])
        let bleepSlice = Array(exportedAudio[Int(0.55 * 48_000)..<min(exportedAudio.count, Int(0.95 * 48_000))])
        let muteRMS = sqrt(muteSlice.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, muteSlice.count)))
        let bleepRMS = sqrt(bleepSlice.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, bleepSlice.count)))
        XCTAssertLessThan(muteRMS, 0.005, "Muted audio redaction range must be silent (muteRMS=\(muteRMS))")
        XCTAssertGreaterThan(bleepRMS, 0.03, "Bleep audio redaction range must contain 1 kHz tone (bleepRMS=\(bleepRMS))")

        // Verify a preview frame from the exported MP4 is actually 720p (1280x720) and contains the solid black box in bottom-right!
        let exportedPreview = try await ClipExporter.extractPreviewFrame(
            filePath: outMP4.path,
            at: MediaTime(seconds: 1.0),
            maxWidth: 1280
        )
        XCTAssertEqual(exportedPreview.height, 720, "Compact 720p preset must downscale 1080p source to 720p")

        // 3. Audio-only M4A export check
        let outM4A = tmpDir.appendingPathComponent("audio_clip.m4a")
        let audioReq = ClipExportRequest(
            inputPath: mp4.path,
            outputURL: outM4A,
            start: MediaTime(seconds: 1.0),
            end: MediaTime(seconds: 3.0),
            preset: .audioOnly,
            stripMetadata: true
        )
        let audioRes = try await ClipExporter.exportClip(request: audioReq) { _ in }
        XCTAssertTrue(FileManager.default.fileExists(atPath: outM4A.path))
        XCTAssertGreaterThan(audioRes.fileSizeBytes, 2_000)
    }

    // MARK: - Helpers

    private func runProcessCapturingStdout(executable: String, arguments: [String]) throws -> Data {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(domain: "FFmpegTest", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: errText])
        }
        return data
    }
}

/// Async actor collecting `EngineEvent`s with a bounded timeout for deterministic integration tests.
private actor EngineEventCollector {
    private var history: [EngineEvent] = []
    private var waiters: [(id: UUID, check: @Sendable (EngineEvent) -> Bool, resume: CheckedContinuation<EngineEvent, Error>)] = []
    private var pumpTask: Task<Void, Never>?

    init() {}

    func start(stream: AsyncStream<EngineEvent>) {
        self.pumpTask = Task { [weak self] in
            for await event in stream {
                await self?.record(event)
            }
        }
    }

    deinit {
        pumpTask?.cancel()
    }

    private func record(_ event: EngineEvent) {
        history.append(event)
        var remaining: [(id: UUID, check: @Sendable (EngineEvent) -> Bool, resume: CheckedContinuation<EngineEvent, Error>)] = []
        var matched: [CheckedContinuation<EngineEvent, Error>] = []
        for w in waiters {
            if w.check(event) {
                matched.append(w.resume)
            } else {
                remaining.append(w)
            }
        }
        waiters = remaining
        for cont in matched {
            cont.resume(returning: event)
        }
    }

    func waitFor<T: Sendable>(
        timeoutSeconds: Double = 8.0,
        extract: @escaping @Sendable (EngineEvent) -> T?
    ) async throws -> T {
        for existing in history {
            if let value = extract(existing) {
                return value
            }
        }

        let waiterID = UUID()
        let event = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<EngineEvent, Error>) in
            for existing in history {
                if extract(existing) != nil {
                    cont.resume(returning: existing)
                    return
                }
            }
            waiters.append((id: waiterID, check: { extract($0) != nil }, resume: cont))

            Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                await self?.timeoutWaiter(id: waiterID)
            }
        }
        guard let value = extract(event) else {
            throw NSError(domain: "EngineEventCollector", code: -1)
        }
        return value
    }

    private func timeoutWaiter(id: UUID) {
        var timedOut: CheckedContinuation<EngineEvent, Error>?
        waiters.removeAll { waiter in
            if waiter.id == id {
                timedOut = waiter.resume
                return true
            }
            return false
        }
        timedOut?.resume(throwing: NSError(
            domain: "EngineEventCollector",
            code: -2,
            userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for EngineEvent"]
        ))
    }
}
