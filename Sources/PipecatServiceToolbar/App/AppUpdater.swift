import AppKit
import Combine
import CoreFoundation
import Sparkle

/// The release bundle opts into Sparkle through signed Info.plist settings.
/// Unbundled runs, development builds and tester drops have no feed or key.
@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate {
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var automaticChecks = false
    @Published private(set) var automaticInstallation = false
    @Published private(set) var availableVersion: String?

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
        updater.publisher(for: \.automaticallyDownloadsUpdates).assign(to: &$automaticInstallation)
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

    func setAutomaticInstallation(_ enabled: Bool) {
        // Sparkle downloads in the background and installs on normal quit.
        // Explicit Install & Relaunch uses the existing AppKit quit handshake.
        controller.updater.automaticallyDownloadsUpdates = enabled
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        availableVersion = item.displayVersionString
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        availableVersion = nil
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        availableVersion = nil
    }

    func updater(
        _ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate item: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        if choice == .skip { availableVersion = nil }
    }
}
