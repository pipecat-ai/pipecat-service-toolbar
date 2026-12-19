#if DEBUG
import Foundation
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
