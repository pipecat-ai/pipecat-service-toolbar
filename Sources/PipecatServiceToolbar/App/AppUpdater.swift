import AppKit
import Combine
import CoreFoundation
import PipecatToolbarCore
#if !TOOLBAR_TESTER_BUILD
import Sparkle
import Security

/// Sparkle's download preference schedules future work. A prepared installer has
/// its own lifecycle and survives changes to that preference.
enum StagedAppUpdate: Equatable {
    case none
    case ready(String)
    case skipping(String)
    case skipUnconfirmed(String)
    case installRequested(String)
    case installerNotReported(String)

    mutating func requestInstall(version: String, prepared: Bool) {
        if prepared { self = .installRequested(version) }
    }

    mutating func finishSkip() {
        guard case .skipping(let version) = self else { return }
        self = .skipUnconfirmed(version)
    }

    mutating func observeInstallerNotReported(version: String? = nil) {
        switch self {
        case .none:
            if let version { self = .installerNotReported(version) }
        case .installerNotReported:
            break
        case .ready(let version), .installRequested(let version),
            .skipping(let version), .skipUnconfirmed(let version):
            self = .installerNotReported(version)
        }
    }

    mutating func observeUpdate(version: String, prepared: Bool) {
        if prepared {
            self = .ready(version)
        } else {
            observeInstallerNotReported()
        }
    }

    mutating func requestSkip(version: String, prepared: Bool) {
        if prepared { self = .skipping(version) }
    }
}

/// Approval belongs to one Sparkle relaunch attempt and is consumed by AppKit.
enum UpdateRelaunchAuthorization: Equatable {
    case idle
    case approved
    case armed
    // Sparkle has already been told to request termination, but this attempt's
    // approval is no longer usable. Its installer may still be active.
    case expired

    mutating func beginPreflight() {
        switch self {
        case .armed: self = .expired
        case .approved: self = .idle
        case .idle, .expired: break
        }
    }

    mutating func approve(_ allowed: Bool) -> Bool {
        switch self {
        case .idle, .approved:
            self = allowed ? .approved : .idle
        case .armed, .expired:
            self = allowed ? .armed : .expired
        }
        return allowed
    }

    mutating func arm() {
        if self == .approved { self = .armed }
    }

    mutating func consume(authenticated: Bool, drainInProgress: Bool, promptShowing: Bool, systemQuit: Bool = false) -> Bool {
        guard authenticated else { return false }
        switch self {
        case .idle, .expired:
            return false
        case .approved:
            self = .idle
            return false
        case .armed:
            self = .expired
            return !drainInProgress && !promptShowing && !systemQuit
        }
    }
}

@objc(ToolbarUpdateUserDriver)
@MainActor
final class ToolbarUpdateUserDriver: SPUStandardUserDriver {
    var preparationCompleted: ((String) -> Void)?
    private var displayedVersion: String?

    override func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        displayedVersion = appcastItem.displayVersionString
        super.showUpdateFound(with: appcastItem, state: state, reply: reply)
    }

    override func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if let displayedVersion { preparationCompleted?(displayedVersion) }
        super.showReady(toInstallAndRelaunch: reply)
    }

    override func dismissUpdateInstallation() {
        displayedVersion = nil
        super.dismissUpdateInstallation()
    }
}

@MainActor
enum SparkleQuitSender {
    static func isAuthenticated(_ event: NSAppleEventDescriptor?, helperURL: URL?) -> Bool {
        guard let event, event.eventClass == AEEventClass(kCoreEventClass),
            event.eventID == AEEventID(kAEQuitApplication),
            let descriptor = event.attributeDescriptor(forKeyword: AEKeyword(keyActualSenderAuditToken))
                ?? event.attributeDescriptor(forKeyword: AEKeyword(keySenderAuditTokenAttr)),
            descriptor.descriptorType == DescType(typeAuditToken), let helperURL
        else { return false }
        return matchesHelper(token: descriptor.data, helperURL: helperURL)
    }

