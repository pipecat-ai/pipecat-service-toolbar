# In-app Software Updates

**Status**: In Review
**Component**: distribution
**Plan format**: 2
**Branch**: feature/app-auto-update
**Created**: 2026-12-21
**Completed**: YYYY-MM-DD (fill when done)

## Objective

Allow an installed, Developer ID signed Toolbar to discover, authenticate, download and install newer public releases. Preserve the existing model environments, settings and graceful service shutdown.

## Context

- The app is a Swift 6 executable package targeting macOS 15, packaged by `scripts/build_app.sh` and notarized by `scripts/package_dmg.sh`. `app-version.json` currently records 0.7.0, build 479; the script maps these to the bundle's two version keys.
- `ToolbarApp.swift` owns the AppKit terminate handshake, including the connected-client prompt and asynchronous shutdown. `AppModel.swift` restores the wanted set on launch. `AppPaths.swift` puts environments and models outside the app bundle.
- The Settings gear menu is implemented in `PanelView.swift`. Current public releases are immutable GitHub releases with a versioned DMG and checksum; the self-signed tester channel is independent.
- The original distribution plan deferred in-app updates. See [distribution](20261117-feature-app-distribution.md) and [notarization](20261123-feature-notarized-dmg.md).

## Requirements

- Pin Sparkle 2.11.0 (current production release at planning time), bundle and sign it for the existing CLI build. Retain the existing bundle ID, Developer ID, build numbering and server pin rules.
- Support automatic update checks by default, a manual Check for Updates action, an Update Available menu label, Sparkle's release-note/installation UI and user-controlled automatic checks and future downloads. Automatically prepared updates can install on a normal quit. Sparkle's Skip This Version requests cancellation, whose completion is unconfirmed. Surface pending installation independently of future downloads and retain uncertainty when an installer probe or check fails.
- All update-triggered termination must use the existing shutdown handshake. Before Sparkle arms a relaunch, ask for confirmation including the existing connected-client assessment. Declining the initial prompt leaves the relaunch unarmed. Every retry expires the previous local approval before fresh confirmation, even if the original quit never arrived. After a prior stage-two request, retain the warning that an external relaunch may still occur. No model deletion, environment reset, pin movement or version bump in this feature PR.
- Only configured Developer ID release bundles enable the updater. Development, self-signed tester and unbundled test/icon processes must not check the production feed.
- Use the stable HTTPS appcast URL on the repository's GitHub Pages site, a pinned public Ed25519 key, signed appcast and signed archive, with package-based updates and signed-feed failure expiration disabled. Publish only final notarized stable immutable release DMGs after verifying the published byte checksum and the signed app's embedded and linked Sparkle framework. Keep signing private material in the maintainer's Keychain and team backup; commit only public data. The first updater-enabled version is installed manually.
- Builds, publisher and Pages require the original first-parent public-key revision and full Git history. Key rotation requires an explicit migration plan before changing that trust root.

## Implementation Checklist

### Phase 1: Framework and client

- Add the pinned SwiftPM dependency and embed the framework preserving links, sign nested code inside-out, verify runpaths and release signatures. Apply release-only feed configuration before signing.
- Own a single standard updater in the AppDelegate, expose manual checks and persisted Sparkle preferences in the gear menu. Delegate automatic installations to normal quit, and preserve the existing termination path. No automatic force quit.
- Exercise an updater-enabled test bundle with the release configuration, and confirm development bundles launch without checks.

### Phase 2: Publication

- Provide maintainer tooling to produce a signed appcast from a published, verified versioned DMG using Sparkle's pinned tools. Publish the appcast separately from immutable GitHub release assets via the GitHub Pages workflow. Only public feed files enter Pages.
- Document key initialization/backup, first release, publishing order and two-build acceptance test. Verify failure cases for wrong release, missing/notarization-invalid asset and invalid key/feed configuration.

### Phase 3: Verify and document

- Run formatting/lint, Python and Swift suites, `just app-build`; inspect linked embedded framework and verify signature on the assembled app. Document user-facing behavior and release process.
- Test an update between two separately installed temporary app bundles, with and without clients, before publishing the first enabled release. Test bad signatures and no network. Never replace the real installed app for testing.

## Technical Specifications

