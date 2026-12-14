import Foundation

/// The app's own version, as the settings menu shows it.
///
/// `scripts/build_app.sh` writes `CFBundleShortVersionString` and `CFBundleVersion` from
/// `app-version.json`. A bare `swift run` binary has no bundle, so neither key exists.
public enum AppVersion {
    /// `Version 0.4.2 (475)`; `Version 0.4.2` without a build number; `Development build`
    /// when the bundle carries no version (blank counts as missing).
    public static func label(short: String?, build: String?) -> String {
        guard let short = clean(short) else { return "Development build" }
        guard let build = clean(build) else { return "Version \(short)" }
        return "Version \(short) (\(build))"
    }

    /// The running app's label.
    public static var current: String {
        let info = Bundle.main.infoDictionary
        return label(short: info?["CFBundleShortVersionString"] as? String, build: info?["CFBundleVersion"] as? String)
    }

    private static func clean(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
