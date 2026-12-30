// swift-tools-version: 5.9

import PackageDescription

/// `PENDANT_IOS=1` gives the package for iOS: the libraries, without the Mac app, the command-line tool and the
/// tests. Without the variable this is the Mac package. scripts/build-ios.sh sets the variable for its own build. Do not
/// export it in a shell: the Mac build and `swift test` there would get the iOS package.
/// xcodebuild needs `-onlyUsePackageVersionsFromResolvedFile`, as in that script. Otherwise it takes FluidAudio, which
/// only the Mac app uses, out of Package.resolved, and the next Mac build may pick a newer version.
let forIOS = Context.environment["PENDANT_IOS"] == "1"

#if os(Linux)
var pendantKitExcludes = ["PendantClient.swift", "Mac"]
#else
var pendantKitExcludes: [String] = []
#endif

// A new file in Sources/PendantKit is in the iOS build unless it is in this list. Run scripts/build-ios.sh after you add one.
if forIOS {
    pendantKitExcludes += [
        // These start other programs, which iOS does not allow.
        "LocalTranscriptionEngine.swift", "SummaryBackend.swift", "WhisperModelStore.swift",
        // Transcription, and the WAV readers that use WhisperLanguageDetector.
        "WhisperLanguageDetector.swift", "MixedLanguageTranscription.swift", "SpeechPieces.swift", "LanguagePlan.swift",
        "LanguageAnswers.swift", "RemoteTranscription.swift", "WAVInfo.swift", "AudioFiles.swift", "AudioLevels.swift",
        // Summaries and the other work of a language model.
        "ConversationSplitter.swift", "TranscriptCleaner.swift", "TranscriptTranslator.swift", "MeetingSummarizer.swift",
        "DayRecap.swift", "OptionalLLMProvider.swift", "EndpointPolicy.swift",
        // The Mac's side of the link with the iPhone app.
        "Mac", "PhoneLinkRouter.swift", "PhoneLinkSettings.swift", "PhonePageStore.swift", "PhoneChangeLog.swift",
        "LateLeftovers.swift", "Cloud/CloudMacDesk.swift", "Inbox/RecordingInbox.swift", "Inbox/InboxImport.swift", "Import/RecordingInbox+File.swift",
        // Other apps on the Mac.
        "MCPServer.swift", "TranscriptTools.swift", "GatewayItem.swift", "GatewayLedger.swift",
        "GatewayClients.swift", "GatewayReads.swift", "GatewayService.swift", "GatewayRouter.swift",
        // This reads the settings of Claude Code on the Mac.
        "Assistant/AssistantOfferSource.swift"
    ]
}

var products: [Product] = [
    .library(name: "Domain", targets: ["Domain"]),
    .library(name: "PendantKit", targets: ["PendantKit"])
]

var packageDependencies: [Package.Dependency] = [.package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0")]

var targets: [Target] = [
    forIOS
        ? .binaryTarget(name: "COpus", path: ".build/ios/COpus.xcframework")
        : .systemLibrary(name: "COpus", pkgConfig: "opus", providers: [.apt(["libopus-dev"]), .brew(["opus"])]),
    .target(name: "COpusEncoding", dependencies: ["COpus"], path: "Sources/COpusEncoding"),
    .target(name: "Domain", path: "Sources/Domain"),
    .target(
        name: "PendantKit",
        dependencies: ["Domain", "COpus", "COpusEncoding", .product(name: "Crypto", package: "swift-crypto")],
        path: "Sources/PendantKit",
        exclude: pendantKitExcludes
    )
]

// The look of both apps: colours, type, motion, Wag. SwiftUI, so not on Linux.
#if !os(Linux)
products.append(.library(name: "ChinwaggleUI", targets: ["ChinwaggleUI"]))
targets.append(.target(name: "ChinwaggleUI", path: "Sources/ChinwaggleUI"))
#endif

if !forIOS {
    products.append(.executable(name: "lesslimitless", targets: ["lesslimitless"]))
    products.append(.executable(name: "chinwaggle-mcp", targets: ["chinwaggle-mcp"]))
    targets += [
        .executableTarget(name: "lesslimitless", dependencies: ["Domain", "PendantKit"], path: "Sources/LessLimitlessCLI"),
        .executableTarget(name: "chinwaggle-mcp", dependencies: ["Domain", "PendantKit"], path: "Sources/ChinwaggleMCP"),
        .testTarget(name: "DomainTests", dependencies: ["Domain"], path: "Tests/DomainTests"),
        .testTarget(name: "PendantKitTests", dependencies: ["PendantKit", "Domain", "COpus"], path: "Tests/PendantKitTests")
    ]
    #if !os(Linux)
    products.append(.executable(name: "LessLimitlessApp", targets: ["LessLimitlessApp"]))
    packageDependencies.append(.package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.5"))
    targets.append(.testTarget(name: "ChinwaggleUITests", dependencies: ["ChinwaggleUI"], path: "Tests/ChinwaggleUITests"))
    targets.append(.executableTarget(
        name: "LessLimitlessApp",
        dependencies: ["Domain", "PendantKit", "ChinwaggleUI", .product(name: "FluidAudio", package: "FluidAudio")],
        path: "Sources/LessLimitlessApp"
    ))
    #endif
}

let package = Package(
    name: "LessLimitless",
    platforms: forIOS ? [.macOS("26.0"), .iOS("26.0")] : [.macOS("26.0")],
    products: products,
    dependencies: packageDependencies,
    targets: targets
)
