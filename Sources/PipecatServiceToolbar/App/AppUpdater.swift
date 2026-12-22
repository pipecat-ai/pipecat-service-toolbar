import AppKit
import Combine
import CoreFoundation
#if !TOOLBAR_TESTER_BUILD
import Sparkle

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

    mutating func approve(_ allowed: Bool) -> Bool {
        self = allowed ? .approved : .idle
        return allowed
    }

    mutating func arm() {
        if self == .approved { self = .armed }
    }

    mutating func consume() -> Bool {
        guard self == .armed else { return false }
        self = .idle
        return true
    }
}

/// The release bundle opts into Sparkle through signed Info.plist settings.
/// Unbundled runs, development builds and tester drops have no feed or key.
@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    private let authorizeRelaunch: @MainActor () -> Bool
    private var relaunchAuthorization: UpdateRelaunchAuthorization = .idle
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var automaticChecks = false
    @Published private(set) var automaticDownloads = false
    @Published private(set) var availableVersion: String?
    @Published private(set) var stagedUpdate: StagedAppUpdate = .none

    static func configured(authorizeRelaunch: @escaping @MainActor () -> Bool) -> AppUpdater? {
        guard isConfigured(Bundle.main.infoDictionary ?? [:]) else { return nil }
        return AppUpdater(authorizeRelaunch: authorizeRelaunch)
    }

    private init(authorizeRelaunch: @escaping @MainActor () -> Bool) {
        self.authorizeRelaunch = authorizeRelaunch
        super.init()
        controller.startUpdater()
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
        updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automaticChecks)
        updater.publisher(for: \.automaticallyDownloadsUpdates).assign(to: &$automaticDownloads)
    }

    /// Require the full release trust configuration before starting any network
    /// activity. Sparkle verifies the archive, feed and replacement bundle.
    static func isConfigured(_ info: [String: Any]) -> Bool {
        guard let feed = info["SUFeedURL"] as? String,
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

    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        NSApp.activate()
        controller.checkForUpdates(nil)
    }

    func setAutomaticChecks(_ enabled: Bool) {
        controller.updater.automaticallyChecksForUpdates = enabled
    }

    func setAutomaticDownloads(_ enabled: Bool) {
        // This setting affects future downloads. A prepared installer is still
        // scheduled for quit; review and skip it through Sparkle's update alert.
        controller.updater.automaticallyDownloadsUpdates = enabled
    }

    func consumeRelaunchAuthorization() -> Bool {
        relaunchAuthorization.consume()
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
        // Sparkle 2.11.0 consults this before sending its stage-two relaunch
        // request. Returning false aborts the session without arming relaunch.
        let allowed = authorizeRelaunch()
        let approved = relaunchAuthorization.approve(allowed)
        if !approved { stagedUpdate.observeInstallerNotReported(version: availableVersion) }
        return approved
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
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
    func consumeRelaunchAuthorization() -> Bool { false }
}
#endif
