import AppKit
import Foundation
import Testing
@testable import PipecatServiceToolbar
import PipecatToolbarCore

#if !TOOLBAR_TESTER_BUILD
import Sparkle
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

    @Test func smokeSuiteAndReleaseTrustGate() {
        var configurations: [([String: Any], Bool)] = [(releaseSettings, true), ([:], false)]
        for key in releaseSettings.keys {
            var missing = releaseSettings
            missing.removeValue(forKey: key)
            configurations.append((missing, false))
            var invalid = releaseSettings
            invalid[key] = "invalid"
            configurations.append((invalid, false))
        }
        var local = releaseSettings
        local["SUFeedURL"] = "https://localhost:8443/appcast.xml"
        configurations.append((local, true))
        var insecure = releaseSettings
        insecure["SUFeedURL"] = "http://localhost:8443/appcast.xml"
        configurations.append((insecure, false))
        for suite: String? in [nil, "", "throwaway-smoke-suite"] {
            let environment = suite.map { [PreferencesDomain.suiteVariable: $0] } ?? [:]
            for (info, trusted) in configurations {
                #expect(AppUpdater.isConfigured(info, environment: environment) == (trusted && (suite ?? "").isEmpty))
            }
        }
    }

    @Test func signedFeedWinsOverDefaultsWithoutChangingThem() throws {
        for feed in [try #require(releaseSettings["SUFeedURL"] as? String), "https://localhost:8443/appcast.xml"] {
            let id = "ai.pipecat.ServiceToolbar.feed-test.\(UUID().uuidString)"
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(id).app")
            let contents = root.appendingPathComponent("Contents")
            let defaults = try #require(UserDefaults(suiteName: id))
            defer {
                defaults.removePersistentDomain(forName: id)
                try? FileManager.default.removeItem(at: root)
            }
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            var info = releaseSettings
            info["SUFeedURL"] = feed
            info["CFBundleIdentifier"] = id
            info["CFBundleVersion"] = "1"
            info["CFBundlePackageType"] = "APPL"
            let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try plist.write(to: contents.appendingPathComponent("Info.plist"))
            let bundle = try #require(Bundle(url: root))
            let app = AppUpdater(feedURL: feed) { false }
            let driver = SPUStandardUserDriver(hostBundle: bundle, delegate: nil)
            let sparkle = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: app)
            for override: String? in [nil, "https://mirror.example/appcast.xml", "http://localhost:8443/appcast.xml", ""] {
                defaults.set(override, forKey: "SUFeedURL")
                #expect(sparkle.feedURL?.absoluteString == feed)
                #expect(defaults.string(forKey: "SUFeedURL") == override)
            }
        }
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
        let versions = [version, "0.9.0"]
        let states: [StagedAppUpdate] = [.none, .ready(version), .skipping(version), .skipUnconfirmed(version), .installRequested(version), .installerNotReported(version)]
        for state in states {
            var staged = state
            staged.finishSkip()
            #expect(staged == (state == .skipping(version) ? .skipUnconfirmed(version) : state))

            staged = state
            staged.observeInstallerNotReported()
            #expect(staged == (state == .none ? .none : .installerNotReported(version)))

            for newVersion in versions {
                for prepared in [false, true] {
                    staged = state
                    staged.requestInstall(version: newVersion, prepared: prepared)
                    #expect(staged == (prepared ? .installRequested(newVersion) : state))

                    staged = state
                    staged.requestSkip(version: newVersion, prepared: prepared)
                    #expect(staged == (prepared ? .skipping(newVersion) : state))

                    staged = state
                    staged.observeUpdate(version: newVersion, prepared: prepared)
                    let expected: StagedAppUpdate = prepared ? .ready(newVersion) :
                        (state == .none ? .none : .installerNotReported(version))
                    #expect(staged == expected)
                }
            }
        }
    }

    @Test func exposesStagedUpdateCallbacksToSparkle() {
        // Sparkle calls optional Objective-C delegate methods. Verify the selectors
        // are exported, without starting an updater against a live app or feed.
        for selector in [
            "feedURLStringForUpdater:",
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

    @Test func manualPreparationHasAnObservingStandardDriver() {
        // Exercise the same initialization path as AppUpdater. Inspect methods
        // declared by this class so an inherited implementation cannot pass.
        let driver = ToolbarUpdateUserDriver(hostBundle: .main, delegate: nil)
        var count: UInt32 = 0
        guard let methods = class_copyMethodList(type(of: driver), &count) else {
            Issue.record("The observing driver has no Objective-C methods")
            return
        }
        defer { free(methods) }
        let declared = Set((0..<Int(count)).map { NSStringFromSelector(method_getName(methods[$0])) })
        for name in ["showUpdateFoundWithAppcastItem:state:reply:", "showReadyToInstallAndRelaunch:"] {
            #expect(SPUStandardUserDriver.instancesRespond(to: NSSelectorFromString(name)))
            #expect(declared.contains(name), "Missing driver override \(name)")
        }
    }

    private func unstartedSparkle() -> SPUUpdater {
        SPUUpdater(
            hostBundle: .main, applicationBundle: .main,
            userDriver: SPUStandardUserDriver(hostBundle: .main, delegate: nil), delegate: nil)
    }

    @Test func manualPreparationSurfacesVersionAndRetainsUncertaintyOnFailure() {
        let app = AppUpdater(feedURL: "https://localhost/appcast.xml") { false }
        let sparkle = unstartedSparkle()
        app.observeManualPreparation(version: "0.8.0")
        #expect(app.availableVersion == "0.8.0")
        #expect(app.stagedUpdate == .ready("0.8.0"))
        app.updater(sparkle, didAbortWithError: URLError(.timedOut))
        #expect(app.availableVersion == nil)
        #expect(app.stagedUpdate == .installerNotReported("0.8.0"))
        app.observeManualPreparation(version: "0.9.0")
        #expect(app.availableVersion == "0.9.0")
        #expect(app.stagedUpdate == .ready("0.9.0"))
        app.updaterDidNotFindUpdate(sparkle)
        #expect(app.availableVersion == nil)
        #expect(app.stagedUpdate == .installerNotReported("0.9.0"))
    }

    @Test func authorizationAndQuitPolicyAgreeAcrossAllStates() {
        for state in [UpdateRelaunchAuthorization.idle, .approved, .armed, .expired] {
            for authenticated in [false, true] {
                for draining in [false, true] {
                    for prompt in QuitPromptKind.allCases {
                        for systemQuit in [false, true] {
                            var authorization = state
                            let consumed = authorization.consume(
                                authenticated: authenticated, drainInProgress: draining,
                                promptShowing: prompt != .none, systemQuit: systemQuit)
                            let expected = state == .armed && authenticated && !draining && prompt == .none && !systemQuit
                            #expect(consumed == expected)
                            let next: UpdateRelaunchAuthorization = switch (authenticated, state) {
                            case (true, .armed): .expired
                            case (true, .approved): .idle
                            default: state
                            }
                            #expect(authorization == next)
                            let decision = QuitGuardPolicy.decide(
                                counts: { [.tone: .known(1)] }, systemQuit: systemQuit, drainInProgress: draining,
                                promptKind: prompt, relaunchAuthorized: consumed, sparkleQuit: authenticated)
                            if authenticated {
                                #expect(decision == (expected ? .proceedAfterShutdown : .cancel))
                            } else {
                                #expect(decision == QuitGuardPolicy.decide(
                                    counts: { [.tone: .known(1)] }, systemQuit: systemQuit,
                                    drainInProgress: draining, promptKind: prompt))
                            }
                        }
                    }
                }
            }
        }
    }

    @Test func refusedUpdaterQuitRequiresFreshApprovalWithoutSecondWillCallback() {
        for retryAllowed in [false, true] {
            for drain in [false, true] {
                for prompt in QuitPromptKind.allCases {
                    for systemQuit in [false, true] where drain || prompt != .none || systemQuit {
                        var prompts = 0
                        let app = AppUpdater(feedURL: "https://localhost/appcast.xml") {
                            prompts += 1
                            return prompts == 1 || retryAllowed
                        }
                        let sparkle = unstartedSparkle()
                        #expect(app.updaterShouldRelaunchApplication(sparkle))
                        app.updaterWillRelaunchApplication(sparkle)
                        #expect(!app.consumeRelaunchAuthorization(
                            authenticated: true, drainInProgress: drain, promptShowing: prompt != .none, systemQuit: systemQuit))
                        #expect(!app.consumeRelaunchAuthorization(authenticated: true, drainInProgress: false, promptShowing: false))
                        #expect(app.updaterShouldRelaunchApplication(sparkle) == retryAllowed)
                        #expect(prompts == 2)
                        #expect(app.consumeRelaunchAuthorization(authenticated: true, drainInProgress: false, promptShowing: false) == retryAllowed)
                        #expect(!app.consumeRelaunchAuthorization(authenticated: true, drainInProgress: true, promptShowing: false))
                        #expect(app.relaunchMayStillOccur)
                    }
                }
            }
        }
    }

    @Test func preflightApprovalAndRetryFollowSparkleDelegateSequence() {
        for allowed in [false, true] {
            var prompts = 0
            let app = AppUpdater(feedURL: "https://localhost/appcast.xml") { prompts += 1; return allowed }
            let sparkle = unstartedSparkle()
            app.observeManualPreparation(version: "0.8.0")
            #expect(app.updaterShouldRelaunchApplication(sparkle) == allowed)
            if allowed {
                app.updaterWillRelaunchApplication(sparkle)
                #expect(!app.consumeRelaunchAuthorization(authenticated: false, drainInProgress: false, promptShowing: false))
                #expect(app.updaterShouldRelaunchApplication(sparkle))
                #expect(prompts == 2)
                #expect(app.consumeRelaunchAuthorization(authenticated: true, drainInProgress: false, promptShowing: false))
            } else {
                #expect(!app.consumeRelaunchAuthorization(authenticated: true, drainInProgress: false, promptShowing: false))
                #expect(app.stagedUpdate == .installerNotReported("0.8.0"))
            }
            #expect(app.relaunchMayStillOccur == allowed)
            // Either finish callback retires the current driver's approval, while
            // Sparkle may have retained its prior request outside this process.
            for abort in [false, true] {
                _ = app.updaterShouldRelaunchApplication(sparkle)
                if allowed { app.updaterWillRelaunchApplication(sparkle) }
                if abort {
                    app.updater(sparkle, didAbortWithError: URLError(.timedOut))
                } else {
                    app.updater(sparkle, didFinishUpdateCycleFor: .updates, error: nil)
                }
                #expect(!app.consumeRelaunchAuthorization(authenticated: true, drainInProgress: false, promptShowing: false))
                #expect(app.relaunchMayStillOccur == allowed)
                app.updaterDidNotFindUpdate(sparkle)
                app.observeManualPreparation(version: "0.9.0")
                #expect(app.relaunchMayStillOccur == allowed)
            }
        }
    }

    @Test func retryWithoutDeliveredQuitExpiresApprovalBeforePrompt() {
        for retryAllowed in [false, true] {
            for retries in [1, 2] {
                var prompts = 0
                var app: AppUpdater?
                defer { app = nil }
                app = AppUpdater(feedURL: "https://localhost/appcast.xml") {
                    prompts += 1
                    if prompts == 1 { return true }
                    // A delayed helper event can arrive while the fresh prompt is being opened.
                    #expect(app?.consumeRelaunchAuthorization(
                        authenticated: true, drainInProgress: false, promptShowing: false) == false)
                    return retryAllowed
                }
                guard let updater = app else { Issue.record("Missing test updater"); continue }
                let sparkle = unstartedSparkle()
                #expect(updater.updaterShouldRelaunchApplication(sparkle))
                updater.updaterWillRelaunchApplication(sparkle)
                for _ in 0..<retries {
                    #expect(updater.updaterShouldRelaunchApplication(sparkle) == retryAllowed)
                }
                #expect(prompts == retries + 1)
                #expect(updater.consumeRelaunchAuthorization(
                    authenticated: true, drainInProgress: false, promptShowing: false) == retryAllowed)
                #expect(!updater.consumeRelaunchAuthorization(
                    authenticated: true, drainInProgress: false, promptShowing: false))
                #expect(updater.relaunchMayStillOccur)
            }
        }
    }

    @Test func retryDeclinePreservesHistoricalWarningAcrossNewCycles() {
        for abort in [false, true] {
            var allowed = true
            var prompts = 0
            let app = AppUpdater(feedURL: "https://localhost/appcast.xml") { prompts += 1; return allowed }
            let sparkle = unstartedSparkle()
            #expect(!app.relaunchMayStillOccur)
            #expect(app.updaterShouldRelaunchApplication(sparkle))
            #expect(!app.relaunchMayStillOccur)
            app.updaterWillRelaunchApplication(sparkle)
            #expect(!app.consumeRelaunchAuthorization(authenticated: true, drainInProgress: false, promptShowing: true))
            allowed = false
            #expect(!app.updaterShouldRelaunchApplication(sparkle))
            if abort {
                app.updater(sparkle, didAbortWithError: URLError(.timedOut))
            } else {
                app.updater(sparkle, didFinishUpdateCycleFor: .updates, error: nil)
            }
            app.observeManualPreparation(version: "0.9.0")
            #expect(app.relaunchMayStillOccur)
            #expect(!app.consumeRelaunchAuthorization(authenticated: true, drainInProgress: false, promptShowing: false))
            allowed = true
            #expect(app.updaterShouldRelaunchApplication(sparkle))
            #expect(prompts == 3)
            // Unlike a retry on the same driver, a new cycle needs its own will callback.
            #expect(!app.consumeRelaunchAuthorization(authenticated: true, drainInProgress: false, promptShowing: false))
            #expect(app.updaterShouldRelaunchApplication(sparkle))
            app.updaterWillRelaunchApplication(sparkle)
            #expect(app.consumeRelaunchAuthorization(authenticated: true, drainInProgress: false, promptShowing: false))
        }
    }

    @Test func senderIdentityRequiresValidAuditTokenAndMatchingCode() throws {
        // SwiftPM may execute tests inside its own testing helper with a loaded
        // test bundle. Use a standalone signed process as the positive identity.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sparkle-sender-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("sender.swift")
        let url = root.appendingPathComponent("sender")
        try """
            import Foundation
            import Darwin
            var token = audit_token_t()
            var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &token) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
                }
            }
            guard result == KERN_SUCCESS else { exit(1) }
            FileHandle.standardOutput.write(withUnsafeBytes(of: token) { Data($0) })
            _ = FileHandle.standardInput.readDataToEndOfFile()
            """.write(to: source, atomically: true, encoding: .utf8)

        for (executable, arguments) in [
            ("/usr/bin/xcrun", ["swiftc", source.path, "-o", url.path]),
            ("/usr/bin/codesign", ["--force", "--sign", "-", url.path]),
            ("/usr/bin/codesign", ["--verify", "--strict", url.path]),
        ] {
            let command = Process()
            command.executableURL = URL(filePath: executable)
            command.arguments = arguments
            try command.run()
            command.waitUntilExit()
            try #require(command.terminationStatus == 0, "Could not prepare signed sender fixture")
        }

        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = url
        process.standardInput = input
        process.standardOutput = output
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DYLD_") }
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
        }
        let received = try output.fileHandleForReading.read(upToCount: MemoryLayout<audit_token_t>.size)
        let tokenData = try #require(received)
        try #require(tokenData.count == MemoryLayout<audit_token_t>.size)
        let cached = root.appendingPathComponent("cached-sender")
        try FileManager.default.copyItem(at: url, to: cached)
        #expect(SparkleQuitSender.matchesHelper(token: tokenData, helperURL: url))
        #expect(SparkleQuitSender.matchesHelper(token: tokenData, helperURL: cached))
        #expect(!SparkleQuitSender.matchesHelper(token: tokenData, helperURL: URL(filePath: "/usr/bin/true")))
        #expect(!SparkleQuitSender.matchesHelper(token: tokenData, helperURL: URL(filePath: "/nonexistent")))
        #expect(!SparkleQuitSender.matchesHelper(token: Data(), helperURL: url))
        #expect(!SparkleQuitSender.matchesHelper(token: Data(repeating: 0, count: tokenData.count), helperURL: url))
        #expect(!SparkleQuitSender.isAuthenticated(nil, helperURL: url))
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication),
            targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        #expect(!SparkleQuitSender.isAuthenticated(event, helperURL: url))
    }

    @Test func approvalAndArmTransitionsAcrossAllStates() {
        let cases: [(UpdateRelaunchAuthorization, Bool, UpdateRelaunchAuthorization)] = [
            (.idle, false, .idle), (.idle, true, .approved),
            (.approved, false, .idle), (.approved, true, .approved),
            (.armed, false, .expired), (.armed, true, .armed),
            (.expired, false, .expired), (.expired, true, .armed),
        ]
        for (state, allowed, expected) in cases {
            for willCallback in [false, true] {
                var authorization = state
                authorization.beginPreflight()
                let pending: UpdateRelaunchAuthorization = switch state {
                case .idle, .approved: .idle
                case .armed, .expired: .expired
                }
                #expect(authorization == pending)
                let approval = authorization.approve(allowed)
                #expect(approval == allowed)
                #expect(authorization == expected)
                if willCallback { authorization.arm() }
                let armed = expected == .armed || (expected == .approved && willCallback)
                let consumed = authorization.consume(authenticated: true, drainInProgress: false, promptShowing: false)
                #expect(consumed == armed)
                let repeated = authorization.consume(authenticated: true, drainInProgress: false, promptShowing: false)
                #expect(!repeated)
            }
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
            promptKind: .none, relaunchAuthorized: authorization.consume(authenticated: true, drainInProgress: false, promptShowing: false))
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