- `Package.swift` and `Package.resolved` pin the framework; `scripts/build_app.sh`, `scripts/Info.plist`, `scripts/verify_release_signature.sh` own assembly and code signing. The upstream SwiftPM artifact is checksum verified and contains the release tools.
- `Sources/PipecatServiceToolbar/App/` owns the updater and launch/quit lifecycle; `Sources/PipecatServiceToolbar/State/AppModel.swift` exposes the optional updater to the SwiftUI view hierarchy; `PanelView.swift` renders its settings. Sparkle owns its preference persistence and verification.
- A static feed in `updates/` and a Pages workflow publish signed metadata. Appcast enclosure URLs name immutable GitHub release assets. Build numbers are compared using Sparkle's version rules, with human display versions from the existing bundle keys.

### Integration Seams

| Owner | Contract |
|---|---|
| AppDelegate | Single updater for configured release bundles; termination always goes through existing drain |
| Sparkle | Verify signatures, check/download/update UI, install app bundle on quit or explicit relaunch |
| Release maintainer | Sign final notarized, published asset and feed using dedicated key; preserve monotonic build numbers |
| Pages | Serve appcast bytes unchanged at stable HTTPS URL |

## Architecture & Call Flow

```mermaid
graph LR
  R[Notarized release DMG] --> G[GitHub Releases]
  R --> S[Sparkle signing tools]
  S --> P[GitHub Pages appcast]
  P --> T[Toolbar updater]
  G --> T
  T --> Q[AppKit graceful quit]
  Q --> I[Sparkle installer]
  I --> A[Updated Toolbar]
```

```mermaid
sequenceDiagram
  participant T as Toolbar
  participant P as Pages
  participant G as GitHub Releases
  participant I as Sparkle installer
  T->>P: Check signed appcast
  P-->>T: Newer build and signed enclosure
  T->>G: Download DMG
  G-->>T: Notarized signed archive
  T->>T: Verify and show update or wait for quit
  T->>T: Graceful termination, persist wanted services
  T->>I: App exited
  I->>I: Replace application bundle
  I-->>T: Relaunch if requested
```

| Step | Trigger | Enters context | Cleared/persisted | Turn boundary |
|---|---|---|---|---|
| Check | Scheduler or gear menu | Signed feed | Sparkle preferences | App stays running |
| Download | User approves or opts in | Archive bytes | Sparkle staging | App stays running |
| Quit | User quits or requests relaunch | Existing client assessment | Wanted set and caches persist | App terminates after drain |
| Install | App exits | Verified archive | App bundle replaced | New process on relaunch |

## Review Focus

