# Reprise

**Hear the line you missed.**

A native macOS local video player built in **Swift 6** with **SwiftUI + AppKit**, an embedded **libmpv** playback engine, **FFmpeg** real-time audio DSP & neural **RNNoise** voice isolation, **WebRTC VAD** speech-boundary detection, on-device **Apple AI** subtitles & video summarization, and local-first **Clip, Compress, Redact & Share**—engineered for Apple Silicon.

---

## Key Capabilities

### Playback & Instant Line Replay
- **Broad Local Format Support:** Plays MKV, MP4, MOV, M4V, WebM, AVI, TS/M2TS, and external/embedded subtitles (SRT, VTT, ASS/SSA, PGS, VobSub) on a single `libmpv` timeline with VideoToolbox hardware decoding and an OpenGL (`CAOpenGLLayer`) + software-bitmap fallback renderer.
- **One-Key Line Replay (`R`):** Replays the active subtitle cue, detected speech span (via vendored WebRTC VAD), or an 8-second rewind at `0.85×`, temporarily enabling captions (`On Replay`) and dialogue enhancement before returning cleanly to the anchor.
- **Interactive Waveform & Recent Lines:** Click anywhere on the Expanded Sound Panel waveform to seek, drag across a region to replay that exact range, or jump directly from the closeable **Recent Lines** sidebar.
- **Distraction-Free Cinema Chrome:** Native macOS window controls (red/yellow/green) in windowed mode; in full screen, the top bar, floating transport, and cursor auto-hide after **1.5 seconds**.

### Speech Enhancement & GPU Video Presets
- **Listening Profiles (`A` to A/B compare):**
  - **Original:** Bit-transparent bypass (preserving stereo fold-down, speed, and volume).
  - **Dialogue:** 75 Hz HPF + 2.3 kHz vocal presence EQ (+2 dB) + gentle RMS compression (`1.8:1`) + −2 dBFS limiter.
  - **Night:** Heavy dynamic range compression (`3.2:1`, −26 dBFS threshold) + −4 dBFS limiter for late-night listening.
  - **Voice Isolation (Neural RNNoise):** 48 kHz resample + FFmpeg `arnndn` recurrent neural denoiser (bundled BSD-3-Clause model `reprise_rnnoise.rnnn`) + vocal shaping and limiting.
- **GPU Video Presets (`Video` menu):**
  - **Original:** Unmodified reference video output.
  - **Crisp:** `ewa_lanczossharp` scaling + sigmoid upscaling + subtle unsharp + GPU debanding.
  - **Cinema:** GPU debanding + refined scaling + subtle micro-contrast and saturation lift.

### On-Device AI Subtitles & Video Summarization
- **On-Device Apple AI Subtitles:** Uses macOS `SpeechAnalyzer` / `SpeechTranscriber` across 45+ searchable locales with optional RNNoise pre-denoising for noisy tracks, live progress, automatic track attachment, and `.srt` export.
- **AI Video Summarization (`⇧⌘S`):** Summarizes embedded, external, or AI-generated transcripts with clickable `[MM:SS]` jump-to-moment timestamps:
  - **Local-First Default:** Apple `FoundationModels` (with map-reduce chunking for long videos) with automatic on-device Apple `NaturalLanguage` extractive fallback on devices where Apple Intelligence is unavailable.
  - **Optional BYOK Cloud / Local Providers:** OpenAI (or custom OpenAI-compatible local endpoints like Ollama), Google Gemini, and Anthropic Claude—API keys stored exclusively in the macOS **Login Keychain** (**Settings → AI Summary**).

### Local-First Clip, Compress, Redact & Share (`⇧⌘E`)
- **In-Process Hardware Export:** App-Sandbox-safe C/FFmpeg + VideoToolbox (`h264_videotoolbox` / `hevc_videotoolbox`, `aac_at`, `+faststart`) exporter with no external CLI subprocesses.
- **Visual & Audio Redaction:** Interactive frame preview with draggable **Blur**, **Pixelate**, or **Solid Black Box** visual redaction regions, **Silence** or **1 kHz Bleep** audio censor spans, and automatic container metadata stripping.
- **Save Locally First:** Exports via `NSSavePanel`, then offers one-click **Reveal in Finder** and native macOS **Share…** (`NSSharingServicePicker`).

