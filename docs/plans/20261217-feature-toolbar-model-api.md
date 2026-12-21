# First-party local model API

**Status**: Implementation complete. Pre-merge review in progress.
**Component**: Service lifecycle
**Plan format**: 2
**Branch**: feature/toolbar-model-api
**Created**: 2026-12-17
**Completed**: Pending final review

## Objective

Give local applications a stable Swift-hosted discovery API for installed toolbar-managed speech models. Share the same connection counts with the menu. Introduce opt-in authenticated lifecycle control in a later release.

## Requirements

- Serve versioned JSON over a per-user Unix-domain socket while the toolbar runs. List installed catalog variants and report readiness, config and usable speech endpoints. Exclude externally managed listeners. Missing toolbar and empty inventory must be distinguishable.
- Expose an inclusive per-model connection count, including Try It, with observation time and explicit unknown state. A connected filter matches positive counts. A connection can be idle. Keep existing quit-guard semantics.
- Later allow revocable client tokens to authorize idempotent start/stop only. Installation, runtime upgrades, weight downloads, removal and application quit stay outside the API.

## Implementation Checklist

### Phase 1: Measure owned connections

**Impl files:** `Sources/PipecatToolbarCore/ConnectionCount.swift`, `Sources/PipecatToolbarCore/PortProbe.swift`, `Sources/PipecatToolbarCore/ServiceUsageSampler.swift`
**Test files:** `Tests/PipecatServiceToolbarTests/ConnectionCountTests.swift`, `Tests/PipecatServiceToolbarTests/ConnectionCountLiveTests.swift`, `Tests/PipecatServiceToolbarTests/ServiceUsageSamplerTests.swift`
**Test command:** `swift test`

- Add inclusive and quit-adjusted views of one parsed sample. Preserve the existing quit caller and its synchronous deadline. Implement the generation-aware sampler before either discovery consumer uses it.

### Phase 2: Ship read-only discovery and menu counts

**Impl files:** `Sources/PipecatToolbarCore/AppPaths.swift`, `Sources/PipecatToolbarCore/ModelAPI.swift`, `Sources/PipecatToolbarCore/ModelAPISocket.swift`, `Sources/PipecatServiceToolbar/App/ToolbarApp.swift`, `Sources/PipecatServiceToolbar/State/AppModel.swift`, `Sources/PipecatServiceToolbar/Views/PanelView.swift`, `README.md`, `docs/architecture.md`, `docs/usage.md`, `docs/model-api.md`, `AGENTS.md`
**Test files:** `Tests/PipecatServiceToolbarTests/ModelAPITests.swift`, `Tests/PipecatServiceToolbarTests/ModelAPISocketTests.swift`
**Test command:** `swift test`

- Wire the app-owned listener and sampler into the menu and GET routes. Document the socket, schema, errors and a Python client example. Release discovery independently with only GET handlers.

### Phase 3: Qualify restricted lifecycle intents

**Impl files:** `Sources/PipecatToolbarCore/ServiceLifecycle.swift`, `Sources/PipecatToolbarCore/ServiceDriver.swift`, `Sources/PipecatToolbarCore/EnvironmentManager.swift`, `Sources/PipecatServiceToolbar/State/ServiceModel.swift`
**Test files:** `Tests/PipecatServiceToolbarTests/ServiceLifecycleTests.swift`, `Tests/PipecatServiceToolbarTests/ServiceDriverTests.swift`, `Tests/PipecatServiceToolbarTests/OfflineStartTests.swift`
**Test command:** `swift test`

- Establish per-backend offline evidence and add explicit API-origin lifecycle intents. Exercise denied side effects and delayed probes before exposing write routes.

### Phase 4: Release opt-in control

**Impl files:** `Sources/PipecatToolbarCore/ModelAPI.swift`, `Sources/PipecatToolbarCore/ModelControlAuthorization.swift`, `Sources/PipecatServiceToolbar/State/AppModel.swift`, `Sources/PipecatServiceToolbar/Views/PanelView.swift`, `docs/model-api.md`, `docs/usage.md`, `docs/architecture.md`
**Test files:** `Tests/PipecatServiceToolbarTests/ModelAPITests.swift`, `Tests/PipecatServiceToolbarTests/ModelAPISocketTests.swift`, `Tests/PipecatServiceToolbarTests/ModelControlAuthorizationTests.swift`
**Test command:** `swift test`

- Deliver token issuance, revocation, control routes and busy-stop handling together. Gate this release on the control matrix below.

## Technical Specifications

### Discovery contract

