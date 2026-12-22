import Foundation
import Testing
@testable import PipecatServiceToolbar
import PipecatToolbarCore

#if !TOOLBAR_TESTER_BUILD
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

    @Test func stagedUpdateTransitions() {
        let version = "0.8.0"
        let states: [StagedAppUpdate] = [.none, .ready(version), .skipping(version), .skipUnconfirmed(version), .installRequested(version), .installerNotReported(version)]
        for state in states {
            var staged = state
            staged.finishSkip()
            #expect(staged == (state == .skipping(version) ? .skipUnconfirmed(version) : state))

            staged = state
            staged.observeInstallerNotReported()
            #expect(staged == (state == .none ? .none : .installerNotReported(version)))

            for prepared in [false, true] {
                staged = state
                staged.requestInstall(version: version, prepared: prepared)
                #expect(staged == (prepared ? .installRequested(version) : state))

                staged = state
                staged.requestSkip(version: version, prepared: prepared)
                #expect(staged == (prepared ? .skipping(version) : state))

                staged = state
                staged.observeUpdate(version: version, prepared: prepared)
                let expected: StagedAppUpdate = prepared ? .ready(version) :
                    (state == .none ? .none : .installerNotReported(version))
                #expect(staged == expected)
            }
        }
    }

    @Test func exposesStagedUpdateCallbacksToSparkle() {
        // Sparkle calls optional Objective-C delegate methods. Verify the selectors
        // are exported, without starting an updater against a live app or feed.
        for selector in [
            "updater:willInstallUpdateOnQuit:immediateInstallationBlock:",
            "standardUserDriverWillHandleShowingUpdate:forUpdate:state:",
            "updater:userDidMakeChoice:forUpdate:state:",
            "updater:didFinishUpdateCycleForUpdateCheck:error:",
            "updater:willInstallUpdate:",
            "updaterShouldRelaunchApplication:",
            "updaterWillRelaunchApplication:",
        ] {
            #expect(AppUpdater.instancesRespond(to: NSSelectorFromString(selector)), "Missing \(selector)")
        }
    }

    @Test func relaunchAuthorizationRequiresApprovalAndArmsOnce() {
        for allowed in [false, true] {
            var authorization = UpdateRelaunchAuthorization.idle
            let approved = authorization.approve(allowed)
            #expect(approved == allowed)
            let beforeArm = authorization.consume()
            #expect(!beforeArm)
            authorization.arm()
            let consumed = authorization.consume()
            #expect(consumed == allowed)
            let repeated = authorization.consume()
            #expect(!repeated)
        }
        for state in [UpdateRelaunchAuthorization.idle, .approved, .armed] {
            var authorization = state
            let approved = authorization.approve(false)
            #expect(!approved)
            authorization.arm()
            let consumed = authorization.consume()
            #expect(!consumed)
        }
    }

    @Test func failedChecksAndCanceledPreflightPreserveInstallerUncertainty() {
        var staged = StagedAppUpdate.ready("0.8.0")
        staged.observeInstallerNotReported()
        #expect(staged == .installerNotReported("0.8.0"))
        staged = .none
        staged.observeInstallerNotReported(version: "0.9.0")
        #expect(staged == .installerNotReported("0.9.0"))
        staged.observeInstallerNotReported(version: "1.0.0")
        #expect(staged == .installerNotReported("0.9.0"))
    }

    @Test func ordinaryQuitAfterCancelStillRequiresClientConfirmation() {
        var authorization = UpdateRelaunchAuthorization.idle
        let approved = authorization.approve(false)
        #expect(!approved)
        let decision = QuitGuardPolicy.decide(
            counts: { [.tone: .known(1)] }, systemQuit: false, drainInProgress: false,
            promptShowing: false, relaunchAuthorized: authorization.consume())
        if case .confirm = decision {
            // The ordinary quit still protects connected clients.
        } else {
            Issue.record("Expected connected-client confirmation after canceling relaunch")
        }
    }
}
#else
@MainActor
struct AppUpdaterTests {
    @Test func testerDoesNotConfigureUpdater() {
        #expect(AppUpdater.configured { true } == nil)
    }
}
#endif
