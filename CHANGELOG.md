# Changelog

Changes to the Pipecat Service Toolbar, the native macOS menu bar app in this repository.
Server-only changes belong to
[pipecat-local-tts-server](https://github.com/vr000m/pipecat-local-tts-server/releases) and
[pipecat-local-stt-server](https://github.com/vr000m/pipecat-local-stt-server/releases).

The app has its own version (`app-version.json`), independent of the server packages it
installs (`server-pins/tts/wheel.json`, `Service.swift`). Releases from this repository never upgrade
a server package implicitly; a changed server pin is listed as its own entry.

## Version history

Releases before this repository existed were numbered after the TTS server release they shipped
with, and are renumbered here as the app's own history. Dates are unchanged. The installed
`CFBundleShortVersionString` of those builds is the old number.

| App version | Shipped as | Date |
|---|---|---|
| 0.8.0 | Signed in-app updates (build 480) | 2026-12-23 |
| 0.7.0 | Local model discovery and opt-in lifecycle control (build 479) | 2026-12-20 |
| 0.6.0 | Gated Phonon 4.5M, 6.8M and 13.3M, TTS 0.10.1 and STT 0.7.2 (build 477) | 2026-12-15 |
| 0.5.0 | Cohere Transcribe, STT 0.7.0 and the version in the gear menu (build 476) | 2026-12-14 |
| 0.4.2 | First Developer ID signed and notarized build (build 475) | 2026-11-23 |
| 0.4.1 | New numbering; first build from this repository (build 474) | 2026-11-17 |
| 0.4.0 | 0.9.1 (build 468) | 2026-11-16 |
| 0.3.0 | 0.9.0 | 2026-10-31 |
| 0.2.3 | 0.8.3 | 2026-10-28 |
| 0.2.2 | 0.8.2 | 2026-10-27 |
| 0.2.1 | 0.8.1 | 2026-10-27 |
| 0.2.0 | 0.8.0 | 2026-10-27 |
| 0.1.0 | 0.7.0 (first release) | 2026-10-25 |

## [0.8.0] - 2026-12-23

### Added

- Developer ID releases can check for and install signed application updates from the gear menu.
  Automatic downloads are optional. Prepared updates can install on ordinary quit, even after
  future downloads are disabled. Review the update to request cancellation, and check the gear
  menu for pending installer warnings. Explicit relaunch and every retry ask for fresh approval
  before the existing graceful shutdown. Installed models and settings are preserved.
- 0.8.0 is the first release that can update itself: install it from its DMG. Later releases
  arrive through the updater.

## [0.7.0] - 2026-12-20

### Added

- Local apps can discover installed speech models and their ready endpoints through
  `~/.pipecat-service-toolbar/api/v1.sock`. The Running panel and the API show the same
  connection counts, including Try It sessions.
- Enable Model API Control in the gear menu to issue revocable client tokens. A client
  can start a qualified Tone installation or request a stop for an idle, toolbar-owned
  listener. See the [local model API guide](docs/model-api.md).

## [0.6.0] - 2026-12-15

### Added

- Three gated Phonon models as variants of Phonon, each with its own port: 6.8M (9368), 13.3M (9369)
  and 4.5M with nine named voices (9370). All three are CC-BY-NC-4.0. Accept each model's terms on
  Hugging Face and run `hf auth login` (or launch the app with `HF_TOKEN` set) before the download.
  The server pins each repo to a Hugging Face commit, so a download fetches a fixed snapshot.
- Variant rows in Add Models show a licence badge when the variant's licence is restrictive, so the
  three small Phonon models are marked as non-commercial before the download.

### Changed

- TTS server pin moves from 0.9.1 to 0.10.1 and STT server pin from 0.7.0 to 0.7.2. Existing
  environments refresh their packages the next time they start; downloaded models stay cached. The
  dependency constraints re-resolve for both (for example mlx-audio 0.6.12 for TTS and for the STT
  Nemotron and Cohere engines, Pydantic 2.14 and `parakeet-mlx` 0.8.2 for STT).
- Phonon 8-bit and 4-bit convert their cached weights once more after the move, without downloading
  anything: the converted copy is keyed by the mlx-audio version (0.6.1 to 0.6.12). The server does
  it at the next start, or the panel shows "Model missing" with Resume Download, which does it. The
  previous converted copies (about 100 MB) stay in `~/.cache/pipecat-tts-server/phonon` (under
  `$XDG_CACHE_HOME/pipecat-tts-server/phonon` instead when you set it) until you delete them;
  Delete Everything does not remove them once the packages have refreshed.

### Fixed

- A model download that exits cleanly but ends with `complete` reporting `cached: false` (a server
  hook says the downloaded files are unusable) now fails the model step, with the server's warning as
  the reason, instead of finishing as a successful install. The pinned TTS server does not send this
  today; it is a guard on the supervised contract's `cached` field.
- An environment whose packages are being replaced is marked outdated before the install starts. A
  quit or crash during a refresh (for example the 0.6.0 to 0.7.0 STT move) no longer leaves the old
  fingerprint on a half-updated environment, which an older Toolbar build would have trusted and
  started. The real fingerprint is written back once the install finishes.
- Removing an environment, or clearing a half-built one before a rebuild, deletes its marker and variant
  markers before the rest of the tree. A crash or quit in the middle no longer leaves a Python
  binary that reads as a ready, installed environment and fails at its first import. A removal whose
  last step fails still deletes the model folders and reports both failures.

## [0.5.0] - 2026-12-14

### Added

- Cohere Transcribe (2B, and a Nano 450M variant) as a speech-to-text service on ports 10065 and
  10066. It is multilingual (14 languages), commit-oriented (no interim results) and Apache-2.0.
- The gear menu shows the app version and build (for example `Version 0.4.2 (475)`).

### Changed

- STT server pin moves from 0.6.0 to 0.7.0. Existing STT environments refresh their packages the next
  time they start; models stay cached. 0.7.0 also fixes Parakeet failing every decode under the
  supervised server.
- Group the TTS wheel manifest and the TTS and STT constraints under `server-pins/`.
  Source builds still accept overrides pointing at the pins' previous checkout paths.

## [0.4.2] - 2026-11-23

### Added

- Notarized releases. A maintainer builds a Developer ID signed, notarized and stapled disk image with
  `just app-dmg`; it opens without a Gatekeeper warning and without a network connection. Install steps
  are in [docs/install.md](docs/install.md); the maintainer guide is "Notarized DMG" in
  [docs/development.md](docs/development.md).

### Changed

- This build is signed with the team's Developer ID certificate instead of the self-signed identity of
  earlier builds. Its version and build are 0.4.2 (475); the app's behaviour and the server pins
  (TTS 0.9.1, STT 0.6.0) are unchanged. See [migration and compatibility](docs/migration.md) for what the
  signer change means for an installed copy.

## [0.4.1] - 2026-11-17

### Added

- Build and CI checks verify the pinned TTS wheel, dependency constraints, and recorded server
  fixtures, and keep shared test dependencies aligned with the app's pins. See
  [Moving a server pin](docs/migration.md#moving-a-server-pin) for the checks and regeneration steps.

### Changed

- The app moved to `pipecat-ai/pipecat-service-toolbar`, retaining its Git history, build tools,
  tests, and documentation. Upgrading from 0.9.1 (build 468, now numbered 0.4.0) with the same
  signing identity preserves preferences, permissions, environments, ports, and model caches;
  no environment rebuild or model download is needed. See [migration and compatibility](docs/migration.md).
- App versions are now independent of server versions. This first standalone build is 0.4.1
  (build 474); the server pins remain TTS 0.9.1 and STT 0.6.0.
- `just app-install` launches the installed app after copying it.

### Fixed

- A TTS source override through `PIPECAT_TOOLBAR_REPO` now retains the hash-pinned STT
  dependencies. Invalid checkout paths report an error at startup; an empty value counts as unset.
- A corrupt cached TTS wheel now reports which file to delete.

## [0.4.0] - 2026-11-16

Shipped as 0.9.1 alongside [TTS server 0.9.1](https://github.com/vr000m/pipecat-local-tts-server/releases/tag/v0.9.1).

### Added

- Moonshine STT on port 9965, using the English-only `medium-streaming@en` model. Deleting it
  removes its Python environment but keeps its weights; `MOONSHINE_VOICE_CACHE` is respected
  and never deleted. See [Model source](docs/architecture.md#model-source).

### Changed

- All STT engines now install `pipecat-local-stt-server` 0.6.0 instead of 0.5.0, with refreshed
  dependency pins for Whisper, Parakeet, and Nemotron.
- `HF_TOKEN` is passed only to services that use Hugging Face model weights.
- Delete Everything is offered only for Hugging Face models. Tone, Apple Speech, and Moonshine
  show a single Delete action.

### Fixed

- Suggested models remain visible with progress and Cancel while Start refreshes their packages.
  Cancellation stops the pending start, and a sibling variant's environment update no longer
  causes the start to be dropped.

## [0.3.0] - 2026-10-31

Shipped as 0.9.0 alongside [TTS server 0.9.0](https://github.com/vr000m/pipecat-local-tts-server/releases/tag/v0.9.0).

### Added

- Running services are restored on the next launch (`restoreOnLaunch`), enabled by default with
  a toggle in the panel's gear menu. A stale or busy port reports Failed without retrying;
  Reset clears the saved services, while Quit preserves them.
- Quit asks for confirmation when clients are connected to an app-started server or their count
  cannot be determined. Quit scripts warn when confirmation may be waiting in the app.
- System-initiated quits bypass confirmation, using provisional reason codes that had not yet
  been manually verified for Log Out, Restart, or Shut Down. Disconnected clients may still
  count until keepalive expires (about 140 seconds for TTS; STT timing was unverified).
  See [Restore and quit guard](docs/architecture.md#restore-and-quit-guard).
- The Running panel suggests a model for the idle category when the other category has an active
  service, preferring the last-used model, then the default or an installed model. Tone is never
  suggested, and Reset clears the last-used choice.
- Smoke checks cover service restoration and adoption of External servers using isolated
  preferences, while checking that the real restore preferences remain unchanged.

## [0.2.3] - 2026-10-28

Shipped as 0.8.3 alongside [TTS server 0.8.3](https://github.com/vr000m/pipecat-local-tts-server/releases/tag/v0.8.3).

### Fixed

- `just app-open` waits for the previous app to quit before launching the new build. Both
  `app-open` and `app-install` stop if quitting times out or the app's running state is unknown.
- `app-open` uses the self-signed `Code Signing` identity when available, preserving Microphone
  and Speech Recognition permissions across rebuilds and installs; otherwise it uses ad hoc signing.
- Signing checks in `has_sign_identity.sh` no longer mistake the keychain listing's header for
  an available identity. A keychain query failure stops the build instead of being treated as a
  missing identity.

## [0.2.2] - 2026-10-27

Shipped as 0.8.2 alongside [TTS server 0.8.2](https://github.com/vr000m/pipecat-local-tts-server/releases/tag/v0.8.2).

### Added

- `just app-install`: build Pipecat Service Toolbar signed with the self-signed `Code Signing`
  identity (so Microphone / Speech Recognition grants survive rebuilds) and install it into
  `~/Applications`, replacing any installed copy.

## [0.2.1] - 2026-10-27

Shipped as 0.8.1 alongside [TTS server 0.8.1](https://github.com/vr000m/pipecat-local-tts-server/releases/tag/v0.8.1).

### Changed

- External-server detection waits up to 2 seconds for a response, down from 5 seconds.

### Fixed

- External-server LaunchAgent labels truncate in the middle so engine names remain distinguishable.
  Hovering shows the full label.

## [0.2.0] - 2026-10-27

Shipped as 0.8.0 alongside [TTS server 0.8.0](https://github.com/vr000m/pipecat-local-tts-server/releases/tag/v0.8.0).

### Added

- Adopts running servers that match catalog services on their ports as External, with Try it and Copy
  actions (STT testing uses a clip, not the microphone). The app leaves these servers running
  on Quit, never stops or deletes them, and limits Reset to its own environments and layout.
- External discovery supports local TCP ports only; Unix sockets, LAN endpoints, and
  token-protected servers are not discovered. An unrecognised port holder makes Start report
  the port busy. See [External servers](docs/architecture.md#external-servers).
- Parakeet STT on port 9765 and Nemotron STT on port 9865, with hash-pinned dependencies.
  Parakeet requires `ffmpeg` installed through Homebrew in `/opt/homebrew/bin` or `/usr/local/bin`.
- Smoke checks verify that an External tone server remains running after the app quits.

### Changed

- App-started STT services now use `pipecat-local-stt-server` 0.5.0, replacing the bundled helper
  and removing the `PIPECAT_TOOLBAR_HELPER` override. Compatible older servers can still be
  adopted as External.
- The STT server now owns model-revision pins for the four default models: Whisper large-v3-turbo,
  Kyutai 1B, Parakeet, and Nemotron. Other Whisper sizes and Kyutai 2.6B follow their model
  repository's `main` revision.
- The supervised protocol contract moves to version 2, separating TTS and STT error codes;
  `ModelInvalidError` is STT-only.

## [0.1.0] - 2026-10-25

Shipped as 0.7.0 alongside [TTS server 0.7.0](https://github.com/vr000m/pipecat-local-tts-server/releases/tag/v0.7.0).

### Added

- Native SwiftUI menu bar app for local TTS and STT on fixed loopback ports, with a Running panel,
  Add Models catalog, model deletion, and copyable URLs, Pipecat snippets, and environment settings.
  Supports the TTS server's backends plus Apple Speech, Whisper, and Kyutai STT.
- Managed Python environments with pinned dependencies and STT model revisions. Adding these
  pins does not mark existing environments outdated; `HF_TOKEN` reaches model download and
  serving processes, never the package installer.
- Try it for speech synthesis and transcription, plus Test Voice and Test Transcription shortcuts.
  Transcription tests use a bundled spoken clip without requiring the microphone.
- Build and run commands: `just app-build`, `app-open`, `app-run`, and `app-test`.

### Changed

- TTS Try it clears previous text before each request and cancels interrupted synthesis, preventing
  rejected text from leaking into the next request. Silent servers time out and reconnect.
- Service lifecycle handling moved into a separately tested core without changing behaviour,
  ports, or storage layout. Model download sizes now include all snapshots an install fetches.

### Fixed

- Late refreshes and obsolete server events no longer hide running services, undo deletion, or
  overwrite a newer service's state. Startup errors remain visible after a server exits.
- Cancel and Quit stop pending installs, downloads, probes, and their child processes without
  reporting cancelled work as installed. Quitting waits for cleanup and prevents further work;
  stopping a finished process cannot signal an unrelated process that reused its identifier.
- Shared model variants retain their environment and weights when a sibling still needs them,
  including when its cache check cannot complete. Failed variant-record updates report failure.
- Delete Everything removes partial downloads and reports anything it cannot delete, including
  for outdated environments. Deletion stays within model-cache locations and refuses symlinks
  that lead outside the cache.
- Reset is refused while services are running, installing, or being removed. Setup and Reset
  cannot run twice concurrently, and model actions wait for them to finish.
- STT installs refuse to proceed without their bundled dependency hash pins. Existing Apple Speech
  downloads can be reattached with progress and Cancel support; Quit cancels them.
- Try it remembers Default voice and avoids stale playback after an output-device change.
  Apple Speech handles cancellation during decoding and disconnects clients that stop reading;
  abandoned Kyutai transcriptions release the backend.
- `just app-open` quits the bundle identifier used by the build.

See [architecture and lifecycle details](docs/architecture.md) for the implementation and
[the original release](https://github.com/vr000m/pipecat-local-tts-server/releases/tag/v0.7.0)
for the inherited release record.
