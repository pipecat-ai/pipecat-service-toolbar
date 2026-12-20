import Foundation

/// How the per-service "wanted running" flag changes on a lifecycle event. Every event kind
/// chooses two effects in one exhaustive switch (`rule`, no `default`, so a new kind must choose
/// both): one before app quit began and one after (`quitting`, which callers always pass).
///
/// API intents and terminal events from an API launch preserve membership in either mode.
/// For ordinary events before quit: (1) the phase newly entering `.failed` clears, whatever
/// the kind; otherwise the kind's effect: `stopRequested` / `removeRequested` clear, `ready` / `nativeBound` set when the
/// phase is newly `.running`, everything else keeps.
///
/// After quit began: the failure rule is off (a quit never changes the flag: not a `ready` the
/// drain still reads, nor a failure the shutdown causes) and only the user's own `stopRequested`
/// / `removeRequested` clear; every other kind keeps. `ServiceDriver` refuses `remove()` (and
/// every other new intent but Stop) once quitting, so in practice only a Stop reaches this with
/// `quitting`; the `removeRequested` row records what a Delete would mean there, not a second
/// gate. Which events can occur is the driver's; what each does to the flag is only this.
enum WantedTransition {
    /// What one event kind does to the flag.
    enum Effect: Equatable, Sendable {
        case keep, clear, setWhenNewlyRunning
        /// API origins outrank the ordinary rule that newly failed phases clear membership.
        case preserve
    }

    /// The kind's effect before quit began, and after.
    struct Rule: Equatable, Sendable {
        var normal: Effect
        var quitting: Effect
    }

    static func rule(_ kind: LifecycleEvent.Kind, apiStarted: Bool) -> Rule {
        switch kind {
        case .stopRequested, .removeRequested:
            Rule(normal: .clear, quitting: .clear)
        case .apiStartRequested, .apiStopRequested:
            Rule(normal: .preserve, quitting: .preserve)
        case .ready:
            apiStarted ? Rule(normal: .preserve, quitting: .preserve) : Rule(normal: .setWhenNewlyRunning, quitting: .keep)
        case .launchFailed, .exited:
            apiStarted ? Rule(normal: .preserve, quitting: .preserve) : Rule(normal: .keep, quitting: .keep)
        case .nativeBound:
            Rule(normal: .setWhenNewlyRunning, quitting: .keep)
        case .refreshRequested, .environmentRead, .refreshed, .environmentChanged, .installRequested,
            .cancelInstallRequested, .installStage, .installEnded, .appleSpeechInstallEnded, .startRequested,
            .portOwnerFound, .launched, .nativeLaunched, .nativeFailed, .supervisedError,
            .readyTimedOut, .shutdownRequested, .shutdownServers, .removalResumed, .removalFailed,
            .removalFinished, .dismissFailure, .externalFound, .externalLost, .startProbeResult, .tryItRequested:
            Rule(normal: .keep, quitting: .keep)
        }
    }

    static func next(
        wanted: Bool, kind: LifecycleEvent.Kind, before: ServicePhase, after: ServicePhase, quitting: Bool, apiStarted: Bool
    ) -> Bool {
        let rule = rule(kind, apiStarted: apiStarted)
        let effect = quitting ? rule.quitting : rule.normal
        if effect == .preserve { return wanted }
        if !quitting, case .failed = after {
            if case .failed = before {} else { return false }
        }
        switch effect {
        case .clear: return false
        case .keep, .preserve: return wanted
        case .setWhenNewlyRunning: return before != .running && after == .running ? true : wanted
        }
    }
}
