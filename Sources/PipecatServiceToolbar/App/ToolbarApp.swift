import AppKit
import PipecatToolbarCore
import SwiftUI

/// Entry point. `--render-icon <dir>` writes the app icon as an `.iconset` and
/// exits without starting the UI (used by `build_app.sh`).
@main
@MainActor
enum Main {
    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--render-icon"), i + 1 < args.count {
            do {
                try AppIconRenderer.writeIconset(to: URL(filePath: args[i + 1]))
            } catch {
                FileHandle.standardError.write(Data("render-icon failed: \(error)\n".utf8))
                exit(1)
            }
            return
        }
        #if DEBUG
            if DebugTools.runIfRequested() {
                dispatchMain()
            }
        #endif
        PipecatServiceToolbarApp.main()
    }
}

struct PipecatServiceToolbarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            PanelView()
                .environment(delegate.model)
        } label: {
            MenuBarIcon(model: delegate.model)
        }
        .menuBarExtraStyle(.window)
    }
}

struct MenuBarIcon: View {
    let model: AppModel

    var body: some View {
        Image(nsImage: MenuBarArt.image(for: model.menuBarBadge))
            .accessibilityLabel("Pipecat Service Toolbar")
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var quitInteraction = QuitInteractionState()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // No Dock icon. The bundle sets LSUIElement; this covers `swift run`.
        NSApp.setActivationPolicy(.accessory)
        #if DEBUG
            if Snapshots.renderIfRequested() {
                exit(0)
            }
        #endif

        if let id = Bundle.main.bundleIdentifier,
            NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1
        {
            let alert = NSAlert()
            alert.messageText = "Pipecat Service Toolbar is already running"
            alert.informativeText = "Use the Pipecat icon in the menu bar."
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { [weak self, model] _ in
            // The observer runs on the main queue: in this turn, set the flag (a terminate handled
            // next can't miss it) and begin the quit (every driver's `quitting`, so a callback
            // already queued can't move the wanted set). The shutdown task runs on its own; a
            // later terminate waits for it.
            MainActor.assumeIsolated {
                self?.quitInteraction.powerOffSeen = true
                model.beginShutdown()
                self?.dismissUpdatePrompt()
            }
        }
        if let path = ModelAPISocket.launchPath() {
            do {
                try model.startModelAPI(path: path)
            } catch {
                Log.app.error("Model API setup failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        model.bootstrap()
        model.updater = AppUpdater.configured { [weak self] in
            self?.confirmUpdateRelaunch() ?? false
        }
    }

    private var updateRelaunchAlert: NSAlert?

    /// The four-character quit reason of the Apple Event being handled, nil without one
    /// (a menu Quit has no event: user-initiated).
    private static func currentQuitReason() -> UInt32? {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
            let attr = event.attributeDescriptor(forKeyword: AEKeyword(QuitReason.attributeKeyword))
        else { return nil }
        return attr.enumCodeValue
    }

    /// A user quit with clients connected asks first; a system log out, restart or shut down
    /// never does. Quit otherwise runs the shutdown: even with nothing running, a cache probe
    /// or the bootstrap's build may be (`AppLifecycle`).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let reason = Self.currentQuitReason()
        let reasonText = QuitReason.text(reason)
        let systemQuit = QuitReason.isSystemQuit(code: reason, powerOffSeen: quitInteraction.powerOffSeen)
        let sparkleQuit = model.updater?.isSparkleQuit(NSAppleEventManager.shared().currentAppleEvent) ?? false
        let relaunchAuthorized = model.updater?.consumeRelaunchAuthorization(
            authenticated: sparkleQuit, drainInProgress: quitInteraction.terminateReplyPending,
            promptShowing: quitInteraction.promptKind != .none, systemQuit: systemQuit) ?? false
        let decision = QuitGuardPolicy.decide(
            counts: { clientCounts() }, systemQuit: systemQuit, drainInProgress: quitInteraction.terminateReplyPending,
            promptKind: quitInteraction.promptKind, relaunchAuthorized: relaunchAuthorized, sparkleQuit: sparkleQuit)
        Log.app.info(
            "terminate: \(String(describing: decision), privacy: .public) (reason \(reasonText, privacy: .public), system \(systemQuit, privacy: .public))"
        )
        switch decision {
        case .proceedNow:
            return .terminateNow
        case .cancel:
            return .terminateCancel
        case .confirm(let prompt):
            guard confirmQuit(title: prompt.title, information: prompt.informativeText, action: "Quit anyway", kind: .ordinaryQuit) else {
                Log.app.info("terminate: cancelled at the prompt")
                return .terminateCancel
            }
            return beginDrain()
        case .proceedAfterShutdown:
            return beginDrain()
        case .dismissUpdatePromptAndProceedAfterShutdown:
            let reply = beginDrain()
            dismissUpdatePrompt()
            return reply
        }
    }

    private func confirmUpdateRelaunch() -> Bool {
        guard quitInteraction.canBeginUpdatePreflight else { return false }
        let decision = QuitGuardPolicy.decide(
            counts: { clientCounts() }, systemQuit: false, drainInProgress: false, promptKind: .none)
        let approved: Bool
        switch decision {
        case .confirm(let prompt):
            approved = confirmQuit(title: prompt.title, information: prompt.informativeText, action: "Install and Relaunch", kind: .updateRelaunch)
        case .proceedAfterShutdown:
            approved = confirmQuit(
                title: "Install update and relaunch?",
                information: "The toolbar will stop its running services and restart. Clients connecting before the restart may be disconnected.",
                action: "Install and Relaunch", kind: .updateRelaunch)
        default:
            return false
        }
        return approved && quitInteraction.canBeginUpdatePreflight
    }

    private func dismissUpdatePrompt() {
        if quitInteraction.shouldDismissUpdatePrompt, let alert = updateRelaunchAlert, NSApp.modalWindow === alert.window {
            NSApp.abortModal()
        }
    }

    private func confirmQuit(title: String, information: String, action: String, kind: QuitPromptKind) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = information
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: action)
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[1].keyEquivalent = ""
        quitInteraction.promptKind = kind
        if kind == .updateRelaunch { updateRelaunchAlert = alert }
        defer {
            updateRelaunchAlert = nil
            quitInteraction.promptKind = .none
        }
        NSApp.activate()
        if quitInteraction.shouldDismissUpdatePrompt { return false }
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Connected clients per owned service, one bounded lsof for every owned port; a port the
    /// probe did not report is unknown (`QuitGuardPolicy.counts` owns the pipeline).
    private func clientCounts() -> [Service: ClientCount] {
        let appPid = ProcessInfo.processInfo.processIdentifier
        return QuitGuardPolicy.counts(
            ports: model.ownedPorts, probe: { PortProbe.clientCounts(ports: $0, appPid: appPid) })
    }

    /// The quit is accepted: begin it in this turn (before `.terminateLater` returns and any
    /// queued main-actor job runs), then reply once the shared shutdown ends. Only the accepted
    /// arms call it; a Cancel never begins the quit.
    private func beginDrain() -> NSApplication.TerminateReply {
        quitInteraction.terminateReplyPending = true
        model.beginShutdown()
        Task {
            await model.shutdownAll()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