- Serve HTTP/1.1 JSON over the Unix socket. GET /v1/models lists installed service variant IDs, kind, installation state and runtime state. GET /v1/models/{id} returns one row. GET /v1/models/{id}/config returns catalog model ID, protocol, streaming capability, configured port and applicable audio format. Identify defaults separately from runtime-confirmed values. Publish a connectable URL only for an owned ready listener.
- Support kind, state and connected=true filters together. Exclude external listeners even on a catalog port. An installed variant may still report a port conflict. Unknown/uninstalled IDs return 404. A ready inventory with no installations returns 200 and an empty list.
- Bind after the single-instance check. Use AppPaths.supportDir/api/v1.sock with a private 0700 api directory and 0600 socket. Document the standard support path and test override. Check the Darwin socket path length before bind and report an explicit setup error. Serialize bind/recovery with a per-directory exclusive lock held for the listener lifetime. Validate ownership and type, refuse symlinks and live peers, recover only a verified stale socket. Unlink only the socket identity this instance bound, before releasing the lock. A missing/refused socket means toolbar unavailable; distinguish permission and setup errors.
- AppModel gates discovery on completed inventory refresh. Bootstrap pending, failed bootstrap, reset and shutdown return distinct 503 codes while the listener can respond. Invalidate inventory and usage generations before reset or shutdown. Reject new lifecycle requests during those phases and recheck the app generation at each asynchronous handoff.

### Integration Seams

- AppModel owns one sampler for all owned ready listeners. Batch ports in one background probe. Both menu and API consume one immutable generation-tagged snapshot. Opening the menu or reading usage triggers a refresh if its sample is older than two seconds. While the menu is visible, refresh every two seconds. Concurrent reads join an in-flight probe. With the menu closed and no requests, polling can sleep.
- Timestamp observations at probe start. Use monotonic time for age and expose UTC observedAt. After five seconds, or following a probe failure or generation change, expose null connectionCount (unknown) until a fresh sample arrives. A stopped service has zero connections and no live endpoint. connected=true selects only known positive counts. The sampler observes established transport connections, including idle sockets and Try It. Short sessions between samples can go unseen.
- ServiceLifecycle and ServiceDriver remain the lifecycle owners. An API-origin transition neither edits restore membership nor records last-used menu preferences. Preserve ordinary user and restore behavior. An API stop of a previously user-selected restore service therefore allows it to return at next launch.
- Require a current environment and complete weights before API start. Bypass every install, upgrade, prefetch and external-adoption path. A cache check alone cannot constrain a backend after launch. Qualify each pinned runtime using a documented offline launch mechanism and isolated empty, partial and complete caches. Verify attempted fetches as well as cache writes. Include native Apple Speech readiness and asset acquisition. Disable API start for any unqualified backend or changed pin pending requalification. Expose capability and reason in discovery.
- Later add POST /v1/models/{id}/start and /stop. Default control off. Issue independent high-entropy bearer credentials from the toolbar, display each secret once, store protected verifiers, and support individual revocation. Disabling control rejects all writes. Never include credentials in discovery, URLs or logs. Authenticate before dispatch. An authenticated repeat at the requested state succeeds. Coalesce identical in-flight intents, return 202 while transitioning, and let callers poll the model detail. Opposing transitions return a conflict.
- For stop, take a new inclusive observation after authorization, independent of the discovery cache. Revalidate opt-in, credential, app phase and service identity immediately before dispatch. Return a conflict for positive usage or replaced ownership and a retriable unavailable result for unknown usage. A zero sample permits stop of that generation. A new client can still connect between sampling and termination.

## Architecture & Call Flow

```mermaid
graph LR
  Client[Local application] -->|Unix socket| API[Swift API in toolbar]
  API --> State[Catalog and lifecycle owner]
  UI[Menu bar] --> State
  State --> Usage[Owned listener counts]
  State -->|Supervises| Speech[Speech service]
  Client -->|Speech WebSocket| Speech
```

```mermaid
sequenceDiagram
  participant C as Client
  participant T as Toolbar
  participant S as Speech service
  C->>T: List ready models
  T-->>C: Config link, endpoint and observed connection count
  C->>S: Open speech WebSocket
  C->>T: Request authenticated stop
  T->>T: Check ownership and fresh inclusive count
  T-->>C: Conflict while connected
```

| Step | Trigger | Enters context | Cleared/persisted | Turn boundary |
|---|---|---|---|---|
| Discover | Local GET | Catalog, ownership, readiness, latest count | Snapshot belongs to one runtime generation | Response |
| Use | Speech connection | Established connection on owned listener | Count observed on next eligible sample | Independent WebSocket |
| Control | Authenticated POST | Token authorization, current lifecycle and stop guard | Retain credential until revoked; discard request checks | Response or operation completion |

## Testing Notes and Acceptance Criteria

