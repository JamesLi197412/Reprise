import AppKit
import PlaybackCore
import SwiftUI

final class RepriseAppDelegate: NSObject, NSApplicationDelegate {
    weak var controller: PlayerSessionController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Spec Page 13: Disable automatic window restoration of media.
        UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")
        if let icon = Bundle.main.image(forResource: "AppIcon") {
            NSApplication.shared.applicationIconImage = icon
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor [weak self] in
            self?.controller?.handleDroppedURLs(urls)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            controller?.shutdownCleanly()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct RepriseApp: App {
    @NSApplicationDelegateAdaptor(RepriseAppDelegate.self) private var appDelegate
    @State private var controller = PlayerSessionController()

    var body: some Scene {
        WindowGroup("Reprise") {
            PlayerWindowView(controller: controller)
                .onAppear {
                    appDelegate.controller = controller
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1080, height: 660)
        .commands {
            RepriseMenuCommands(controller: controller)
        }

        Settings {
            SettingsView(controller: controller)
        }
    }
}

/// Native macOS menu commands providing discoverable menu equivalents for every transport & listening action (Page 17).
struct RepriseMenuCommands: Commands {
    @Bindable var controller: PlayerSessionController

    private var snap: PlaybackSnapshot { controller.snapshot }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open Video…") {
                controller.presentOpenVideoPanel()
            }
            .keyboardShortcut("o", modifiers: .command)

            Button("Add Subtitles…") {
                controller.presentAddSubtitlePanel()
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .disabled(!snap.hasLoadedMedia)

            Button("Export & Share Clip…") {
                controller.presentShareClipSheet()
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(!snap.hasLoadedMedia)

            Divider()

            Button("Clear Temporary Caches") {
                Task { await controller.clearHistory() }
            }

            Divider()

            Button("Close Video") {
                controller.send(.close)
            }
            .disabled(!snap.hasLoadedMedia)
        }

        CommandMenu("Playback") {
            Button(snap.isPaused ? "Play" : "Pause") {
                controller.send(.togglePlayPause)
            }
            .disabled(!snap.hasLoadedMedia)

            Button("Replay Line") {
                controller.send(.replayLine(isKeyRepeat: false))
            }
            .disabled(!snap.hasLoadedMedia || !snap.isSeekable)

            Button("Leave Replay") {
                controller.send(.cancelReplay)
            }
            .disabled(!snap.replayState.isActive)

            Divider()

            Button("Rewind 5 Seconds") {
                controller.send(.seekRelative(delta: MediaTime(seconds: -5)))
            }
            .disabled(!snap.hasLoadedMedia || !snap.isSeekable)

            Button("Forward 5 Seconds") {
                controller.send(.seekRelative(delta: MediaTime(seconds: 5)))
            }
            .disabled(!snap.hasLoadedMedia || !snap.isSeekable)

            Divider()

            Menu("Playback Speed") {
                ForEach([0.75, 0.85, 1.0, 1.25, 1.5, 2.0], id: \.self) { speed in
                    Button("\(ReplayPlan.formatSpeed(speed))×") {
                        controller.send(.setSpeed(speed))
                    }
                }
            }
            .disabled(!snap.hasLoadedMedia)

            Menu("Audio Track") {
                ForEach(snap.audioTracks) { track in
                    Button(track.displayLabel) {
                        controller.send(.selectAudioTrack(id: track.id))
                    }
                }
            }
            .disabled(snap.audioTracks.isEmpty)

            Menu("Captions") {
                Button("Cycle Caption Mode (C)") {
                    controller.send(.cycleCaptionMode)
                }
                Divider()
                ForEach(CaptionMode.allCases, id: \.self) { mode in
                    Button(mode.displayName) {
                        controller.send(.setCaptionMode(mode))
                    }
                }
                if !snap.subtitleTracks.isEmpty {
                    Divider()
                    Button("No Subtitle Track") {
                        controller.send(.selectSubtitleTrack(id: nil))
                    }
                    ForEach(snap.subtitleTracks) { track in
                        Button(track.displayLabel) {
                            controller.send(.selectSubtitleTrack(id: track.id))
                        }
                    }
                }
                Divider()
                Button("Generate AI Subtitles (Choose Language)…") {
                    controller.presentAISubtitleLanguagePicker()
                }
                .disabled(!controller.isAppleSpeechSupported || snap.selectedAudioTrack == nil || controller.aiSubtitleState.isRunning)

                Button("Generate AI Subtitles (Auto · On-Device)") {
                    controller.generateAISubtitles(localeIdentifier: nil)
                }
                .disabled(!controller.isAppleSpeechSupported || snap.selectedAudioTrack == nil || controller.aiSubtitleState.isRunning)

                if controller.aiSubtitleState.generatedSRTURL != nil {
                    Button("Export AI Subtitles (.srt)…") {
                        controller.exportGeneratedSRT()
                    }
                }
            }
            .disabled(!snap.hasLoadedMedia)

            Divider()

            Button("Summarize Video with AI…") {
                controller.presentVideoSummarySheet()
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(!snap.hasLoadedMedia)
        }

        CommandMenu("Sound") {
            ForEach(ListeningProfile.allCases, id: \.self) { profile in
                Button("\(profile.displayName) — \(profile.shortDescription)") {
                    controller.send(.setListeningProfile(profile))
                }
                .disabled(
                    !snap.hasLoadedMedia ||
                    (profile.isEnhanced && !snap.capabilities.audioFiltersAvailable) ||
                    (profile.requiresNeuralDenoiser && !snap.capabilities.neuralDenoiserAvailable)
                )
            }

            Divider()

            Button("Compare Sound (A)") {
                controller.send(.compareSound)
            }
            .disabled(!snap.hasLoadedMedia || !snap.capabilities.audioFiltersAvailable)

            Divider()

            Toggle(
                "Expanded Sound Panel",
                isOn: $controller.isExpandedSoundPanelOpen
            )
            .disabled(!snap.hasLoadedMedia)
        }

        CommandMenu("Video") {
            ForEach(VideoPreset.allCases, id: \.self) { preset in
                Button("\(preset.displayName) — \(preset.shortDescription)") {
                    controller.send(.setVideoPreset(preset))
                }
                .disabled(!snap.hasLoadedMedia)
            }
        }

        CommandGroup(after: .sidebar) {
            Toggle(
                "Recent Lines Sidebar",
                isOn: $controller.isRecentLinesSidebarOpen
            )
            .disabled(!snap.hasLoadedMedia)

            Toggle(
                "Expanded Sound Panel",
                isOn: $controller.isExpandedSoundPanelOpen
            )
            .disabled(!snap.hasLoadedMedia)
        }
    }
}
