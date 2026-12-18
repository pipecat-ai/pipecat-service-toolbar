import Foundation
import Testing

@testable import PipecatToolbarCore

@MainActor
struct ModelControlAuthorizationTests {
    @Test func clientsPersistIndependentlyWithoutPlaintextSecrets() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ModelControlAuthorization(defaults: defaults)
        #expect(!store.enabled)
        store.enabled = true
        let first = store.issue(name: "reader")
        let second = store.issue(name: "editor")
        #expect(first.token != second.token && first.id != second.id)
        for token in [first.token, second.token] {
            #expect(token.utf8.count >= 32)
            #expect(store.accepts("Bearer " + token))
            let saved = try PropertyListSerialization.data(
                fromPropertyList: defaults.persistentDomain(forName: suite) ?? [:], format: .xml, options: 0)
            #expect(saved.range(of: Data(token.utf8)) == nil)
            for case let bytes as Data in (defaults.persistentDomain(forName: suite) ?? [:]).values {
                #expect(bytes.range(of: Data(token.utf8)) == nil)
            }
        }
        for invalid in [nil, "", "Bearer ", first.token, "Basic " + second.token, "Bearer invalid"] {
            #expect(!store.accepts(invalid))
        }
        let restored = ModelControlAuthorization(defaults: defaults)
        #expect(restored.accepts("Bearer " + first.token))
        restored.revoke(first.id)
        #expect(!restored.accepts("Bearer " + first.token))
        #expect(restored.accepts("Bearer " + second.token))
        restored.enabled = false
        #expect(!restored.accepts("Bearer " + second.token))
    }

    @MainActor final class World {
        let suite = UUID().uuidString
        let defaults: UserDefaults
        let credentials: ModelControlAuthorization
        let host = ServiceDriverTests.FakeHost(environment: OfflineStartTests.CacheFixture(cached: true, qualified: true))
        let process = ServiceDriverTests.FakeProcess()
        let wanted = MemoryWantedStore()
        let lastUsed = MemoryLastUsedStore()
        let driver: ServiceDriver
        var phase: AppPhase = .ready
        var generation: UInt64 = 1
        var replacement: LifecycleState?
        var duringProbe: () async -> Void = {}
        var stateReads = 0
        var count: ClientCount = .known(0)
        var probes = 0
        var starts = 0
        var stops = 0

        init() {
            defaults = UserDefaults(suiteName: suite)!
            credentials = ModelControlAuthorization(defaults: defaults)
            driver = ServiceDriverTests().recordingDriver(lastUsed, host: host, service: .tone, process: process) {
                [wanted] in $0.wanted = wanted
            }
        }

        func cleanup() {
            process.exit(0)
            defaults.removePersistentDomain(forName: suite)
        }

        func respond(_ method: String, _ target: String, _ header: String?) async -> ModelAPIResponse {
            if method == "GET" {
                return ModelAPI.respond(method: method, target: target, phase: phase, states: [.tone: driver.state],
                    usage: .init(generation: generation, observedAt: nil, counts: [:]), qualifiedStarts: [.tone])
            }
            guard method == "POST" else { return .error(405, "method_not_allowed") }
            return await ModelAPI.control(target: target, authorization: header, credentials: credentials,
                phase: { self.phase }, generation: { self.generation },
                state: { service in
                    self.stateReads += 1
                    return service == .tone ? self.replacement ?? self.driver.state : nil
                },
                probe: { running in
                    #expect(running.pid == self.driver.state.running?.pid)
                    self.probes += 1
                    await Task.yield()
                    await self.duringProbe()
                    return self.count
                }, start: { _ in
                    self.starts += 1
                    return self.driver.requestAPIStart()
                }, stop: { _, owner in
                    self.stops += 1
                    return self.driver.requestAPIStop(expected: owner)
                })
        }
    }

    @Test func authenticatedRoutesUseDriverAndRejectOtherOperations() async throws {
        let world = World()
        defer { world.cleanup() }
        await world.driver.refresh()
        let files = try DiscoveryFixture()
        defer { try? files.remove() }
        let socket = try ModelAPISocket(path: files.socket) { method, target, header in
            await world.respond(method, target, header)
        }
        defer { socket.stop() }
        world.credentials.enabled = true
        let first = world.credentials.issue(name: "first")
        let second = world.credentials.issue(name: "second")
        world.credentials.revoke(first.id)
        func python(_ script: String) async throws {
            try await Task.detached { try files.python(script) }.value
        }
        let setup = """
            target = "/v1/models/tone"
            valid = {"Authorization": "Bearer \(second.token)"}
            def post(action, headers=valid):
                return request(target + "/" + action, "POST", headers)[0]
            """
        try await python(setup + """

            for headers in [{}, {"Authorization":"Bearer invalid"}, {"Authorization":"Bearer \(first.token)"}]:
                assert post("start", headers) == 401
            for route in ["/v1/quit", target + "/install", target + "/remove", target + "/download", target + "/upgrade"]:
                assert request(route, "POST", valid)[0] in (404,405)
            assert request(target+"/start?token=\(second.token)", "POST")[0] >= 400
            row = request(target)[1]
            assert row["apiStartAvailable"] is True and row.get("apiStartDenialReason") is None
            assert "\(second.token)" not in json.dumps(row)
            """)
        world.credentials.enabled = false
        try await python(setup + "\nassert post('start') == 403")
        #expect(world.starts == 0 && world.stops == 0 && world.probes == 0)
        world.credentials.enabled = true
        try await python(setup + """

            assert post("stop") == 200
            assert post("start") == 202
            assert post("start") == 202
            assert post("stop") == 409
            """)
        world.process.emit(#"{"event":"ready","port":8665,"rate":24000,"pid":77}"#)
        await ServiceDriverTests().until { world.driver.state.phase == .running }
        try await python(setup + "\nassert post('start') == 200\nassert post('stop') == 202")
        await ServiceDriverTests().until { world.driver.state.phase == .installed }
        try await python(setup + "\nassert post('stop') == 200")
        #expect(world.probes == 1 && world.process.stops == 1)
        #expect(world.wanted.current.isEmpty && world.lastUsed.writes.isEmpty && world.host.externalProbes.isEmpty)
    }

    @Test func concurrentStopsShareObservationAndRecheckEachCredential() async throws {
        let world = World()
        defer { world.cleanup() }
        await world.driver.refresh()
        world.credentials.enabled = true
        let first = world.credentials.issue(name: "first")
        let second = world.credentials.issue(name: "second")
        #expect(world.driver.requestAPIStart() == .accepted)
        world.process.emit(#"{"event":"ready","port":8665,"rate":24000,"pid":77}"#)
        let harness = ServiceDriverTests()
        await harness.until { world.driver.state.phase == .running }

        let gate = AsyncStream<Void>.makeStream()
        world.duringProbe = { for await _ in gate.stream {} }
        let target = "/v1/models/tone/stop"
        let pending = Task { await world.respond("POST", target, "Bearer " + first.token) }
        await harness.until { world.probes == 1 }
        let opposite = await world.respond("POST", "/v1/models/tone/start", "Bearer " + second.token)
        #expect(opposite.status == 409 && world.starts == 0)
        let reads = world.stateReads
        let joining = Task { await world.respond("POST", target, "Bearer " + second.token) }
        await harness.until { world.stateReads > reads }
        world.credentials.revoke(first.id)
        gate.continuation.finish()
        #expect(await pending.value.status == 401)
        #expect(await joining.value.status == 202)
        await harness.until { world.driver.state.phase == .installed }
        #expect(world.probes == 1 && world.stops == 1 && world.process.stops == 1)
    }

    enum Change: CaseIterable { case busy, unknown, replacement, revoked, disabled, resetting, shutdown, generation }
    @Test(arguments: Change.allCases)
    func deniedStopPreservesOwner(change: Change) async throws {
        let world = World()
        defer { world.cleanup() }
        await world.driver.refresh()
        world.credentials.enabled = true
        let client = world.credentials.issue(name: "test")
        #expect(world.driver.requestAPIStart() == .accepted)
        world.process.emit(#"{"event":"ready","port":8665,"rate":24000,"pid":77}"#)
        await ServiceDriverTests().until { world.driver.state.phase == .running }
        let owner = try #require(world.driver.state.server)
        world.duringProbe = {
            switch change {
            case .busy: world.count = .known(1)
            case .unknown: world.count = .unknown
            case .replacement:
                world.replacement = world.driver.state
                world.replacement?.server = ServerID(999)
            case .revoked: world.credentials.revoke(client.id)
            case .disabled: world.credentials.enabled = false
            case .resetting: world.phase = .resetting
            case .shutdown: world.phase = .shuttingDown
            case .generation: world.generation += 1
            }
        }
        defer { world.duringProbe = {} }
        let response = await world.respond("POST", "/v1/models/tone/stop", "Bearer " + client.token)
        let expected = switch change {
        case .busy, .replacement: 409
        case .revoked: 401
        case .disabled: 403
        case .unknown, .resetting, .shutdown, .generation: 503
        }
        #expect(response.status == expected)
        #expect(world.probes == 1 && world.stops == 0)
        #expect(world.driver.state.server == owner && world.driver.state.phase == .running && world.process.stops == 0)
    }
}
