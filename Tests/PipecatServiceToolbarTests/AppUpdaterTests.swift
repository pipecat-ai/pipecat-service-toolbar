import Foundation
import Testing
@testable import PipecatServiceToolbar

@MainActor
struct AppUpdaterTests {
    private var releaseSettings: [String: Any] {
        [
            "SUFeedURL": "https://pipecat-ai.github.io/pipecat-service-toolbar/appcast.xml",
            "SUPublicEDKey": Data(repeating: 0, count: 32).base64EncodedString(),
            "SURequireSignedFeed": true,
            "SUSignedFeedFailureExpirationInterval": 0,
            "SURequireFeedBundleIdentifier": true,
            "SUVerifyUpdateBeforeExtraction": true,
            "SUAllowsPackageUpdates": false,
            "SUAllowsKeyRotationBeforeExtraction": false,
        ]
    }

    @Test func releaseSettingsEnableUpdater() {
        #expect(AppUpdater.isConfigured(releaseSettings))
    }

    @Test func signingFailureNeverExpires() {
        for value: Any in [1, -1, 1_728_000, false, "0"] {
            var altered = releaseSettings
            altered["SUSignedFeedFailureExpirationInterval"] = value
            #expect(!AppUpdater.isConfigured(altered))
        }
        var realZero = releaseSettings
        realZero["SUSignedFeedFailureExpirationInterval"] = 0.0
        #expect(AppUpdater.isConfigured(realZero))
    }

    @Test func missingOrInsecureSettingsDisableUpdater() {
        #expect(!AppUpdater.isConfigured([:]))
        for key in releaseSettings.keys {
            var incomplete = releaseSettings
            incomplete.removeValue(forKey: key)
            #expect(!AppUpdater.isConfigured(incomplete), "Missing \(key)")
        }
        for (key, value) in releaseSettings {
            var altered = releaseSettings
            if let flag = value as? Bool {
                altered[key] = !flag
            } else {
                altered[key] = "invalid"
            }
            #expect(!AppUpdater.isConfigured(altered), "Invalid \(key)")
        }
        var insecure = releaseSettings
        insecure["SUFeedURL"] = "http://example.com/appcast.xml"
        #expect(!AppUpdater.isConfigured(insecure))
    }

    @Test func stagedUpdatePersistsUntilSkipFinishes() {
        var staged = StagedAppUpdate.ready("0.8.0")
        staged.finishSkip(succeeded: true)
        #expect(staged == .ready("0.8.0"))
        staged.finishSkip(succeeded: false)
        #expect(staged == .ready("0.8.0"))

        staged = .skipping("0.8.0")
        staged.finishSkip(succeeded: false)
        #expect(staged == .ready("0.8.0"))

        staged = .skipping("0.8.0")
        staged.finishSkip(succeeded: true)
        #expect(staged == .none)
    }

    @Test func exposesStagedUpdateCallbacksToSparkle() {
        // Sparkle calls optional Objective-C delegate methods. Verify the selectors
        // are exported, without starting an updater against a live app or feed.
        for selector in [
            "updater:willInstallUpdateOnQuit:immediateInstallationBlock:",
            "standardUserDriverWillHandleShowingUpdate:forUpdate:state:",
            "updater:userDidMakeChoice:forUpdate:state:",
            "updater:didFinishUpdateCycleForUpdateCheck:error:",
        ] {
            #expect(AppUpdater.instancesRespond(to: NSSelectorFromString(selector)), "Missing \(selector)")
        }
    }
}