    static func matchesHelper(token: Data, helperURL: URL) -> Bool {
        guard token.count == MemoryLayout<audit_token_t>.size else { return false }
        var helper: SecStaticCode?
        var requirement: SecRequirement?
        var sender: SecCode?
        // Sparkle runs a cached copy of Updater.app. Its code requirement
        // identifies the signed helper independently of the cache path.
        guard SecStaticCodeCreateWithPath(helperURL as CFURL, [], &helper) == errSecSuccess,
            let helper,
            SecCodeCopyDesignatedRequirement(helper, [], &requirement) == errSecSuccess,
            let requirement,
            SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: token] as CFDictionary, [], &sender) == errSecSuccess,
            let sender
        else { return false }
        return SecCodeCheckValidity(sender, [], requirement) == errSecSuccess
    }
}

/// The release bundle opts into Sparkle through signed Info.plist settings.
/// Unbundled runs, development builds and tester drops have no feed or key.
@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    private let feedURL: String
    private let authorizeRelaunch: @MainActor () -> Bool
    private var relaunchAuthorization: UpdateRelaunchAuthorization = .idle
    private lazy var driver: ToolbarUpdateUserDriver = {
        let driver = ToolbarUpdateUserDriver(hostBundle: .main, delegate: self)
        driver.preparationCompleted = { [weak self] version in
            self?.observeManualPreparation(version: version)
        }
        return driver
    }()
    private lazy var updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var automaticChecks = false
    @Published private(set) var automaticDownloads = false
    @Published private(set) var availableVersion: String?
    @Published private(set) var stagedUpdate: StagedAppUpdate = .none
    // An aborted cycle does not acknowledge cancellation of an earlier stage-two request.
    @Published private(set) var relaunchMayStillOccur = false

    static func configured(authorizeRelaunch: @escaping @MainActor () -> Bool) -> AppUpdater? {
        let info = Bundle.main.infoDictionary ?? [:]
        guard isConfigured(info), let feedURL = info["SUFeedURL"] as? String else { return nil }
        let appUpdater = AppUpdater(feedURL: feedURL, authorizeRelaunch: authorizeRelaunch)
        do {
            try appUpdater.updater.start()
        } catch {
            Log.app.error("Updater failed to start: \(error.localizedDescription, privacy: .public)")
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                let alert = NSAlert()
                alert.messageText = "Unable to Check for Updates"
                alert.informativeText = "The updater failed to start. Verify you have the latest version of Pipecat Service Toolbar and contact the developer if the issue persists. Check the Console logs for more information."
                alert.runModal()
            }
            return nil
        }
        appUpdater.observePreferences()
        return appUpdater
    }

    init(feedURL: String, authorizeRelaunch: @escaping @MainActor () -> Bool) {
        self.feedURL = feedURL
        self.authorizeRelaunch = authorizeRelaunch
        super.init()
    }

    private func observePreferences() {
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
        updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automaticChecks)
        updater.publisher(for: \.automaticallyDownloadsUpdates).assign(to: &$automaticDownloads)
    }

    /// Require the full release trust configuration before starting any network
    /// activity. Sparkle verifies the archive, feed and replacement bundle.
    static func isConfigured(_ info: [String: Any], environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard (environment[PreferencesDomain.suiteVariable] ?? "").isEmpty,
            let feed = info["SUFeedURL"] as? String,
            let url = URL(string: feed), url.scheme == "https", url.host != nil,
            let key = info["SUPublicEDKey"] as? String,
            Data(base64Encoded: key)?.count == 32,
            let expiration = info["SUSignedFeedFailureExpirationInterval"] as? NSNumber,
            CFGetTypeID(expiration) != CFBooleanGetTypeID(), expiration.doubleValue == 0
        else { return false }
        return info["SURequireSignedFeed"] as? Bool == true
            && info["SURequireFeedBundleIdentifier"] as? Bool == true
            && info["SUVerifyUpdateBeforeExtraction"] as? Bool == true
            && info["SUAllowsPackageUpdates"] as? Bool == false
            && info["SUAllowsKeyRotationBeforeExtraction"] as? Bool == false
    }

    // Sparkle otherwise prefers a persisted SUFeedURL to the signed bundle.
    func feedURLString(for updater: SPUUpdater) -> String? {
        feedURL
    }

    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        NSApp.activate()
        updater.checkForUpdates()
    }

    func setAutomaticChecks(_ enabled: Bool) {
        updater.automaticallyChecksForUpdates = enabled
    }

    func setAutomaticDownloads(_ enabled: Bool) {
        // This setting affects future downloads. A prepared installer is still
        // scheduled for quit; review and skip it through Sparkle's update alert.
        updater.automaticallyDownloadsUpdates = enabled
    }

    func isSparkleQuit(_ event: NSAppleEventDescriptor?) -> Bool {
        SparkleQuitSender.isAuthenticated(event, helperURL: Bundle.main.privateFrameworksURL?
            .appendingPathComponent("Sparkle.framework/Versions/Current/Updater.app"))
    }

    func consumeRelaunchAuthorization(authenticated: Bool, drainInProgress: Bool, promptShowing: Bool, systemQuit: Bool = false) -> Bool {
        relaunchAuthorization.consume(
            authenticated: authenticated, drainInProgress: drainInProgress, promptShowing: promptShowing, systemQuit: systemQuit)
    }

    func observeManualPreparation(version: String) {
        availableVersion = version
        stagedUpdate.observeUpdate(version: version, prepared: true)
    }

    func updater(
        _ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock: @escaping () -> Void
    ) -> Bool {
        stagedUpdate = .ready(item.displayVersionString)
        // Leave the updater free to resume the prepared installation in its
        // standard UI, where Skip This Version requests installer cancellation.
        return false
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        // A negative installer probe can also mean timeout. The standard user
        // driver invokes this on the main thread.
        MainActor.assumeIsolated {
            availableVersion = update.displayVersionString
            stagedUpdate.observeUpdate(version: update.displayVersionString, prepared: state.stage == .installing)
        }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        availableVersion = item.displayVersionString
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        availableVersion = nil
        stagedUpdate.observeInstallerNotReported()
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        relaunchAuthorization = .idle
        availableVersion = nil
        stagedUpdate.observeInstallerNotReported()
    }

    func updater(
        _ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate item: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        if choice == .skip {
            availableVersion = nil
            stagedUpdate.requestSkip(version: item.displayVersionString, prepared: state.stage == .installing)
        }
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        // Sparkle 2.11.0 repeats this callback on retry but sends will-relaunch
        // only once per installer driver. Expire any outstanding approval before
        // entering the modal prompt, where a delayed quit event can arrive.
        relaunchAuthorization.beginPreflight()
        let allowed = authorizeRelaunch()
        let approved = relaunchAuthorization.approve(allowed)
        if !approved { stagedUpdate.observeInstallerNotReported(version: availableVersion) }
        return approved
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        relaunchMayStillOccur = true
        relaunchAuthorization.arm()
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        stagedUpdate.requestInstall(version: item.displayVersionString, prepared: true)
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        relaunchAuthorization = .idle
        // The session can finish before the installer receives cancellation.
        stagedUpdate.finishSkip()
    }
}
#else
@MainActor
final class AppUpdater {
    static func configured(authorizeRelaunch: @escaping @MainActor () -> Bool) -> AppUpdater? { nil }
    func isSparkleQuit(_ event: NSAppleEventDescriptor?) -> Bool { false }
    func consumeRelaunchAuthorization(authenticated: Bool, drainInProgress: Bool, promptShowing: Bool, systemQuit: Bool = false) -> Bool { false }
}
#endif
