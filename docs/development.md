# Development

[Documentation](README.md) · [Architecture](architecture.md) · [Migration and server pins](migration.md)

## Build and test

From the repository root, with Xcode 26+, uv and just installed:

```bash
uv sync --locked
uv run ruff format .
uv run ruff check .
uv run pytest
uv run python scripts/prepare_tools.py --output .build/app-staging/wheels
REQUIRE_TONE_QUALIFICATION_TEST=1 swift test
just app-build
```

The Python environment is lean: it installs the pinned TTS package for compatibility
and live tone tests, without model extras. Python tests live in `python_tests/`;
Swift tests live in `Tests/` so both work on case-insensitive filesystems.
Stage the pinned wheel and constraints before the Swift suite so the offline
Tone qualification test checks the same artifacts as macOS CI. The environment
variable makes missing artifacts a test failure.
The hosted macOS job uses `swift test --no-parallel` to prevent timing-sensitive
tests from competing for worker threads on the runner. The concurrency exercised
within each test remains active. Run `swift test` locally to exercise parallel tests.
`just app-build` creates the bundle without installing or launching it.

For an installed copy, `just app-install` builds, installs into `~/Applications`
and launches the app. It uses the self-signed `Code Signing` identity by default
and fails before building if that identity is missing. `just app-open` uses the same
identity when available, falling back to ad hoc. A stable signing identity preserves
Microphone and Speech Recognition grants across rebuilds; ad-hoc signing does not.
Both recipes quit a running copy first and stop if it refuses to quit.
See [Build settings](#build-settings) for overrides.

Without just, run `scripts/build_app.sh`, then open
`build/Pipecat Service Toolbar.app`.

Other development commands:

```bash
just app-run     # run unbundled from the checkout (swift run)
just app-test    # Swift tests
PIPECAT_TOOLBAR_E2E=1 swift test --package-path . --filter EndToEnd   # real installs
swift run --package-path . PipecatServiceToolbar --snapshot /tmp/shots  # render the UI
just app-smoke   # unattended UI smoke: render, launch, quit and SIGTERM with no leftovers
```

## End-to-end tests

Run the live listener and panel integration tests on macOS with:

```bash
PIPECAT_TOOLBAR_E2E=1 swift test --filter ConnectionCountLiveTests
PIPECAT_TOOLBAR_E2E=1 swift test --filter liveClientsAgreeAcrossPanelDiscoveryAndQuit
```

These tests use temporary listeners and exercise real connection counts, the shared
panel and discovery observations, and quit behavior. They require no model downloads.

`AppleSpeechEndToEndTests` (in the `EndToEnd` filter) runs the debug app binary's
`--serve-apple-speech <port>` mode, the same `STTWebSocketServer` + SpeechAnalyzer the
app serves, and transcribes `say` clips through `STTClient`. It needs no permission
prompt, but it skips unless the debug binary's own speech asset is installed (assets
are reserved per client, so the bundled app's install does not count). Once:
`swift build --package-path .`, then
`.build/debug/PipecatServiceToolbar --apple-speech-selftest <16 kHz mono .wav>`
(downloads the asset if needed); `--apple-speech-status` prints `installed` after.

## UI smoke test

`just app-smoke` (`scripts/ui_smoke.sh`) needs no Accessibility or Screen Recording
grant, so it cannot open the panel or click. It launches the app with your real
support and log folders (installing nothing) and refuses while another copy runs.
Step 5 starts a tone server outside the app on 8665, checks the bootstrap
log reports it as External, and checks it is still running after Quit. Step 6 relaunches
with tone in the wanted set and restore on. It checks the log reports tone as External again.
It checks the log has no `restore: starting` and does have `restore: skipping tone: external`.
It checks no `tts_server`/`stt_server` `serve` process was started. The bootstrap's own probe
children are normal, so it does not assert zero children. Its Quit must exit clean and leave
the external server running. Steps 5
and 6 are skipped when 8665 is held, a `pipecat.tts-server.tone` LaunchAgent is loaded, or
the repo `.venv` cannot import `tts_server`. `LAUNCH_WAIT` (seconds, default 30) bounds the
wait for the bootstrap to log its end and `QUIT_WAIT` (seconds, default 20) the wait for each
quit to finish.
The smoke runs under your real bundle id, so it must not read or write your wanted set:
every launch gets `-restoreOnLaunch` and `-restore.wanted` as launch arguments and
`PIPECAT_TOOLBAR_DEFAULTS_SUITE=<throwaway suite>` (`PreferencesDomain`, which scopes only
`restore.wanted`, `restoreOnLaunch`, `lastUsed.tts` and `lastUsed.stt`). Launch arguments live in the argument domain, which
heads every `UserDefaults` search list including the suite's: the app's reads of `restore.wanted` and
`restoreOnLaunch` return the arguments (that is how step 6 seeds its wanted set) while its writes go to the
suite, so a smoke run's own wanted-set writes are not read back. The script seeds and deletes
the suite, and fails if a hash of `defaults read <bundle id> restore.wanted` differs before and
after (a read-only isolation check; the value is never printed). A nonempty suite also
disables Sparkle startup, even if the smoke reuses an update-enabled Developer ID build,
so the updater cannot change real preferences or schedule an installation.

### Manual UI checklist

These checks need a person (or a terminal granted Accessibility):

1. `just app-open`; the Pipecat icon appears in the menu bar; click it, the panel opens.
2. Tone > Install: progress, then Installed. Start: the row turns running and
   `lsof -nP -iTCP:8665 -sTCP:LISTEN` shows the server; Try it plays a tone.
3. STT > Apple Speech > Install (if needed) > Start: `lsof -nP -iTCP:9465 -sTCP:LISTEN`
   shows the app; Try it > Test Clip shows "Matches the clip" (no microphone needed).
   Right-click a running Tone or Apple Speech row: Test Voice plays a line, Test
   Transcription shows the same match.
4. Stop each: the port closes. Quit from the panel with Tone running and a client
   connected (a Pipecat bot, say): Quit asks first, and Cancel keeps everything running.
   Quit again and choose Quit anyway: within ~10 s `pgrep -fl "Pipecat Service Toolbar"`
   and `lsof -nP -iTCP:8665` print nothing. (With no client connected, Quit does not ask.)
5. Tone > Delete: the row returns to Install.

## Server contract checks

To check the server side of the app's contract, run `just smoke-supervised [backend]`
(or `just smoke-supervised-all`) from the **pipecat-local-tts-server checkout**.
These recipes run the same `prefetch --json --check` and
`serve --supervised` commands the app builds, with its environment, on an ephemeral
port: `ready`, a TCP synthesis, busy-port `EADDRINUSE`, and the stdin-EOF stop. Pass
`--python <service env>/bin/python` to test an environment the app installed. See
[tests/smoke/README.md](https://github.com/vr000m/pipecat-local-tts-server/blob/71474b4af34ca20cb460fbdf20a8ca996a1f2732/tests/smoke/README.md#app-path-supervised_smokepy).

## Lifecycle and catalog changes

The service lifecycle (install, start, stop, delete, and each service's part of quit)
lives in `PipecatToolbarCore` as a reducer, `ServiceLifecycle.reduce(_ state: inout
LifecycleState, _ event:) -> [LifecycleEffect]` (no I/O), plus `ServiceDriver`, which runs
its effects through injectable seams; the app's `ServiceModel` only publishes it. The
app-wide lifecycle (launch check, Try Again, Reset, quit) is `AppLifecycle.reduce` in
`AppLifecycle.swift`, with `AppModel` as its adapter. The
Swift tests depend on Core alone, so a lifecycle change is tested without the app
target (`ServiceLifecycleTests`, `ServiceDriverTests`, `AppLifecycleTests`). Download sizes come from
`ServiceCatalog.snapshots(for:)` in `Service.swift`; when a backend's
`prefetch_specs(model)` changes (a pin, a codec, voice files), update that table:
`uv run pytest python_tests/test_macos_catalog_drift.py` fails until they match.

Unbundled runs find their tools through `PIPECAT_TOOLBAR_UV`, `PIPECAT_TOOLBAR_WHEEL`,
`PIPECAT_TOOLBAR_CONSTRAINTS`, `PIPECAT_TOOLBAR_STT_CONSTRAINTS`
and `PIPECAT_TOOLBAR_REPO` (see
[Architecture](architecture.md#development-overrides)); a built app uses its bundle.

## Updating STT constraints and fixtures

Follow the complete [server-pin checklist](migration.md#moving-a-server-pin) when
changing a server release. The commands below cover STT regeneration and verification.

After changing an STT requirement in `Service.swift`, regenerate its hash-pinned
constraints (network needed; `python_tests/test_supervised_contract.py` fails until you do):

```bash
uv run python scripts/compile_stt_constraints.py   # writes server-pins/stt/constraints/stt-<engine>.txt
```

CI cannot rerun that resolver, so the files' digests are recorded in
`python_tests/fixtures/provenance.json` and `uv run pytest` fails on any edit until you update
them (`shasum -a 256 server-pins/stt/constraints/stt-*.txt`).

When `ServiceCatalog.sttServerRequirement` moves, also re-record
`python_tests/fixtures/stt_server_<version>_source.txt` from the new tag (the lean tests read the
excerpt named by the pin, so they fail until it exists and its release line names that version)
and remove the old release's excerpt and its `provenance.json` entry (the tests fail while either
is left), then check it against that release's real source;
no CI job installs the STT server, so this check is opt-in:

```bash
# a directory holding stt_server/ and pipecat_local_stt_server-<version>.dist-info
# (a site-packages, or the app's uv cache entry)
PIPECAT_STT_SERVER_SITE=<dir> uv run pytest python_tests/test_supervised_contract.py -k verbatim
```

STT model weights are pinned by upstream, not by the app (see [Pins](architecture.md#pins)): the
default models' commits live in `pipecat-local-stt-server`'s `PINNED_REVISIONS`, so moving
one means a new STT release, then bumping `ServiceCatalog.sttServerRequirement` and
regenerating the constraints. Other STT models follow `main`.

## Tester drops

Interim self-signed builds for known testers, until the Apple-signed alpha exists. Plan:
[20261121-feature-selfsigned-tester-channel.md](plans/20261121-feature-selfsigned-tester-channel.md).
`just app-tester-package` needs the self-signed `Code Signing` identity, a clean tree and a HEAD pushed
to a branch that still exists on `origin` (it fetches only branches, with `--prune` and an explicit
branch refspec, so a configured tag mapping cannot prune local tags). It refuses a tag that exists locally or on `origin`, and refuses as well when it cannot
ask `origin` (a `git ls-remote` failure other than "no such tag"). It builds with that identity,
checks the bundle against the certificate pinned in `scripts/install_tester.sh`
(`install_tester.sh --verify-only <app>`, a `codesign -R` verification), writes the ZIP in a hidden
scratch folder inside `dist/tester/` (removed on every exit) and runs the installer's whole offline acceptance on it,
`install_tester.sh --check-drop <zip> <tag>`: a ZIP of at most 250 MiB, entries only inside the app,
unambiguous ASCII paths of at most 1,024 bytes with explicit parent folders, no symbolic links, at most 10,000 entries and
1 GiB unpacked, then extraction, a check of what was
extracted (only folders and regular files, only the app at the top), group/other write, setuid and
access lists removed, the pinned signer, an executable main binary, and the version and build the tag
names. The install runs the same function on every download. The packager creates the checksum and
manifest in scratch, removes any earlier drop of the same tag, then renames `<tag>.zip`,
`<tag>.zip.sha256` and, last, `<tag>.manifest.json` into `dist/tester/`; the manifest marks a complete
drop, and a run that fails while publishing removes what it had published. Publishing holds the
`dist/tester/.tester-publish.lock` folder and ignores HUP, INT and TERM until it is done; a second run
that reaches publication meanwhile refuses and names the lock (a hard-killed run leaves it for manual
removal). The tag rule, the pin and the limits come from the
installer itself (`install_tester.sh --check-tag <tag>`, `install_tester.sh --print-pin`,
`--check-drop`), never from a second copy.
The tag is `tester-<version>-b<build>-<shortsha>`; the recipe refuses a tag that exists, so a second
drop needs a new commit. Tester drops never change `app-version.json` or `CHANGELOG.md`.
`TESTER_APP_BUNDLE=<app>` packages a prebuilt bundle and is for tests only (see Build settings).

The installer allows one run at a time per install directory: it holds the
`.tester-install.lock` folder there while it runs, and a run that finds one refuses and names it
(a hard-killed run leaves it for manual removal). HUP, INT, QUIT, PIPE and TERM end a run only
after its current command has finished, and are ignored during the swap and cleanup. The swap uses
macOS exclusive rename (`renamex_np` with `RENAME_EXCL`, called through `osascript -l JavaScript`) so it
requires an install volume that supports it. A successful update keeps the build it replaced at
`.tester-previous` as a rollback copy; it is never deleted by that update, and removing the tester app
by hand includes removing it. A copy is restored to, kept at or left at the app path only once it
passes the pinned-signer check there, and cleanup removes the older rollback copy only once the update
is verified in place and the new rollback copy has itself verified. A copy that fails the check is never
left at the app path and never deleted, and neither is a copy that cannot be restored: each goes in a
named `.tester-leftover.*` folder (an unverified one named with "do not open it"). Every run names the `.tester-install.*` and `.tester-leftover.*`
folders it finds beside the app and never
removes them.

Release checklist:

1. Check out the commit to package (`main` for a real drop), then run `just app-tester-package`. The
   packager does not check out or pull anything: it packages HEAD, which must be a clean tree pushed to
   `origin`. To recheck a ZIP by hand (no network, no install),
   run `scripts/install_tester.sh --check-drop dist/tester/<tag>.zip <tag>`. Check `on_main` in the manifest before publishing:
   send testers only a drop with `on_main: true`. The packager records `on_main` and prints a rehearsal
   note when it is `false`, but does not refuse; such a drop is a rehearsal for a guest only.
2. Publish: `gh release create <tag> --prerelease --target <manifest commit> dist/tester/<tag>*`.
   Never edit the assets afterwards; delete a bad drop and publish a new one from a new commit.
3. Verify: `gh release view <tag> --json targetCommitish` names the manifest commit, and the downloaded
   ZIP's SHA-256 equals the manifest's `zip_sha256`.
4. Fill `<INSTALLER_COMMIT_SHA>` (the manifest commit) and `<TAG>` in the one-liner from
   `docs/tester-install.md`. Run every Phase 5 check with that release on each clean guest below.
   A missing or failed row blocks invitations. Use disposable app state and preferences.

   | Clean guest | Required | Why |
   |---|---|---|
   | macOS 26 | yes | The plan's Phase 5 guest (26.6.2). |
   | macOS 15 | yes | The oldest version the guide supports. CI covers signed fixtures. The guest run checks the actual release, Finder launch, and permission prompts. |

5. Once both guests pass, share the one-liner only in direct messages to known testers.

## Release signing

A build that can be notarized is signed with the team's Developer ID Application certificate and a
secure timestamp. Team-specific values (Team ID, key IDs) stay out of this public repository: they go
in a git-ignored `.env`, and the maintainers' private signing note says where to find them.

1. Import the Developer ID `.p12` (certificate and private key) from the team's password manager:
   `security import <file>.p12 -k ~/Library/Keychains/login.keychain-db -T /usr/bin/codesign`, then
   delete the downloaded file. `security find-identity -v -p codesigning` must list
   `Developer ID Application: <Team> (<TEAMID>)`.
2. `cp .env.example .env` and set `APPLE_TEAM_ID`. `.env` is parsed, never executed, and only release
   builds (`SIGN_MODE=release`), `just app-dmg`, `just app-dmg-doctor` and `just app-appcast` read it; a variable set and non-empty in
   the environment wins over it (an empty one counts as unset).
3. `SIGN_MODE=release just app-build`. Every refusal (no Team ID, no identity, several identities, a
   `BUNDLE_ID` override, a debug build) happens before compiling. After signing,
   `scripts/verify_release_signature.sh` checks the bundle, the nested `uv` and Sparkle helpers: Developer ID chain,
   Team ID, hardened runtime, secure timestamp, no `get-task-allow` or `disable-library-validation` entitlements.

## Notarized DMG

`just app-dmg` builds the DMG people can download and open with no Gatekeeper warning: a Developer ID
signed, notarized and stapled disk image holding a notarized, stapled app and an Applications link.
Any maintainer can build it on their own Mac; there is no CI for it. With Claude Code, the
`/notarize-setup` skill (`.claude/skills/notarize-setup/`) walks through the setup below and checks each step.

### One-time setup on each Mac

Two shared secrets live in the team's password manager, readable only by maintainers who ship builds:
the Developer ID `.p12` (certificate and private key, with its password) and the App Store Connect API
key for notarization (`AuthKey_<KEYID>.p8`, its Key ID and the team's Issuer ID). Exact item names and
the team's values are in the maintainers' private signing note, never in this repository.

1. Do [Release signing](#release-signing) steps 1 and 2: import the `.p12`, then create `.env`.
2. Download the `.p8` into the git-ignored `.local_certificates/` and store it in the keychain once:

   ```bash
   xcrun notarytool store-credentials pipecat-notary \
     --key .local_certificates/AuthKey_<KEYID>.p8 --key-id <KEYID> --issuer <ISSUER_ID>
   ```

   It checks the key with Apple before saving ("Credentials validated"). For another profile name,
   set `NOTARY_PROFILE` in `.env`.
3. Delete the downloaded `.p12` and `.p8`: the keychain now holds both.
4. `just app-dmg-doctor` checks the Team ID, the identity, the certificate's remaining days and the
   notary profile, without building anything.

### Build and share

Run `just app-dmg` from a clean tree, normally `main` at a release commit. Before compiling it checks the
tree, the identity and the notary profile. Then it:

1. builds with `SIGN_MODE=release`, and refuses if HEAD or the tree changed during the build;
2. notarizes the app (as a ZIP), staples it and checks that Gatekeeper sees it as notarized;
3. creates the disk image (`hdiutil`, APFS, ULFO), signs it, notarizes it, staples it and assesses it;
4. mounts the image read-only and checks the app inside again;
5. writes `<name>.dmg`, `<name>.dmg.sha256` and `<name>.manifest.json` to `dist/dmg/`.

Each notarization usually takes a few minutes. `<name>` is `Pipecat-Service-Toolbar-<version>-b<build>`
when HEAD is the commit that last changed `app-version.json`, otherwise with `-<shortsha>` appended.
`app-dmg` never changes `app-version.json` or `CHANGELOG.md`.

If `dist/dmg/` already holds a DMG, checksum or manifest of the same name, `app-dmg` refuses before
building: that file may already have been shared, and a rebuild would change its checksum. Move the old
files out of `dist/dmg/` to rebuild the same commit, or commit a change and bump the build. Publishing
is all or nothing and never replaces a file: a run that fails or is interrupted while publishing removes
what it put in `dist/dmg/`, so the next run can retry. On a file system without hard links (exFAT, some
network shares) nothing is published and the notarized DMG is kept as `<name>.unpublished.dmg`. Run only
one `just app-dmg` per checkout at a time: runs share `build/`, and a run refuses an app whose version
or build does not match its commit.

Share the `.dmg` and its `.sha256`. The manifest (commit, checksum, notary submission IDs) is your
record. Recipients follow [Install the app](install.md).

### Release PR

A release is cut from its own PR, never from a feature PR:

1. Feature PRs leave `app-version.json` alone and add their notes to `CHANGELOG.md` under
   `## [Unreleased]` (create the heading if it is missing).
2. The release PR's last commit, `release: <version> (build <build>)`, changes `app-version.json`,
   renames `[Unreleased]` to `[<version>] - <date>` and adds the version history row. Nothing lands
   on the branch after it; a fix found later means a new last commit with the next build number.
3. Merge it with a regular merge, then build and tag the bump commit (below), not `main`'s merge
   commit: a merge commit does not change `app-version.json` itself, so a DMG built there gets the
   `-<shortsha>` suffix.

If anything else reaches `main` before the release ships, it is not in the release: the tag stays on
the bump commit. A build number already notarized (even one never published) is not reused.

To publish a GitHub release, build from the commit that bumped `app-version.json` (so the name has no
`-<shortsha>`), then upload only the `.dmg` and the `.sha256`. Never upload the manifest: it holds the notary
submission IDs, and this repository is public.

```bash
git switch --detach <version-bump commit> && just app-dmg && git switch main
cd dist/dmg && gh release create v<version> Pipecat-Service-Toolbar-<version>-b<build>.dmg \
  Pipecat-Service-Toolbar-<version>-b<build>.dmg.sha256 --target <version-bump commit> --draft \
  --title "Pipecat Service Toolbar <version>" --notes-file <the version's CHANGELOG.md section, unwrapped>
```

`CHANGELOG.md` is hard-wrapped, but GitHub shows each line break in a release body. Write the section to a
file first, with every wrapped bullet joined onto one line, and pass that file as `--notes-file`.

If `gh release create` fails, stop. An interrupted earlier attempt can leave a draft for the same tag
(`gh release list` shows it); inspect or delete that draft, and never publish it unchecked. Once the
create succeeds, check the draft in a separate step: it must still be a draft, hold exactly the `.dmg` and the
`.sha256` (both `uploaded`), and target the commit you built.

```bash
gh api repos/pipecat-ai/pipecat-service-toolbar/releases \
  --jq '.[] | select(.tag_name == "v<version>") | {draft, target_commitish, assets: [.assets[] | {name, state}]}'
```

Publish only when that output is right:

```bash
gh release edit v<version> --draft=false
```

Create the release as a draft with the files attached, and publish it only after the draft looks right.
Enable GitHub's immutable releases before publishing an updater-enabled release
(`gh api repos/pipecat-ai/pipecat-service-toolbar/immutable-releases` must report `enabled: true`). Then a
published release cannot gain or lose assets, and its tag name is reserved for good: it
cannot be reused for a release even after the release is deleted, and turning the setting off does not lift
that. Never publish first and attach the DMG afterwards. `/skein:release` publishes without assets, so do not use it
for an app release; use the commands above. 0.5.0 was lost this way and shipped as `v0.5.0-b476`.

Afterwards download the asset, check it against the `.sha256`, and confirm `gh release view v<version>` shows
the tag on the commit you built.

For an updater-enabled release, also publish the [signed appcast](#software-updates) after these checks.

`DMG_SKIP_NOTARIZE=1 just app-dmg` is a rehearsal: it signs but skips Apple's notary service, and the
name ends in `-UNNOTARIZED`. It still needs the network: signing asks Apple's timestamp service for
secure timestamps. Never share one. `DMG_APP_BUNDLE` packages a prebuilt bundle and is for tests only; the
name then ends in `-TESTBUNDLE`. A rehearsal may overwrite an earlier rehearsal.

### Software updates

Normal development and release builds embed the pinned Sparkle framework from SwiftPM. Self-signed
tester packages compile without Sparkle so their archives remain free of symbolic links. Only Developer ID release builds configure
the production feed. The feed at `https://pipecat-ai.github.io/pipecat-service-toolbar/appcast.xml`
and the versioned GitHub release DMG both carry Ed25519 signatures. Sparkle authenticates the feed,
verifies the archive before extraction and checks the replacement app's signature. Feed signing failures
never expire (`SUSignedFeedFailureExpirationInterval` is numeric zero). Package updates and key rotation
before extraction are disabled. A normal app update preserves the bundle identifier,
model caches and app data. The first update-enabled release must be installed from its DMG.
The updater pins the HTTPS feed URL from the validated signed bundle for its lifetime;
legacy `SUFeedURL` preference values cannot override it.

**Signing setup.** The dedicated Keychain account is `ai.pipecat.ServiceToolbar`. The public key is
tracked in `updates/public-key.txt`. Each release maintainer needs the same private key in their
login Keychain. From the repository root run `swift package resolve` to stage the pinned tools in
`.build/artifacts/sparkle/Sparkle/bin`. To check the current Keychain public key, run:

```bash
.build/artifacts/sparkle/Sparkle/bin/generate_keys --account ai.pipecat.ServiceToolbar -p
```

It must match `updates/public-key.txt`. For initial setup only, omit `-p` to create the key.
Use Sparkle's `generate_keys --account ai.pipecat.ServiceToolbar -x <private-file>` to export a backup
directly to a private location and add it to the team's password manager; import it on another
release Mac with `-f <private-file>`. Remove temporary exports after confirming the backup. Never
commit exported keys or print them. The updater's trust key is separate from the Apple signing key.

**Publish the feed.** Configure the repository's GitHub Pages source to GitHub Actions once. After
publishing the stable immutable release and verifying its assets, run `just app-appcast v<version>` on the
release Mac. This downloads the canonical DMG and its checksum from the published release, verifies
the checksum, notarization, bundle configuration, embedded Sparkle framework, executable linkage
and Keychain key, and generates a signed appcast
with embedded release notes. The release's GitHub API metadata must report `immutable: true` before
any asset is signed. Only `updates/appcast.xml` is written, after verification of both
signatures and the enclosure URL. Commit this file on a focused branch and merge the PR. The Pages
workflow deploys the exact signed bytes from the current `main`, including on reruns. It checks
the candidate against the committed Ed25519 public key and canonical Sparkle XML shape, verifies
immutable release metadata and downloads the DMG to verify its checksum, length and Ed25519
archive signature.
The publisher and Pages use OpenSSL 3 or later for public-key verification (install it on the release
Mac if needed). Release builds, publication and deployment require full Git history and the public
key from its first committed first-parent revision. Rotation requires a separately reviewed migration.
Authenticated canonical worktree, prior first-parent feed revisions and currently served
feeds constrain build progression when their immutable release and archive signature validate.
A prior feed whose archive or release metadata is invalid may be replaced. A missing historical
release retains its authenticated build floor. Network and verification-tool failures stop publication. The publisher checks these
baselines before downloading artifacts and again under its publication lock. An identical signed same-build
replay is allowed by Pages. The first published
feed may have no previous public feed (HTTP 404). Confirm the public feed matches the committed
file byte for byte. Never advertise a tester drop, draft or rehearsal. A subsequent feed must
advertise a strictly higher build number than every valid or conservatively retained baseline.

**Acceptance before first publication.** On an isolated test Mac, macOS VM or separate test user,
create a scratch source tree from `git archive HEAD` in a new directory and a private HTTPS
static-file origin trusted by that test user. Use a unique test Keychain account (for example,
`ai.pipecat.ServiceToolbar.fixture`) and never import the production update key.
In the scratch tree, run `swift package resolve` and set `TOOLS="$PWD/.build/artifacts/sparkle/Sparkle/bin"`.
Generate the fixture key with `"$TOOLS/generate_keys" --account ai.pipecat.ServiceToolbar.fixture`,
then write its public key with `"$TOOLS/generate_keys" --account ai.pipecat.ServiceToolbar.fixture -p
> updates/public-key.txt`. Replace the hardcoded `SUFeedURL` in the scratch copy of
`scripts/build_app.sh` with the HTTPS test origin's `appcast.xml`. Keep the remaining trust settings
and bundle ID intact.
Initialize a new fixture-only Git repository in the scratch tree and commit the fixture public key
as its first key revision before building. This gives the release preflight an isolated signing-key
history.

Set two successive versions and increasing build numbers in the scratch clone's `app-version.json`.
For each, run `SIGN_MODE=release just app-build` with the test user's authorized Developer ID setup,
and save the resulting signed bundle outside the build directory before building the next version.
Install the older fixture in a test-user-only location. For the newer bundle, stage it as
`Pipecat Service Toolbar.app` in an otherwise empty directory, then create a DMG with
`hdiutil create -srcfolder <stage-dir> -fs APFS -format ULFO <fixture-dir>/fixture.dmg`.
Sign the DMG with the same Developer ID and submit/staple it using the notarization steps above.
The app must also be notarized and stapled before creating the DMG. Generate the test feed with
`"$TOOLS/generate_appcast" --account ai.pipecat.ServiceToolbar.fixture --maximum-deltas 0
--download-url-prefix https://<test-host>/ <fixture-dir>`. Place the DMG and generated appcast on
the test origin. Run `"$TOOLS/sign_update" --account ai.pipecat.ServiceToolbar.fixture --verify
<fixture-dir>/appcast.xml`, then verify the DMG with the same command using its path and the
`sparkle:edSignature` value from the appcast enclosure as the last argument. Keep the production publisher and Pages workflow out of this rehearsal.

With the two signed fixture builds and test feed available, check manual install/relaunch, automatic
install on ordinary quit, disable future automatic downloads after staging an update, explicitly skip
the prepared update, observe the unconfirmed cancellation warning, and verify whether quitting keeps
the old build. With clients connected, choose Install and Relaunch, decline the toolbar's confirmation,
and then quit normally. Confirm the toolbar does not relaunch. Repeat from the older fixture, approve
the relaunch, and verify restoration of previously running services, preferences and existing model caches.
When an authenticated updater quit is refused during an ordinary quit prompt, dismiss the prompt and
retry. Repeat with a delayed or undelivered original quit request. Verify every retry expires earlier
approval and the new confirmation reflects current client connections. Decline a retry and verify the
gear menu retains the warning that the previously approved update may still install and relaunch on
quit. Approve a retry separately and verify it drains without a second termination prompt. Verify
that a tampered feed or archive is rejected, and that offline checks leave the current app usable.
With clients connected and the update relaunch confirmation open, initiate macOS Log Out.
Confirm the system can finish logging out. After logging in again, check that the old app and
installer processes have exited, the service listener ports are closed, and the installed bundle
passes signature verification. Check the termination decision in the unified log when available.
After a successful upgrade, compare the cached model files against their pre-update paths, sizes,
modification times and SHA-256 hashes, and verify the wanted services run again on their original ports.
Use an isolated test key/feed and app state. Never replace a real installed Toolbar or publish test
builds to the production feed for this check.

### Troubleshooting

- **Rejected notarization**: Apple's log is saved as `dist/dmg/<name>.<app|dmg>.notary-log.json`; its
  `issues` name each file and problem. The usual ones: no secure timestamp (not a `SIGN_MODE=release`
  build), an unsigned nested binary, a `get-task-allow` entitlement (a debug build), a non-Developer-ID
  certificate.
- **Imported identity is listed but not valid** (`security find-identity -v -p codesigning` finds none, and
  `codesign` warns "unable to build chain to self-signed root"): Apple's Developer ID G2 intermediate
  certificate is missing. Install it from <https://www.apple.com/certificateauthority/> (Developer ID - G2),
  then check again. `just app-dmg-doctor` and the release build detect this case and say so (an expired
  certificate gives the same message).
- **`codesign` fails with `errSecInternalComponent`**: the private key is locked or needs access approval.
  Run the signing from a normal terminal (not a background or remote shell), unlock the login keychain
  (`security unlock-keychain ~/Library/Keychains/login.keychain-db`) and click **Always Allow** when macOS
  asks.
- **Waits a long time**: the run waits up to 30 minutes per submission. Look a submission up later with
  `xcrun notarytool info <id> --keychain-profile pipecat-notary`.
- **Inspect by hand**: `codesign -dvvv --entitlements - <app>` (Authority, TeamIdentifier, Timestamp),
  `spctl -a -vvv -t exec <app>` (expects `source=Notarized Developer ID`), `xcrun stapler validate <app or dmg>`.
- **Certificate renewal**: only the Apple Developer Account Holder can create a Developer ID Application
  certificate (from a CSR made in Keychain Access). Export the certificate and key together as a new
  `.p12` and replace the password-manager item. Never revoke a certificate that signed shipped builds:
  they would stop opening.

## Build settings

Environment variables read by `scripts/`:

| Variable | Read by | Effect |
|---|---|---|
| `SIGN_IDENTITY` | `build_app.sh`, `resolve_sign_identity.sh`, `resolve_release_identity.sh` (also from `.env`) | Code-signing identity (default `-`, ad hoc). Unset, `just app-open` and `just app-install` take the self-signed `Code Signing` identity from `resolve_sign_identity.sh` (which asks the keychain through `has_sign_identity.sh`): `app-open` falls back to ad hoc when it is missing, `app-install` fails before the build. An explicit value (a name, or the certificate's full SHA-1 hash) always wins. The keychain check is advisory, as codesign reads the value: a full SHA-1 in any case, or a case-insensitive substring of a name; two identities sharing a name are left to codesign at signing. `SIGN_IDENTITY` alone signs without a secure timestamp, which notarization rejects: for a Developer ID build use `SIGN_MODE=release` (below; there it only narrows the choice among the team's identities). |
| `SIGN_MODE` | `build_app.sh` | `dev` (default): sign with `SIGN_IDENTITY` and no timestamp, offline. `release`: the only mode notarization accepts. Before building it loads `.env`, requires `APPLE_TEAM_ID`, resolves the team's valid Developer ID Application identity (`resolve_release_identity.sh`; `SIGN_IDENTITY`, a full SHA-1 or exact name, only narrows the choice) and refuses `CONFIG=debug` and `BUNDLE_ID`. It signs with a secure timestamp (needs the network) and checks the result with `verify_release_signature.sh`. See [Release signing](#release-signing). |
| `APPLE_TEAM_ID` | `build_app.sh` (release), `package_dmg.sh` | The Developer ID certificate's 10-character Team ID. Read from the environment or `.env`. |
| `NOTARY_PROFILE` | `package_dmg.sh` | The `notarytool store-credentials` keychain profile (default `pipecat-notary`). Environment or `.env`. |
| `DMG_SKIP_NOTARIZE` | `package_dmg.sh` | `1`: rehearsal DMG, signed but not notarized, named `-UNNOTARIZED`. Never shared. |
| `DMG_APP_BUNDLE` | `package_dmg.sh` | Test only: package this prebuilt bundle instead of building one; the DMG name gets `-TESTBUNDLE`. Never for a shared DMG. |
| `CONFIG` | `build_app.sh` | Swift build configuration, `release` (default) or `debug`. |
| `APP_INSTALL_DIR` | `just app-install`, `install_tester.sh` | Install destination (default `~/Applications`), for both the developer install and a tester drop. For the identity `just app-install` signs with, see `SIGN_IDENTITY`. |
| `TESTER_APP_BUNDLE` | `package_tester.sh` | Test only: package this prebuilt bundle instead of building one with the self-signed identity. Never for a real drop. |
| `BUNDLE_ID` | `build_app.sh` | Overrides `CFBundleIdentifier` (default `ai.pipecat.ServiceToolbar`); `just app-open` quits the id the build wrote. |
| `QUIT_WAIT_SECS` | `quit_app.sh` | Whole seconds (default `30`) that `just app-open` and `just app-install` wait for a running copy to quit before launching or replacing the bundle: one deadline for the whole step, osascript calls included. Either recipe stops, without launching or replacing, on any non-zero exit of `quit_app.sh`; its header is the contract for the timing bound and the exit codes (a missing bundle id or a value that is not whole seconds is a usage error). Not the smoke's `QUIT_WAIT` below. |
| `LAUNCH_WAIT` | `ui_smoke.sh` | Seconds (default `30`) `just app-smoke` waits for each launch's bootstrap to log its end. |
| `QUIT_WAIT` | `ui_smoke.sh` | Seconds (default `20`) `just app-smoke` waits for each quit it sends to finish. A separate knob from `QUIT_WAIT_SECS` (`quit_app.sh`, default `30`), which the smoke does not read. |
| `PIPECAT_TTS_BUILD_CACHE` | `fetch_uv.sh` | Root of the build cache for the pinned `uv` download (default `~/Library/Caches/pipecat-tts-build`). |
| `PIPECAT_UV` | `compile_stt_constraints.py` | The `uv` binary used to compile the STT constraints (default: the app's pinned uv). |

## Server artifacts and app versions

`server-pins/tts/wheel.json` pins the TTS wheel URL, filename, version and SHA-256.
`scripts/prepare_tools.py` checks its checksum and package metadata before use;
the verified download is reused from `.build/artifacts/`. A corrupt cached wheel
fails the build: remove that wheel from `.build/artifacts/` and retry.
`server-pins/tts/constraints.txt` records the dependency pins shared by the TTS extras.
`server-pins/stt/constraints/` has one hash-pinned dependency file per STT engine. The toolbar
installs those packages from PyPI and verifies their hashes during installation.
`server-pins/tts/constraints.txt` is generated by `scripts/compile_tts_constraints.py` from the pinned
server commit's `uv.lock`; do not edit it by hand. Its `content-sha256` header line lets
`uv run pytest` catch an accidental edit, `scripts/prepare_tools.py` refuses to bundle a file
whose header names another release than `server-pins/tts/wheel.json` or fails its digest.
`just tts-constraints-check <checkout>` (also run in CI) verifies that the file is the script's
output for `source_commit` in the wheel manifest. That
output depends on the uv version, so CI pins uv (`.github/workflows/test.yml`); bumping it needs
the check to pass, regenerating the file if it does not. `just tts-fixtures-check <checkout>`
(also run in CI) verifies the files recorded from the TTS server are that commit's own.

App releases use `app-version.json` and [CHANGELOG.md](../CHANGELOG.md), independently of the
server package versions: increment the build integer for every distributed build, and bump the
version only together with a new changelog entry. The first build from this repository is
0.4.1 (474); builds before it were numbered after the TTS server (the installed 0.9.1 builds,
468 and earlier, are 0.4.0 and earlier in the changelog). Moving a server pin is a separate
change with its own checklist: see [Moving a server pin](migration.md#moving-a-server-pin). Unbundled `swift run` uses the same pinned artifact
preparation. Explicit `PIPECAT_TOOLBAR_WHEEL` and `PIPECAT_TOOLBAR_CONSTRAINTS` overrides support
local server development. When the app needs a repository wheel, an invalid
`PIPECAT_TOOLBAR_REPO` path fails tool lookup. STT defaults to the explicitly selected
toolbar checkout, then to the discovered toolbar checkout, then to the selected TTS
checkout's `constraints/` directory. Override the folder with
`PIPECAT_TOOLBAR_STT_CONSTRAINTS`. Bundled apps always use their bundled tools.
