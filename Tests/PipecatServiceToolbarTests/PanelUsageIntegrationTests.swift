#if DEBUG
import Foundation
import Observation
import Testing

@testable import PipecatServiceToolbar
@testable import PipecatToolbarCore

@MainActor
struct PanelUsageIntegrationTests {
    private struct NoExternalListeners: HelloProber {
        func probe(port: Int) async -> ExternalProbe.Outcome { .unreachable }
    }

    private final class Fixture: @unchecked Sendable {
        let origin = ContinuousClock.now
        private let lock = NSLock()
        private var elapsed = Duration.zero
        private var samples: [ConnectionCountSample] = []
        private var notified = false
        func notify() { lock.withLock { notified = true } }
        var wasNotified: Bool { lock.withLock { notified } }

        var instant: ContinuousClock.Instant { lock.withLock { origin + elapsed } }
        func advance(_ duration: Duration) { lock.withLock { elapsed += duration } }

        func probe(_ owners: [Int: Int32]) -> [Int: ClientCount] {
            lock.withLock {
                let sample = ConnectionCount.sample(
                    lsofOutput: samples.isEmpty ? ConnectionCountTests.loopback : "",
                    ports: Array(owners.keys), appPid: 205, owners: owners)
                samples.append(sample)
                elapsed += .seconds(1)
                return sample.inclusive
            }
        }

        var history: [ConnectionCountSample] { lock.withLock { samples } }
    }