| Gate | Required evidence |
|---|---|
| Discovery release | Drive public routes through a temporary Unix socket. Distinguish absent toolbar, empty inventory, bootstrap pending/failed, reset and shutdown. Cover installed stopped, ready, uninstalled, port conflict and external listeners. Validate config and endpoint fields. Send write requests and assert no lifecycle effects. Exercise stale socket recovery, live-peer refusal and owned cleanup. |
| Usage | Connect Try It and one external client. The same fixture yields menu/API = 2 and quit = 1. Disconnect each and exercise zero, unknown, timestamp and connected filtering. With a controlled clock, test cache reuse, coalescing, refresh and expiry with the panel open and closed. |
| Start | Record allowed/denied capability for every pinned backend. In isolated caches verify complete weights can start offline and incomplete weights fail without downloads. Assert no environment refresh, install, external adoption or preference writes. Verify user actions still update restore and last-used state. |
| Stop | Suspend a zero-count probe, replace the listener on the same port, then resume. The replacement survives and neither consumer publishes the old sample. Exercise busy, unknown, shutdown, reset, revocation during the probe, already stopped and stable owned zero. |
| Control release | Exercise disabled control, two distinct clients, absent/invalid/revoked tokens, independent revocation, repeated and opposing requests. Verify install, removal and application quit are unreachable. Confirm normal menu actions and inference still work. |
| Integration | From Python, discover ready STT, read config and open the returned speech endpoint without a hard-coded port. Use temporary app state and test assets. Run the repository Python, Swift and app-build gates before each release PR. |

<!-- reviewed: 2026-12-18 @ 4cd8967ffa914ecace61afa90f497cf2a00e042e -->

## Progress

- [x] Phase 1: Measure owned connections
- [x] Phase 2: Ship read-only discovery and menu counts
- [x] Phase 3: Qualify restricted lifecycle intents
- [x] Phase 4: Release opt-in control

## Findings

**2026-12-18 — socket location correction.** The accepted client endpoint is now
`~/.pipecat-service-toolbar/api/v1.sock`, superseding the Application Support
location in the reviewed discovery contract. The sibling lock shares the
private API directory. See [client documentation](../model-api.md).

Phase 1 follow-up (2026-12-18). Supply the ready listener PID for each owned port. Inclusive counts match that PID and the service’s configured loopback endpoint. Changing the PID invalidates any in-flight sample for that port. Measure sample age with Swift’s ContinuousClock so the refresh and expiry intervals include system sleep.

The design incorporates review findings 1–13. Socket and discovery tests cover 1, 7 and 8. Control rollout and offline qualification cover 2, 5 and 10. Origin-specific preference handling covers 3. The sampler and count fixtures cover 4, 6, 9, 11 and 12. The delayed-probe test covers 13.

## Offline start qualification, macOS 27.2.1 arm64, 2026-12-18

The toolbar TTS pin was 0.10.1 and STT pin was 0.7.2. Runs used fresh temporary HOME, HF and Moonshine cache paths, empty versus incomplete cache contents, and APFS clones of available model caches. A macOS Seatbelt profile denied outbound connections and confined writes to the temporary directory. Every run instrumented Python URL, address resolution and connect attempts, and compared cache file paths, sizes and mtimes before and after launch. These hooks cannot measure attempted network access by native libraries. An observed loopback address resolution is part of opening the supervised listener.

| Runtime | Empty and partial | Available full-cache candidate | Disposition |
|---|---|---|---|
| Tone | Ready | Ready | Qualified for verified fresh bundled installs only. A new tone-only CPython 3.12.14 environment used the bundled TTS wheel (SHA256 52be38c2732158e999d27f9d7c1770cad43f97bbf123bbeeab80ce4f5ce7fb2d), exact constraints (f684e8ce29c76c45e30a0c6082d01837de474158cf6d80f55852d1003c96fe88) and websockets 17.4. Instrumented launches recorded only loopback resolution and zero cache changes. Repeated launches using the production file-write and network-outbound deny profile with isolated Python -I -B served 14400 PCM bytes on each of the three cache fixtures. Tone has no model weights. |
| Moonshine | DNS request to download.moonshine.ai, one changed cache file each | Ready, no observed remote attempt or cache change | Denied |
| Nemotron | Failed with HF offline, no cache changes | Ready, no observed remote attempt or cache change | Denied pending validation of native fetch attempts and inference under the production restriction |
| Cohere, Cohere Nano | Failed with HF offline | Available cache clones failed LocalEntryNotFoundError; complete fixture unverified | Denied |
| Phonon default, q8, q4, 6.8m, 13.3m, 4.5m | Failed with HF offline | Available cache clones failed LocalEntryNotFoundError, and 4.5m had no full fixture | Denied |
| Kokoro, Pocket TTS, Qwen3 TTS | Failed with HF offline | Ready, zero observed remote attempts or cache changes, using Phonon environment and its overlapping dependencies | Denied pending exact backend environment and inference qualification |
| Voxtral TTS | Failed with HF offline | Missing module in Phonon environment | Denied |
| Dia, Fish TTS | Failed with HF offline | No ready event within 12 s in Phonon environment | Denied |
| Whisper, Kyutai, Parakeet | Missing engine extras in Nemotron environment | Same result. Other Whisper sizes and Kyutai 2.6B inherit denial. Sibling repo environments have older server pins. | Denied |
| Apple Speech | Live SpeechTranscriber status for en_US was supported, meaning assets absent | No isolated system asset store. No acquisition was requested or installed on the host. | Denied |

