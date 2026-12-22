import AppKit
import Combine
import CoreFoundation
import Sparkle

/// Sparkle's download preference schedules future work. A prepared installer has
/// its own lifecycle and survives changes to that preference.
enum StagedAppUpdate: Equatable {
    case none
    case ready(String)
    case skipping(String)

    mutating func finishSkip(succeeded: Bool) {
        guard case .skipping(let version) = self else { return }
        self = succeeded ? .none : .ready(version)
    }
}

/// The release bundle opts into Sparkle through signed Info.plist settings.
/// Unbundled runs, development builds and tester drops have no feed or key.
@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var automaticChecks = false
    @Published private(set) var automaticDownloads = false
    @Published private(set) var availableVersion: String?
    @Published private(set) var stagedUpdate: StagedAppUpdate = .none

    static func configured() -> AppUpdater? {
        guard isConfigured(Bundle.main.infoDictionary ?? [:]) else { return nil }
        return AppUpdater()
    }

    private override init() {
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

    func updater(
        _ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock: @escaping () -> Void
    ) -> Bool {
        stagedUpdate = .ready(item.displayVersionString)
        // Leave the updater free to resume the prepared installation in its
        // standard UI, where Skip This Version cancels the installer.
        return false
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        // A resumed Sparkle session is authoritative about whether the installer
        // is still staged. The standard user driver invokes this on the main thread.
        MainActor.assumeIsolated {
            stagedUpdate = state.stage == .installing ? .ready(update.displayVersionString) : .none
        }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        availableVersion = item.displayVersionString
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        availableVersion = nil
        stagedUpdate = .none
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        availableVersion = nil
    }

    func updater(
        _ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate item: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        if choice == .skip {
            availableVersion = nil
            if state.stage == .installing {
                stagedUpdate = .skipping(item.displayVersionString)
            }
        }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        stagedUpdate.finishSkip(succeeded: error == nil)
    }
}