    @Test func revocationOnlyDismissesTheTokenBelongingToThatClient() {
        let issued = IssuedModelToken(id: UUID(), token: "fixture-token")
        #expect(issued.remaining(afterRevoking: UUID())?.token == issued.token)
        #expect(issued.remaining(afterRevoking: issued.id) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func discoveryRejectsInventoryChangesDuringQualification() async throws {
        let files = try DiscoveryFixture()
        defer { try? files.remove() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let started = AsyncStream<Set<Service>>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let app = AppModel(paths: .standard(supportOverride: files.root), prober: NoExternalListeners(),
            preferences: defaults, qualificationProbe: { candidates in
                started.continuation.yield(candidates)
                if !candidates.contains(.tone) {
                    for await _ in release.stream { break }
                }
                return candidates.intersection([.tone])
            })
        app.finishPreviewBootstrap()
        func install(_ service: Service) {
            var state = LifecycleState(info: service.info)
            state.phase = .installed
            state.environment = .ready(ServiceLifecycleTests.marker)
            state.requested = true
            app.model(service).driver.setPreviewState(state)
        }
        install(.kokoro)
        try app.startModelAPI(path: files.socket)
        let get = Task.detached { try files.python("assert request('/v1/models') == (503, {'error': 'generation_changed'})") }
        var starts = started.stream.makeAsyncIterator()
        #expect(await starts.next() == [.kokoro])
        install(.tone)
        release.continuation.yield()
        try await get.value
        try await Task.detached { try files.python("""
            status, body = request('/v1/models')
            assert status == 200
            tone = next(row for row in body['models'] if row['id'] == 'tone')
            assert tone['apiStartAvailable'] is True and tone['apiStartDenialReason'] is None
            """) }.value
        await app.shutdownAll()
    }

    @Test func malformedDiscoveryNeverQualifies() async throws {
        let files = try DiscoveryFixture()
        defer { try? files.remove() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppModel(paths: .standard(supportOverride: files.root), prober: NoExternalListeners(),
            preferences: defaults, qualificationProbe: { _ in
                Issue.record("Invalid discovery request reached qualification")
                return [.tone]
            })
        app.finishPreviewBootstrap()
        var state = LifecycleState(info: Service.tone.info)
        state.phase = .installed
        state.environment = .ready(ServiceLifecycleTests.marker)
        state.requested = true
        app.model(.tone).driver.setPreviewState(state)
        try app.startModelAPI(path: files.socket)
        try await Task.detached { try files.python("""
            for route in ["/v1/models?kind=invalid", "/v1/models/tone?connected=true", "/v1/models#bad"]:
                assert request(route)[0] == 400
            """) }.value
        await app.shutdownAll()
    }

    @Test func wrongMethodsOnKnownRoutesNeverReachAppWork() async throws {
        let files = try DiscoveryFixture()
        defer { try? files.remove() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture()
        let app = AppModel(paths: .standard(supportOverride: files.root), prober: NoExternalListeners(),
            preferences: defaults, sampler: ServiceUsageSampler(probe: { fixture.probe($0) }), qualificationProbe: { _ in
                Issue.record("Wrong method reached qualification")
                return []
            })
        try app.startModelAPI(path: files.socket)
        let token = app.controlCredentials.issue(name: "fixture").token
        for ready in [false, true] {
            if ready {
                app.finishPreviewBootstrap()
                var state = ServiceLifecycleTests.state(.running, server: ServerID(1))
                state.running = .init(pid: 4242, port: state.port, rate: 24000, model: nil, since: Date())
                app.model(.tone).driver.setPreviewState(state)
            }
            for enabled in [false, true] {
                app.controlCredentials.enabled = enabled
                let appReady = ready ? "True" : "False"
                let controlEnabled = enabled ? "True" : "False"
                try await files.pythonAsync("""
                    def wire(route, method, headers):
                        client = Client("localhost")
                        try:
                            client.request(method, route, headers=headers)
                            response = client.getresponse()
                            return response.status, response.getheader("Allow"), response.getheader("WWW-Authenticate"), json.load(response)
                        finally:
                            client.close()
                    for route, allowed in [("/v1/models", "GET"), ("/v1/models?kind=tts", "GET"),
                                            ("/v1/models?kind=invalid", "GET"), ("/v1/models/tone", "GET"),
                                            ("/v1/models/tone/config", "GET"), ("/v1/models/tone/start", "POST"),
                                            ("/v1/models/tone/stop", "POST")]:
                        for method in ["GET", "POST", "PUT", "DELETE", "PATCH"]:
                            if method == allowed:
                                continue
                            for headers in [{}, {"Authorization": "Bearer invalid"}, {"Authorization": "Bearer \(token)"}]:
                                assert wire(route, method, headers) == (405, allowed, None, {"error": "method_not_allowed"}), (route, method)
                    for route, read_status in [("/v1/models/missing", 404),
                                               ("/v1/models/tone/start?x=1", 400),
                                               ("/v1/models#fragment", 400)]:
                        assert wire(route, "GET", {})[:3] == (read_status if \(appReady) else 503, None, None)
                        assert wire(route, "DELETE", {})[:3] == (405, "GET", None)
                        for authorized, headers in [(False, {}), (False, {"Authorization":"Bearer invalid"}),
                                                     (True, {"Authorization":"Bearer \(token)"})]:
                            status = 403 if not \(controlEnabled) else 401 if not authorized else 404 if \(appReady) else 503
                            assert wire(route, "POST", headers)[:3] == (status, None, "Bearer" if status == 401 else None)
                    """)
            }
        }
        #expect(fixture.history.isEmpty)
        await app.shutdownAll()
    }

    enum InstallationChange: CaseIterable { case none, refresh, install, remove, environmentRead }
    @Test(.timeLimit(.minutes(1)), arguments: InstallationChange.allCases)
    func discoveryRejectsChangedInstallationEpoch(change: InstallationChange) async throws {
        let files = try DiscoveryFixture()
        defer { try? files.remove() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let app = AppModel(paths: .standard(supportOverride: files.root), prober: NoExternalListeners(),
            preferences: defaults, qualificationProbe: { _ in
                started.continuation.finish()
                for await _ in release.stream {}
                return [.tone]
            })
        app.finishPreviewBootstrap()
        var state = LifecycleState(info: Service.tone.info)
        state.phase = .installed
        state.environment = .ready(ServiceLifecycleTests.marker)
        state.requested = true
        app.model(.tone).driver.setPreviewState(state)
        try app.startModelAPI(path: files.socket)
        let expected = change == .none ? 200 : 503
        let get = Task.detached { try files.python("assert request('/v1/models/tone')[0] == \(expected)") }
        for await _ in started.stream {}
        switch change {
        case .none: break
        case .refresh: _ = ServiceLifecycle.reduce(&state, .refreshRequested)
        case .install: _ = ServiceLifecycle.reduce(&state, .installRequested(managerAvailable: true))
        case .remove: _ = ServiceLifecycle.reduce(&state, .removeRequested(deleteModel: true, managerAvailable: true))
        case .environmentRead: _ = ServiceLifecycle.reduce(&state, .environmentRead(.missing, epoch: state.epoch))
        }
        #expect(state.isInstalled)
        app.model(.tone).driver.setPreviewState(state)
        release.continuation.finish()
        try await get.value
        await app.shutdownAll()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func shutdownWaitsForInvalidatedUsageProbe(stopRequest: Bool) async throws {
        let files = try DiscoveryFixture()
        defer { try? files.remove() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let sampler = ServiceUsageSampler(probe: { _ in
            started.continuation.finish()
            // This detached operation intentionally cannot be cancelled by the caller.
            await Task.detached { for await _ in release.stream {} }.value
            return [:]
        })
        let app = AppModel(paths: .standard(supportOverride: files.root), prober: NoExternalListeners(),
            preferences: defaults, sampler: sampler)
        app.finishPreviewBootstrap()
        var state = LifecycleState(info: Service.appleSpeech.info)
        state.phase = .running
        state.native = ServerID(1)
        state.running = .init(pid: 42, port: state.port, rate: 16000, model: nil, since: Date())
        app.model(.appleSpeech).driver.setPreviewState(state)
        let request: Task<Void, Error>?
        if stopRequest {
            app.controlCredentials.enabled = true
            let client = app.controlCredentials.issue(name: "fixture")
            try app.startModelAPI(path: files.socket)
            let route = "/v1/models/" + Service.appleSpeech.rawValue + "/stop"
            request = Task.detached {
                try files.python("assert request('\(route)', 'POST', {'Authorization': 'Bearer \(client.token)'})[0] == 503")
            }
        } else {
            request = nil
            app.panelVisibilityChanged(true)
        }
        for await _ in started.stream {}
        var completed = false
        let shutdown = Task { await app.shutdownAll(); completed = true }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!completed)
        release.continuation.finish()
        await shutdown.value
        #expect(completed)
        try await request?.value
    }

    @Test(.timeLimit(.minutes(1))) func ambiguousPortDoesNotTransferUsageBetweenServices() async throws {
        let files = try DiscoveryFixture()
        defer { try? files.remove() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sampler = ServiceUsageSampler(probe: { owners in
            Dictionary(uniqueKeysWithValues: owners.keys.map { ($0, .known(0)) })
        })
        let app = AppModel(paths: .standard(supportOverride: files.root), prober: NoExternalListeners(),
            preferences: defaults, sampler: sampler)
        app.finishPreviewBootstrap()
        for (service, pid) in [(Service.tone, Int32(42)), (.kokoro, 99)] {
            var state = LifecycleState(info: service.info)
            state.phase = .running
            state.server = ServerID(1)
            state.requested = true
            state.running = .init(pid: pid, port: 19011, rate: 24000, model: nil, since: Date())
            app.model(service).driver.setPreviewState(state)
        }
        try app.startModelAPI(path: files.socket)
        try await Task.detached { try files.python("""
            status, body = request('/v1/models')
            assert status == 200
            rows = {row['id']: row for row in body['models']}
            assert all(rows[k]['endpoint'] is None and rows[k]['connectionCount'] is None for k in ('tone', 'kokoro'))
            """) }.value
        #expect(sampler.snapshot().owners.isEmpty)
        #expect(app.connectionLabel(app.model(.tone)) == "Connections unknown")
        #expect(app.connectionLabel(app.model(.kokoro)) == "Connections unknown")
        await app.shutdownAll()
    }

    @Test(.timeLimit(.minutes(1))) func sampleExpiryInvalidatesObservedConnectionLabelWithoutAnotherProbe() async throws {
        let directory = try DiscoveryFixture()
        defer { try? directory.remove() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = Fixture()
        let deadlines = AsyncStream<ContinuousClock.Instant>.makeStream()
        let expire = AsyncStream<Void>.makeStream()
        let sampler = ServiceUsageSampler(instant: { clock.instant }, probe: { clock.probe($0) })
        let app = AppModel(paths: .standard(supportOverride: directory.root), prober: NoExternalListeners(),
            preferences: defaults, sampler: sampler,
            sleepUntil: { _ in try await Task.sleep(for: .seconds(60)) },
            expirySleepUntil: { deadline in
                deadlines.continuation.yield(deadline)
                for await _ in expire.stream { return }
            })
        app.finishPreviewBootstrap()
        let model = app.model(.tone)
        var state = LifecycleState(info: Service.tone.info)
        state.phase = .running
        state.server = ServerID(1)
        state.running = .init(pid: 162, port: 19011, rate: 24000, model: nil, since: Date())
        model.driver.setPreviewState(state)
        app.panelVisibilityChanged(true)
        var iterator = deadlines.stream.makeAsyncIterator()
        #expect(await iterator.next() == clock.origin + .seconds(5) + .nanoseconds(1))
        let label = withObservationTracking { app.connectionLabel(model) } onChange: {
            clock.notify()
        }
        #expect(label == "2 connections")
        clock.advance(.seconds(5))
        expire.continuation.yield()
        await ServiceDriverTests().until { clock.wasNotified }
        #expect(clock.wasNotified)
        #expect(app.connectionLabel(model) == "Connections unknown")
        #expect(clock.history.count == 1)
        app.panelVisibilityChanged(false)
        await app.shutdownAll()
    }

    @Test(.timeLimit(.minutes(1))) func menuAndSocketUseTheSameTimedObservation() async throws {
        let files = try DiscoveryFixture()
        defer { try? files.remove() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = Fixture()
        let deadlines = AsyncStream<ContinuousClock.Instant>.makeStream()
        let wake = AsyncStream<Void>.makeStream()
        let stopped = AsyncStream<Void>.makeStream()
        let sampler = ServiceUsageSampler(instant: { clock.instant }, probe: { clock.probe($0) })
        let app = AppModel(paths: .standard(supportOverride: files.root), prober: NoExternalListeners(),
            preferences: defaults, sampler: sampler, sleepUntil: { deadline in
                deadlines.continuation.yield(deadline)
                for await _ in wake.stream { return }
                stopped.continuation.finish()
            })
        app.finishPreviewBootstrap()
        let model = app.model(.tone)
        var state = LifecycleState(info: Service.tone.info)
        state.phase = .running
        state.server = ServerID(1)
        state.running = .init(pid: 162, port: 19011, rate: 24000, model: nil, since: Date())
        model.driver.setPreviewState(state)
        try app.startModelAPI(path: files.socket)
        app.panelVisibilityChanged(true)
        var ticks = deadlines.stream.makeAsyncIterator()
        #expect(await ticks.next() == clock.origin + .seconds(2))
        #expect(app.connectionLabel(model) == "2 connections")
        try await Task.detached { try files.python("assert request('/v1/models/tone')[1]['connectionCount'] == 2") }.value
        #expect(clock.history.count == 1)
        #expect(clock.history.first?.quitAdjusted[19011] == .known(1))

        clock.advance(.seconds(1))
        wake.continuation.yield()
        #expect(await ticks.next() == clock.origin + .seconds(4))
        #expect(app.connectionLabel(model) == "0 connections")
        #expect(clock.history.count == 2)
        app.panelVisibilityChanged(false)
        for await _ in stopped.stream {}
        clock.advance(.seconds(8))
        #expect(app.connectionLabel(model) == "Connections unknown")
        #expect(clock.history.count == 2)
        try await Task.detached { try files.python("assert request('/v1/models/tone')[1]['connectionCount'] == 0") }.value
        #expect(app.connectionLabel(model) == "0 connections")
        #expect(clock.history.count == 3)
        await app.shutdownAll()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PIPECAT_TOOLBAR_E2E"] == "1"))
    func liveClientsAgreeAcrossPanelDiscoveryAndQuit() async throws {
        let server = STTWebSocketServer(identity: .init(name: "test", model: nil)) { _, _ in "" }
        let port = try await server.start(port: 0)
        defer { server.stop() }
        let inside = STTClient(port: port)
        _ = try await inside.connect()
        defer { Task { await inside.close() } }
        let outside = try ConnectionCountLiveTests.NCClient(port: port)
        defer { outside.stop() }
        let pid = ProcessInfo.processInfo.processIdentifier
        let files = try DiscoveryFixture()
        defer { try? files.remove() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppModel(paths: .standard(supportOverride: files.root), prober: NoExternalListeners(), preferences: defaults)
        app.finishPreviewBootstrap()
        let model = app.model(.appleSpeech)
        var state = LifecycleState(info: model.info)
        state.phase = .running
        state.native = ServerID(9)
        state.running = .init(pid: pid, port: port, rate: 16000, model: nil, since: Date())
        model.driver.setPreviewState(state)
        try app.startModelAPI(path: files.socket)
        #expect(await ConnectionCountLiveTests.count(port: port, expected: 1) == .known(1))
        app.panelVisibilityChanged(true)
        let route = "/v1/models/" + Service.appleSpeech.rawValue
        try await Task.detached { try files.python("assert request('\(route)')[1]['connectionCount'] == 2") }.value
        #expect(app.connectionLabel(model) == "2 connections")
        app.panelVisibilityChanged(false)
        await app.shutdownAll()
    }
}
#endif