### Zero-History Privacy (Always On)
- **No Persistent Watch History:** Reprise never saves recent filenames, bookmarks, or resume positions across launches, and never shows a "Recent" video list on the launch screen.
- **Automatic Cleanup on Quit & Launch:** Any temporary AI subtitle files, macOS Recent Documents, and residual local history files are purged synchronously on startup and app termination.
- **Privacy-Safe Diagnostics:** Built-in capability & diagnostic reports automatically redact file paths and subtitle content.

---

## Architecture

```text
Reprise.xcodeproj (RepriseApp + RepriseUITests)
├── Reprise/
│   ├── RepriseApp.swift                 App entry, AppDelegate (Dock icon + clean shutdown), native macOS menus
│   ├── App/PlayerSessionController.swift  @MainActor session coordinator, zero-history lifecycle, AI & panel orchestration
│   ├── Assets.xcassets/                 Custom "Midnight Cinema Replay" macOS AppIcon set
│   └── Views/                           PlayerWindowView, VideoSurfaceView, TransportViews, ExpandedSoundPanel,
│                                        RecentLinesSidebar, AISubtitleLanguageSheet, VideoSummarySheet,
│                                        ShareClipSheet, SettingsView
├── Scripts/
│   ├── bundle_native_libs.sh            Embeds libmpv/FFmpeg transitive dylibs, strips stale signatures, rewrites
│   │                                    install names, verifies 0 Homebrew refs, writes manifests & signs for Team ID
│   └── generate_test_fixtures.sh        Generates reproducible local media test fixtures
└── Packages/RepriseKit/ (Local Swift 6 Package)
    ├── PlaybackCore                     Pure Swift value types, microsecond MediaTime, ReplayPlanner, deterministic
    │                                    PlaybackReducer (0 UI/C/IO imports)
    ├── Listening                        FFmpeg audio DSP profiles (Original, Dialogue, Night, Voice Isolation),
    │                                    bundled RNNoise model (reprise_rnnoise.rnnn), VideoPreset GPU policies
    ├── LocalStore                       UserDefaults preferences, Keychain APIKeyStore, SecurityScopedLeaseManager,
    │                                    MediaHistoryStore (unit-tested + synchronous disk purge), DiagnosticRedactor
    ├── SpeechIndex                      Pure Swift SpeechSegmenter, background FFmpeg + WebRTC VAD worker,
    │                                    AppleAISubtitleTranscriber, VideoSummarizer, ClipExporter,
    │                                    SpeechEnhancementEvaluator (Accelerate/vDSP + VAD F1 + ASR WER)
    ├── MPVAdapter                       Sole libmpv handle owner on serial queue, CAOpenGLLayer + Software Bitmap
    │                                    fallback renderer, capability probe, MPVVideoPolicy
    ├── CLibMPV                          Isolated C shim & mpv headers
    ├── CFFmpeg                          Isolated C read-only decoder, audio filter/RNNoise bridge, in-process
    │                                    clip/redaction exporter & subtitle extractor
    └── CWebRTCVAD                       Vendored BSD-3-Clause upstream WebRTC VAD (libfvad)
```

---

## Speech Enhancement Benchmark Summary

Evaluated programmatically by `SpeechEnhancementEvaluator` (`AdapterIntegrationTests`) against clean speech corrupted with pink ambient noise (`0 dB` input SNR):