- [Sparkle setup](https://sparkle-project.org/documentation/), [publishing](https://sparkle-project.org/documentation/publishing/), and [updater delegate](https://sparkle-project.org/documentation/api-reference/Protocols/SPUUpdaterDelegate.html).
- Nested framework signing, runtime loader paths for CLI builds and development tests, and feed signing/key continuity.
- Automatic installation must never bypass the quit guard, and appcast publishing must never advertise a rehearsal, draft, tester, or mutable asset.

## Testing Notes

Targeted updater configuration and release-tool tests. Existing shutdown and restore tests remain authoritative for the AppKit lifecycle. A real two-build signed update on a temporary install is a release acceptance gate.

## Acceptance Criteria

- Configured release app can check, show notes, and update using a signed feed and verified DMG. Unconfigured dev builds perform no update check.
- Automatic install waits for ordinary quit; manual relaunch asks about existing connected clients and drains safely. Models and preferences survive the replacement.
- Release tooling fails closed on invalid inputs and produces a deployable signed feed after publication. Published update activation is verified separately from code integration.
- Full applicable local tests and build pass, with any environment-blocked steps recorded explicitly.

## Progress

- [x] Framework and client
- [x] Publication tooling and deployment workflow
- [x] Verification and documentation of implementation
- [x] Manual signed two-build upgrade and running replacement on an isolated macOS login
- [x] VM acceptance of automatic installation, staged skip, initial relaunch refusal, delayed retry, service restoration, and invalid/offline payloads
- [x] VM system logout and downloaded model-cache preservation across signed update
- [x] Nested termination during an outstanding AppKit reply on macOS 27.2.1
- [ ] Deferred follow-up PR: repeat the nested termination reproduction on macOS 15 when a suitable Mac is available (release may proceed)
- [ ] First updater-enabled stable release and production feed publication

## Findings

- Review fixes: require numeric zero for signed-feed failure expiration at assembly, runtime and publication; require GitHub's explicit immutable release flag; show prepared updates independently of automatic download preferences and resume Sparkle's skip dialog; retry DMG detach up to three times before forcing the read-only volume to detach.
- Sparkle 2.11.0 requires `SUVerifyUpdateBeforeExtraction` with signed feeds. The bundle also requires the signed feed's bundle identifier and disables package updates and key rotation before extraction.
- The release framework, updater helper app and Autoupdate executable are signed inside-out. The Developer ID build keeps library validation. Only development builds whose signature lacks a team identifier receive the library-validation exception needed to load the framework.
- The dedicated Keychain signing key was generated with maintainer approval. Its public key matches `updates/public-key.txt`. On 2026-12-23, GitHub Pages was configured with GitHub Actions as its source and HTTPS enforced, and the maintainer confirmed the private-key backup in the approved team password manager. The temporary export was removed after confirmation.
- The first appcast must be generated after the next stable release is published; the feature branch does not bump the app version or publish a release.

## Issues & Solutions

- Hosted Xcode 26.3 (Swift 6.2.4) crashed during IR generation of the update menu's Bool binding setter reabstraction thunk. Both actor-isolated setter method references now use explicit closures, matching the existing gear menu bindings. All three hosted CI jobs passed on `1df7f91`.
- The 2026-12-23 hosted macOS 15 run compiled successfully but terminated with signal 11 on entry to `manualPreparationHasAnObservingStandardDriver`. The revised test initializes the actual observing driver and checks the Objective-C methods declared by its class, preserving coverage of both overrides while avoiding the previous runtime-name lookup and opaque method-pointer comparison. The hosted rerun passed that test and continued through 628 Swift tests; its only failure was the sender-identity test's positive check against the toolchain's `swiftpm-testing-helper`. The positive fixture now runs a standalone ad-hoc signed executable, checks its audit token against both the original and a separate copy of the signed code, and retains rejection of a mismatched executable and malformed tokens.

## Final Results

- Initial Swift test suite: 612 tests passed across 62 suites, including the staged-update skip state and the exported Sparkle delegate selectors.
- Initial Python suite: 846 passed, 3 skipped. Focused signing/appcast tests: 106 passed. Ruff formatting and lint passed. Mutable/missing immutability metadata, nonzero and nonnumeric feed expiration, and repeated busy-detach failures are covered.
- Development app build passed; Developer ID release build and its nested signatures were independently verified. The release plist contains the committed public key, required signed-feed policy and numeric zero failure expiration, and the packaged executable loaded the framework. GitHub reports repository release immutability enabled.
- The pinned Sparkle tools produced a signed appcast for a temporary DMG with an ephemeral test key. Both the DMG and appcast signatures verified; modifying the signed release notes caused verification to fail. That initial fixture was never installed or published.
- 2026-12-22 — the review fixes at `0dbc38b` passed full local CI (1,031 Python tests, 3 skipped; 628 Swift tests; Ruff and app build), plus tester-mode validation.
- 2026-12-22 — the isolated standard-user manual upgrade from notarized fixture 0.0.9 (build 9) to 0.0.10 (build 10) succeeded. The update-available and ready-to-install screenshots were captured locally. The running replacement reported build 10, matched the signed update executable byte for byte, and passed nested signature and stapled ticket verification.
- 2026-12-22 — UTM macOS 26.6.2 (Apple Silicon) repeated the signed build 9 → 10 upgrade from `0dbc38b` with a guest-local HTTPS origin and independent test key. The automatically prepared update remained visibly pending after disabling future downloads. Ordinary Quit installed build 10 without relaunch, preserved the disabled preference, and passed executable comparison, nested code verification, and stapled ticket validation. In a separate run, Review Update → Skip This Version showed the unconfirmed cancellation warning; Quit left build 9 installed with no installer process.
- With the real Tone listener on TCP 8665, the connected-client relaunch prompt reported one client. Cancel preserved the running app and service; an independently approved retry installed build 10, restored the existing Tone environment and wanted service, and the client reconnected. The replacement retained the automatic-check/download and restore preferences. A separate run declining initial relaunch followed by confirmed ordinary Quit installed the pending update without restarting the app or listener. Tone has no model weights, so this verifies reuse of its installed environment.
- A temporarily suspended guest-only installer produced the previously approved, unresolved relaunch state. An ordinary quit prompt stayed visible when the installer resumed. After dismissing it, retry with two actual clients requested fresh approval for two clients; declining retained the historical relaunch warning. Separately approving a further retry logged `proceedAfterShutdown`, replaced the bundle with verified build 10, and restored Tone and both client connections. The guest termination log did not establish delivery/refusal of the authenticated quit during the ordinary prompt, so the precise collision remains outstanding in real-app acceptance.
- An unavailable HTTPS origin, a modified title in the signed appcast, and a one-byte modification of the signed DMG each produced the expected Sparkle error. Build 9 remained running, with its nested signatures valid and no installer process. Restoring the original feed and DMG made the next manual update succeed.
- Installed Moonshine alongside Tone in build 9, started both services, and recorded a model-cache manifest of 10 files totaling 270,972,053 bytes, including each path, size, modification time and SHA-256 hash. With two clients connected to Tone, macOS Log Out completed while the update's connected-client approval dialog was open. After login, build 9 remained valid, the Toolbar and installer were stopped, both listener ports were closed, and the cache manifest was identical. The persisted unified log did not retain the system-quit delegate decision.
- After login, manually opening build 9 restored Tone and Moonshine. A subsequent signed upgrade installed and relaunched build 10 with both listener ports restored (8665 and 9965). All model-cache paths, hashes, sizes and modification times remained identical. Repeated short and longer installer delays also recovered to verified build 10, with the longer attempt preserving the ordinary quit prompt and requiring fresh retry approval. The log did not establish the precise authenticated-quit collision. The focused updater, quit-policy and quit-reason regression suite passed all 48 tests.
- 2026-12-22 — review raised the possibility of an authenticated Sparkle quit returning `.terminateCancel` during an outstanding `.terminateLater` reply, stranding the original drain (`QuitGuardPolicy.swift:82`). A minimal AppKit app on macOS 27.2.1 (26B131) returned `.terminateLater` and scheduled `reply(toApplicationShouldTerminate: true)` two seconds later. The maintainer's reproduction and an independent rerun confirmed the following outcomes:

  | Second termination request during the drain | Delegate re-entered? | Result |
  |---|---|---|
  | External `kAEQuitApplication` Apple event | No | Original reply completed and the test process exited at 2.38 s |
  | External `NSRunningApplication.terminate()` | No | Returned `true`, original reply completed, process exited at 2.38 s |
  | Internal repeated `NSApp.terminate(nil)` | No | Process exited immediately at 0.70 s, before the scheduled reply |

  The pinned Sparkle 2.11.0 `sendTerminationSignal` implementation calls `NSRunningApplication.terminate()` and documents that it sends an Apple quit event ([source at the pinned revision](https://github.com/sparkle-project/Sparkle/blob/bef2743ccad93e1c04e70c44cd80252d90d2637f/Sparkle/InstallerProgress/InstallerProgressAppController.m#L375-L383)). The external request did not reach the delegate's nested-cancel arm. The in-process repeat exited before the original reply, consistent with the intended repeat-quit behavior. Retain the existing defensive quit-policy arms pending minimum-version verification. The portable reproduction and host log are in the ignored `dist/update-acceptance/0dbc38b/termination-repro/` directory. Copy its Swift sources and `run.py` into an isolated macOS 15 VM and run `python3 run.py` with Xcode command-line tools installed. Verify that the external requests preserve the original reply, the internal repeat exits, and no second delegate invocation occurs.
- The nested-drain result is specific to macOS 27.2.1. The existing macOS 26.6.2 guest did not establish exact authenticated-quit delivery/refusal during an ordinary confirmation prompt, a different interleaving covered by focused delegate and quit-policy regressions. The remaining direct nested-drain acceptance check is macOS 15. Production feed publication remains a release acceptance gate. No version or server pin changed.
- 2026-12-23 — maintainer accepted the residual compatibility risk and deferred the macOS 15 nested-drain test to a separate follow-up PR when a suitable Mac is available. The current release can proceed based on the existing macOS 26.6.2 signed-update acceptance, macOS 27.2.1 targeted reproduction and focused regressions. AppKit behavior during the outstanding reply remains unverified on macOS 15; if it differs, an overlapping quit request could strand the shutdown and delay update installation. Retain the existing defensive policy and rerun all three reproduction cases on the minimum supported OS in the follow-up. Production feed publication remains a release acceptance gate.
