// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RepriseKit",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "PlaybackCore", targets: ["PlaybackCore"]),
        .library(name: "Listening", targets: ["Listening"]),
        .library(name: "LocalStore", targets: ["LocalStore"]),
        .library(name: "SpeechIndex", targets: ["SpeechIndex"]),
        .library(name: "MPVAdapter", targets: ["MPVAdapter"])
    ],
    targets: [
        // MARK: - Isolated C Targets (Native Binary Boundaries)

        .target(
            name: "CWebRTCVAD",
            path: "Sources/CWebRTCVAD",
            exclude: [
                "LICENSE",
                "PATENTS",
                "AUTHORS"
            ],
            sources: [
                "src/fvad.c",
                "src/signal_processing/division_operations.c",
                "src/signal_processing/energy.c",
                "src/signal_processing/get_scaling_square.c",
                "src/signal_processing/resample_48khz.c",
                "src/signal_processing/resample_by_2_internal.c",
                "src/signal_processing/resample_fractional.c",
                "src/signal_processing/spl_inl.c",
                "src/vad/vad_core.c",
                "src/vad/vad_filterbank.c",
                "src/vad/vad_gmm.c",
                "src/vad/vad_sp.c"
            ],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("src"),
                .unsafeFlags(["-Wno-shorten-64-to-32", "-Wno-conversion"])
            ]
        ),

        .target(
            name: "CLibMPV",
            path: "Sources/CLibMPV",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-I/opt/homebrew/include"])
            ],
            linkerSettings: [
                .unsafeFlags(["-L/opt/homebrew/lib"]),
                .linkedLibrary("mpv")
            ]
        ),

        .target(
            name: "CFFmpeg",
            path: "Sources/CFFmpeg",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-I/opt/homebrew/include"])
            ],
            linkerSettings: [
                .unsafeFlags(["-L/opt/homebrew/lib"]),
                .linkedLibrary("avformat"),
                .linkedLibrary("avcodec"),
                .linkedLibrary("avfilter"),
                .linkedLibrary("swresample"),
                .linkedLibrary("swscale"),
                .linkedLibrary("avutil")
            ]
        ),

        // MARK: - Pure Swift Core & Domain Modules

        .target(
            name: "PlaybackCore",
            dependencies: [],
            path: "Sources/PlaybackCore",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),

        .target(
            name: "Listening",
            dependencies: ["PlaybackCore"],
            path: "Sources/Listening",
            resources: [
                .copy("Resources/reprise_rnnoise.rnnn")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),

        .target(
            name: "LocalStore",
            dependencies: ["PlaybackCore"],
            path: "Sources/LocalStore",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("Security")
            ]
        ),

        .target(
            name: "SpeechIndex",
            dependencies: ["PlaybackCore", "Listening", "CFFmpeg", "CWebRTCVAD"],
            path: "Sources/SpeechIndex",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("Speech"),
                .linkedFramework("FoundationModels"),
                .linkedFramework("NaturalLanguage"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Accelerate")
            ]
        ),

        .target(
            name: "MPVAdapter",
            dependencies: ["PlaybackCore", "Listening", "CLibMPV", "CFFmpeg"],
            path: "Sources/MPVAdapter",
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .unsafeFlags(["-Xcc", "-DGL_SILENCE_DEPRECATION"])
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("OpenGL"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreVideo")
            ]
        ),

        // MARK: - Test Targets

        .testTarget(
            name: "PlaybackCoreTests",
            dependencies: [
                "PlaybackCore",
                "Listening",
                "SpeechIndex",
                "LocalStore"
            ],
            path: "Tests/PlaybackCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),

        .testTarget(
            name: "AdapterIntegrationTests",
            dependencies: [
                "PlaybackCore",
                "Listening",
                "SpeechIndex",
                "LocalStore",
                "MPVAdapter"
            ],
            path: "Tests/AdapterIntegrationTests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .unsafeFlags(["-Xcc", "-DGL_SILENCE_DEPRECATION"])
            ]
        )
    ]
)