| Algorithm | ΔSegSNR | Noise Floor Drop | Speech/Noise Gain | Log-Spectral Dist. (↓) | WebRTC VAD F1 | RTF |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| Original (Bypass) | `+0.00 dB` | `+0.00 dB` | `+0.00 dB` | `31.35 dB` | `0.741` | `0.0000×` |
| Dialogue (EQ + Comp) | `-1.30 dB` | `+3.38 dB` | `-1.07 dB` | `32.90 dB` | `0.741` | `0.0008×` |
| Night (Heavy DRC) | `-1.07 dB` | `+7.50 dB` | `-2.27 dB` | `32.82 dB` | `0.741` | `0.0008×` |
| Spectral FFT (`afftdn`) | `+0.81 dB` | `+1.01 dB` | `+0.54 dB` | `28.26 dB` | `0.741` | `0.0013×` |
| RNNoise (Neural RNN) | `+5.27 dB` | `+19.66 dB` | `+15.62 dB` | `18.49 dB` | `0.910` | `0.0040×` |
| **Voice Isolation (RNNoise + EQ/Comp)** | **`+0.82 dB`** | **`+19.84 dB`** | **`+14.07 dB`** | **`19.33 dB`** | **`0.906`** | **`0.0046×`** |

---

## Keyboard Shortcuts

| Action | Shortcut | Behavior |
| :--- | :--- | :--- |
| Open Video / Add Subtitles | `⌘O` / `⇧⌘O` | Read-only App Sandbox sheet picker |
| Summarize Video with AI… | `⇧⌘S` | Opens local/BYOK AI video summary & clickable moments sheet |
| Export & Share Clip… | `⇧⌘E` | Opens local clip, compress, redact & share sheet |
| Play / Pause | `Space` | Pauses in place; during replay, freezes progress preserving the interval |
| Replay Line | `R` | Replays last caption/speech span or 8 s rewind at `0.85×`; ignores held-key repeats |
| Seek ±5 s | `←` / `→` | Moves 5 seconds; cancels active replay and honors destination |
| Compare Sound | `A` | Toggles Original ↔ last enhanced preset (defaults to Dialogue) |
| Captions | `C` | Cycles `On Replay` → `Always` → `Off` |
| Leave Replay | `Esc` | Cancels active replay and returns cleanly to original anchor |
| Full Screen | `⌃⌘F` | Native macOS full screen (HUD & cursor auto-hide in 1.5 s) |

---

## Building, Testing & Installing

### Prerequisites
- Apple Silicon Mac with Xcode installed and Homebrew `mpv` + `ffmpeg` (`brew install mpv ffmpeg`).

### 1. Generate local verification fixtures
```bash
./Scripts/generate_test_fixtures.sh
```

### 2. Run pure-Swift & live native integration tests (27 tests)
```bash
swift test --package-path Packages/RepriseKit
```

### 3. Build a standalone Release `Reprise.app` (zero warnings)
Open `Reprise.xcodeproj` in Xcode, or build from Terminal:
```bash
xcodebuild -project Reprise.xcodeproj -scheme Reprise -configuration Release -destination "platform=macOS,arch=arm64" -derivedDataPath .build/DerivedData build
```
The **Embed & Sign Native Libraries** build phase automatically bundles `libmpv`, `FFmpeg`, and all transitive dylibs into `Reprise.app/Contents/Frameworks`, strips stale signatures before rewriting install names to `@loader_path` / `@executable_path/../Frameworks`, asserts zero `/opt/homebrew` runtime references remain, writes `BUILD_MANIFEST.json` + `THIRD_PARTY_NOTICES.txt`, and signs every framework with your Team ID.

### 4. Install to `/Applications` for everyday use
```bash
ditto .build/DerivedData/Build/Products/Release/Reprise.app /Applications/Reprise.app
codesign --verify --deep --strict /Applications/Reprise.app
```

---

## Distribution & Licensing Notice

Review `BUILD_MANIFEST.json` and `THIRD_PARTY_NOTICES.txt` inside the built app bundle before distributing outside personal use:
- **libmpv** and **FFmpeg** default to GPL unless built in a strictly LGPL configuration.
- **WebRTC VAD (`libfvad`)** and the bundled **RNNoise** model (`reprise_rnnoise.rnnn`) are BSD-3-Clause licensed.
- **libass** is ISC licensed.