## Issues & Solutions

Backend offline guarantees require qualification during implementation. Unsupported runtimes remain discoverable.

## Final Results

All four implementation phases have checkpoints. The local CI-equivalent checks passed on 2026-12-19, including the receipt-required Swift suite and the app build.
The implementation-review follow-ups now cover shared stop dispatch and reservation lifetime,
qualified Tone retry after bind failure, and required receipt checks in macOS CI. AppModel
integration tests cover polling deadlines, closed-panel idle behavior, and discovery and panel
counts from a single probe. An opt-in test also compares both consumers with the live quit count.

## Control authorization decision (2026-12-19)

The macOS user account is the trust boundary for [client control](../model-api.md#client-control).
Keep the opt-in setting and client verifiers in toolbar preferences and retain existing approvals until revoked.

A future version could store both the opt-in setting and client approvals in a Keychain item
restricted to the toolbar. Before adopting that design, decide how existing clients renew
approval and how development, tester, and release builds retain access across upgrades.

## Start intent review follow-up (2026-12-19)

Reserve a start in the service driver from the beginning of offline qualification until
all callers have received a result. Concurrent callers share the qualification and its
dispatch outcome, subject to each caller's authorization and the current app generation.
A stop during the reservation returns a transition conflict. Both discovery and the
idempotent start response check subprocess liveness during exit-event drain.


## Review follow-up (2026-12-20)

Restore membership remains governed exclusively by the exhaustive `WantedTransition`
policy. API intent kinds are distinct and the pre-event API-launch origin selects
the preserve rule for ready, launch failure and exit. A user Stop retains its ordinary
membership effect. The stop controller acknowledges an already-stopping owned
server after validating authorization and ownership, even when its earlier probe
can no longer establish zero usage. The app sampler retains invalidated and independent
stop probes until they return, closes probe admission on quit, and drains them
before shutdown completes. Discovery compares the candidate lifecycle state across
qualification to catch receipt-invalidating transitions that retain the service ID.


**2026-12-20 — discovery sequence correction.** The list response in the reviewed
sequence returns the service ID, endpoint and observed connection count, with
capability fields. Clients construct the config route as `/v1/models/{id}/config`
from that ID, as in the Python example in the [model API guide](../model-api.md).
No config link field is part of the response schema.


**2026-12-20 — listener and stop verification.** Include listening sockets in the
shared established-connection probe. A known usage count and advertised endpoint
require a fresh exact loopback listener owned by the sampled PID; the quit-adjusted
view continues to count only established sockets. Native listener liveness is checked
before publication and stop dispatch. A completed explicit Stop records the stopped
server ID while the installation remains stopped, so a concurrent API Stop can
acknowledge it after authorization and generation checks. A metadata refresh may
change stopped installation status without invalidating the completion; conflicting
lifecycle work clears it. Qualification fixture expectations depend
on the staged pin digests; a future pin receives the ordinary interpreter selector
and no receipt until independently qualified.

2026-12-20 review follow-up. The observed listener must name the supervised
direct child (or the in-process native server) and its configured port.
Missing supervised PID defaults to the launched child PID. Repeated start of
a running service takes a fresh sample through the shared usage sampler and
rechecks the same owner and authorization before acknowledging readiness.
An API-origin bind failure records a port conflict without external adoption.


2026-12-20 review follow-up. One target classifier selects the known discovery or
exact control route before method validation. Wrong methods on known paths return
405 with response-owned Allow metadata before authorization, app readiness,
qualification or sampling. Unmatched POST retains control authorization and
readiness precedence, and malformed discovery retains its GET phase gate.
Stop admission checks the driver's start reservation before any usage probe,
as well as the existing dispatch guard.

2026-12-20 targeted closure follow-up. Ordinary fresh Tone installs retry the
standard Python 3.12 selector if provisioning the exact qualified interpreter
fails. The fallback earns no offline qualification receipt. Joined stop callers
acknowledge an explicitly completed stop for the same owner after revalidation.
HEAD responses preserve status and method metadata without response content.
