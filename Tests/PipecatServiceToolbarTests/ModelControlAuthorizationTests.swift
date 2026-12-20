import Foundation
import Synchronization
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
        let host: ServiceDriverTests.FakeHost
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
        var now = ContinuousClock.now
        var probes = 0
        var starts = 0
        var stops = 0

        init(qualified: Bool = true, qualification: @escaping @Sendable () -> Void = {}) {
            host = ServiceDriverTests.FakeHost(environment: OfflineStartTests.CacheFixture(cached: true, qualified: qualified, qualificationHook: qualification))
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
            switch ModelAPI.requestRoute(method: method, target: target, phase: phase) {
            case .rejected(let response): return response
            case .discovery(let route):
                return ModelAPI.respond(route: route, phase: phase, states: [.tone: replacement ?? driver.state],
                    usage: .init(generation: generation, observedAt: nil, counts: [:], owners: [:]), qualifiedStarts: [.tone])
            case .control(let route):
                return await ModelAPI.control(route: route, authorization: header, credentials: credentials,
                    phase: { self.phase }, generation: { self.generation },
                    state: { service in
                        self.stateReads += 1
                        return service == .tone ? self.replacement ?? self.driver.observationState : nil
                    },
                    hasPendingStart: { _ in self.driver.hasPendingAPIStart },
                    instant: { self.now }, probe: { running in
                        #expect(running.pid == (self.replacement ?? self.driver.state).running?.pid)
                        self.probes += 1
                        await Task.yield()
                        await self.duringProbe()
                        return self.count
                    }, start: { _, stillAuthorized in
                        self.starts += 1
                        return await self.driver.requestAPIStart(stillAuthorized: stillAuthorized)
                    }, stop: { _, owner in
                        self.stops += 1
                        return self.driver.requestAPIStop(expected: owner)
                    })
            }
        }
    }

    @Test func routeAdmissionStateSpace() async throws {
        let world = World()
        defer { world.cleanup() }
        await world.driver.refresh()
        let token = world.credentials.issue(name: "fixture").token
        let cases: [(String, ModelAPI.Method?, Int?)] = [
            ("/v1/models", .get, 200), ("/v1/models?kind=invalid", .get, 400),
            ("/v1/models/tone", .get, 200), ("/v1/models/tone/config", .get, 200),
            ("/v1/models/tone?kind=tts", .get, 400),
            ("/v1/models/tone/start", .post, nil), ("/v1/models/tone/stop", .post, nil),
            ("/v1/models/unknown", nil, 404), ("/v1/models/%74one", nil, 404),
            ("/v1/models/tone/%63onfig", nil, 404), ("/v1/models/tone/start?x=1", nil, 400),
            ("/v1/models/tone/stop#frag", nil, 400), ("http://localhost/v1/models", nil, 400),
            ("/v1/models/", nil, 404), ("/v1/models/tone/config/extra", nil, 404),
        ]
        for phase in [AppPhase.ready, .idle, .bootstrapping, .failed("fixture"), .resetting, .shuttingDown] {
            world.phase = phase
            for enabled in [false, true] {
                world.credentials.enabled = enabled
                for (route, allowed, getStatus) in cases {
                    for method in ["GET", "POST", "PUT", "PATCH", "DELETE"] {
                        for authorization in [nil, "Bearer invalid", "Bearer " + token] {
                            let authorized = authorization == "Bearer " + token
                            if allowed == .post && method == "POST" && authorized && enabled && phase == .ready {
                                // Valid lifecycle dispatch has its own integration matrix.
                                continue
                            }
                            let expected: (Int, ModelAPI.Method?)
                            if let allowed, method != allowed.rawValue {
                                expected = (405, allowed)
                            } else if method == "GET" {
                                expected = (phase == .ready ? getStatus! : 503, nil)
                            } else if method == "POST" {
                                let status = !enabled ? 403 : !authorized ? 401 : phase == .ready ? 404 : 503
                                expected = (status, nil)
                            } else {
                                expected = (405, .get)
                            }
                            let response = await world.respond(method, route, authorization)
                            #expect(response.status == expected.0 && response.allowedMethod == expected.1,
                                "phase=\(phase) enabled=\(enabled) authorized=\(authorized) \(method) \(route)")
                        }
                    }
                }
            }
        }
        #expect(world.stateReads == 0)
        world.phase = .ready
        world.credentials.enabled = true
        for state in [
            LifecycleState(info: Service.tone.info),
            ServiceLifecycleTests.state(.external(Service.tone.info.port, .init(backendName: "tone")), server: nil),
        ] {
            world.replacement = state
            for route in ["/v1/models/tone", "/v1/models/tone/config"] {
                #expect(await world.respond("GET", route, nil).status == 404)
                #expect(await world.respond("POST", route, "Bearer " + token).status == 405)
            }
            for action in ["start", "stop"] {
                let route = "/v1/models/tone/" + action
                #expect(await world.respond("POST", route, "Bearer " + token).status == 404)
                #expect(await world.respond("GET", route, nil).status == 405)
            }
        }
        #expect(world.starts == 0 && world.stops == 0 && world.probes == 0)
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
            def wire(route, method, headers=None):
                client = Client("localhost")
                try:
                    client.request(method, route, headers=headers or {})
                    response = client.getresponse()
                    return response.status, response.getheader("Allow"), response.getheader("WWW-Authenticate"), json.load(response)
                finally:
                    client.close()
            """
        try await python(setup + """

            for route, allow in [("/v1/models", "GET"), (target, "GET"), (target + "/config", "GET"),
                                  (target + "/start", "POST"), (target + "/stop", "POST"),
                                  ("/v1/unknown", "GET"), (target + "/start?invalid", "GET")]:
                for method in ["PUT", "DELETE", "PATCH"]:
                    assert wire(route, method) == (405, allow, None, {"error": "method_not_allowed"})
            for route in [target + "/start", target + "/stop", "/v1/unknown"]:
                assert wire(route, "POST") == (401, None, "Bearer", {"error": "unauthorized"})
            for route in ["/v1/models", target, target + "/config"]:
                assert wire(route, "GET")[:3] == (200, None, None)
            assert wire("/v1/unknown", "GET")[:3] == (404, None, None)
            assert wire(target + "/start", "GET")[:3] == (405, "POST", None)
            assert wire("/v1/models", "POST", valid)[:3] == (405, "GET", None)
            assert wire("/v1/models?connected=false", "GET")[:3] == (400, None, None)
            assert wire("/v1/unknown", "POST", valid)[:3] == (404, None, None)

            for headers in [{}, {"Authorization":"Bearer invalid"}, {"Authorization":"Bearer \(first.token)"}]:
                assert wire(target + "/start", "POST", headers) == (401, None, "Bearer", {"error": "unauthorized"})
            for route in ["/v1/quit", target + "/install", target + "/remove", target + "/download", target + "/upgrade"]:
                assert request(route, "POST", valid)[0] in (404,405)
            assert request(target+"/start?token=\(second.token)", "POST")[0] >= 400
            for octet in list(range(32)) + [127]:
                if octet == 9:
                    continue
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as raw:
                    raw.settimeout(5)
                    raw.connect(path)
                    prefix = ("POST " + target + "/start HTTP/1.1\\r\\nHost: localhost\\r\\nAuthorization: " + valid["Authorization"] + "\\r\\nX-Ignored: value").encode()
                    raw.sendall(prefix + bytes([octet]) + b"\\r\\n\\r\\n")
                    response = http.client.HTTPResponse(raw)
                    response.begin()
                    assert response.status == 400
                    assert response.getheader("Allow") is None
                    assert response.getheader("WWW-Authenticate") is None
                    assert json.load(response) == {"error": "bad_request"}
            row = request(target)[1]
            assert row["apiStartAvailable"] is True and row.get("apiStartDenialReason") is None
            assert "\(second.token)" not in json.dumps(row)
            """)
        world.credentials.enabled = false
        try await python(setup + "\nassert wire(target + '/start', 'POST')[:3] == (403, None, None)")
        #expect(world.starts == 0 && world.stops == 0 && world.probes == 0)
        world.credentials.enabled = true
        try await python(setup + """

            assert wire(target + "/stop", "POST", valid)[:3] == (200, None, None)
            assert wire(target + "/start", "POST", valid)[:3] == (202, None, None)
            assert post("start") == 202
            assert post("stop") == 409
            """)
        world.process.emit(#"{"event":"ready","port":8665,"rate":24000,"pid":4242}"#)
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
        #expect(await world.driver.requestAPIStart() == .accepted)
        world.process.emit(#"{"event":"ready","port":8665,"rate":24000,"pid":4242}"#)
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

    @Test func stopCannotWaitOutStartReservation() async throws {
        let world = World()
        defer { world.cleanup() }
        world.credentials.enabled = true
        let client = world.credentials.issue(name: "fixture")
        var state = ServiceLifecycleTests.state(.running, server: ServerID(1))
        state.running = .init(pid: 4242, port: state.port, rate: 24000, model: nil, since: Date())
        let release = AsyncStream<Void>.makeStream()
        var hasPendingStart = true
        let joinedStart = Task {
            for await _ in release.stream {}
            hasPendingStart = false
        }
        var probes = 0
        var stops = 0
        let response = await ModelAPI.control(target: "/v1/models/tone/stop",
            authorization: "Bearer " + client.token, credentials: world.credentials,
            phase: { .ready }, generation: { 1 }, state: { _ in state },
            hasPendingStart: { _ in hasPendingStart }, probe: { _ in
                probes += 1
                release.continuation.finish()
                await joinedStart.value
                return .known(0)
            }, start: { _, _ in .conflict }, stop: { _, _ in
                stops += 1
                return hasPendingStart ? .conflict : .accepted
            })
        release.continuation.finish()
        await joinedStart.value
        #expect(response.status == 409 && probes == 0 && stops == 0)
    }

    @Test func joinedNativeStopsShareDispatchAfterSynchronousOwnerRemoval() async throws {
        let world = World()
        defer { world.cleanup() }
        world.credentials.enabled = true
        let first = world.credentials.issue(name: "first")
        let second = world.credentials.issue(name: "second")
        var state = LifecycleState(info: Service.appleSpeech.info)
        state.phase = .running
        state.requested = true
        state.native = ServerID(1)
        state.running = .init(pid: 42, port: state.port, rate: 16000, model: nil, since: Date())
        let gate = AsyncStream<Void>.makeStream()
        var stops = 0
        func request(_ token: String) async -> Int {
            await ModelAPI.control(target: "/v1/models/\(Service.appleSpeech.rawValue)/stop",
                authorization: "Bearer " + token, credentials: world.credentials,
                phase: { .ready }, generation: { 0 }, state: { _ in state },
                hasPendingStart: { _ in false }, probe: { _ in for await _ in gate.stream {}; return .known(0) },
                start: { _, _ in .conflict }, stop: { _, _ in
                    stops += 1
                    state.phase = .installed
                    state.completedStop = state.native
                    state.native = nil
                    state.running = nil
                    return .completed
                }).status
        }
        let a = Task { await request(first.token) }
        let b = Task { await request(second.token) }
        await ServiceDriverTests().until { world.credentials.checkingStops[.appleSpeech]?.waiters == 2 }
        gate.continuation.finish()
        #expect(await a.value == 200)
        #expect(await b.value == 200)
        #expect(stops == 1)
        #expect(world.credentials.checkingStops.isEmpty)
    }

    enum JoinedStopCompletion: CaseIterable { case stopping, completed, replacement }
    @Test(arguments: JoinedStopCompletion.allCases)
    func joinedSubprocessStopsReflectCurrentCompletion(change: JoinedStopCompletion) async throws {
        let world = World()
        defer { world.cleanup() }
        world.credentials.enabled = true
        let first = world.credentials.issue(name: "first")
        let second = world.credentials.issue(name: "second")
        let owner = ServerID(1)
        var state = ServiceLifecycleTests.state(.running, server: owner)
        state.running = .init(pid: 4242, port: state.port, rate: 24000, model: nil, since: Date())
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        var stops = 0
        var probes = 0
        func request(_ token: String) async -> Int {
            await ModelAPI.control(target: "/v1/models/tone/stop",
                authorization: "Bearer " + token, credentials: world.credentials,
                phase: { .ready }, generation: { 1 }, state: { _ in
                    if stops == 1 {
                        switch change {
                        case .stopping: break
                        case .completed:
                            state.phase = .installed
                            state.completedStop = owner
                            state.server = nil
                            state.running = nil
                        case .replacement:
                            state.phase = .running
                            state.server = ServerID(2)
                        }
                    }
                    return state
                }, hasPendingStart: { _ in false }, probe: { _ in
                    probes += 1
                    for await _ in gate.stream {}
                    return .known(0)
                }, start: { _, _ in .conflict }, stop: { _, _ in
                    stops += 1
                    state.phase = .stopping
                    return .accepted
                }).status
        }
        let a = Task { await request(first.token) }
        let b = Task { await request(second.token) }
        await ServiceDriverTests().until { world.credentials.checkingStops[.tone]?.waiters == 2 }
        #expect(world.credentials.checkingStops[.tone]?.waiters == 2)
        gate.continuation.finish()
        let statuses = await [a.value, b.value].sorted()
        let expected = switch change {
        case .stopping: [202, 202]
        case .completed: [200, 202]
        case .replacement: [202, 409]
        }
        #expect(statuses == expected)
        #expect(stops == 1 && probes == 1)
        #expect(world.credentials.checkingStops.isEmpty)
    }

    @Test(arguments: [ClientCount.known(0), .known(1), .unknown])
    func revokedWaiterCannotReleaseAnotherWaitersReservation(laterCount: ClientCount) async throws {
        let world = World()
        defer { world.cleanup() }
        await world.driver.refresh()
        world.credentials.enabled = true
        let revoked = world.credentials.issue(name: "revoked")
        let valid = world.credentials.issue(name: "valid")
        #expect(await world.driver.requestAPIStart() == .accepted)
        world.process.emit(#"{"event":"ready","port":8665,"rate":24000,"pid":4242}"#)
        let harness = ServiceDriverTests()
        await harness.until { world.driver.state.phase == .running }
        let gate = AsyncStream<Void>.makeStream()
        world.duringProbe = { for await _ in gate.stream {} }
        let first = Task { await world.respond("POST", "/v1/models/tone/stop", "Bearer " + revoked.token) }
        await harness.until { world.probes == 1 }
        let pending = try #require(world.credentials.checkingStops[.tone])
        // Hold a second participant across the first return to force this main-actor interleaving.
        pending.waiters += 1
        world.credentials.revoke(revoked.id)
        gate.continuation.finish()
        #expect(await first.value.status == 401)
        #expect(await world.respond("POST", "/v1/models/tone/start", "Bearer " + valid.token).status == 409)
        world.duringProbe = {}
        world.count = laterCount
        let expected = switch laterCount {
        case .known(0): 202
        case .known: 409
        case .unknown: 503
        case .ownershipChanged: 409
        }
        #expect(await world.respond("POST", "/v1/models/tone/stop", "Bearer " + valid.token).status == expected)
        #expect(world.probes == 2 && world.stops == (laterCount == .known(0) ? 1 : 0))
        if laterCount != .known(0) {
            #expect(await world.respond("POST", "/v1/models/tone/start", "Bearer " + valid.token).status == 409)
        }
    }

    enum StartChange: CaseIterable { case none, revoke, disable, generation, phase, lifecycle }
    @Test(arguments: StartChange.allCases)
    func qualificationSuspendsAndRechecksDispatch(change: StartChange) async throws {
        let started = AsyncStream<Void>.makeStream()
        let resume = DispatchSemaphore(value: 0)
        let world = World {
            #expect(!Thread.isMainThread)
            started.continuation.yield()
            _ = resume.wait(timeout: .now() + 5)
        }
        defer { world.cleanup() }
        await world.driver.refresh()
        world.credentials.enabled = true
        let client = world.credentials.issue(name: "fixture")
        let request = Task { await world.respond("POST", "/v1/models/tone/start", "Bearer " + client.token) }
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        switch change {
        case .none: break
        case .revoke: world.credentials.revoke(client.id)
        case .disable: world.credentials.enabled = false
        case .generation: world.generation += 1
        case .phase: world.phase = .resetting
        case .lifecycle: await world.driver.refresh()
        }
        resume.signal()
        let expected = switch change {
        case .none: 202
        case .revoke: 401
        case .disable: 403
        case .generation, .phase: 503
        case .lifecycle: 409
        }
        #expect(await request.value.status == expected)
        if change != .none && change != .lifecycle { #expect(world.driver.state.server == nil) }
    }

    enum JoinedStartChange: CaseIterable { case none, revokeFirst, revokeSecond, revokeBoth, disable, generation, phase, lifecycle, portBusy, unqualified }

    @Test(arguments: JoinedStartChange.allCases)
    func concurrentStartsShareQualificationAndReserveStop(change: JoinedStartChange) async throws {
        let started = AsyncStream<Void>.makeStream()
        let checks = Mutex(0)
        let resume = DispatchSemaphore(value: 0)
        let portChecks = Mutex(0)
        let world = World(qualified: change != .unqualified) {
            checks.withLock { $0 += 1 }
            started.continuation.yield()
            _ = resume.wait(timeout: .now() + 5)
        }
        defer { world.cleanup() }
        await world.driver.refresh()
        world.credentials.enabled = true
        let first = world.credentials.issue(name: "first")
        let second = world.credentials.issue(name: "second")
        let firstHeader = "Bearer " + first.token
        let secondHeader = "Bearer " + second.token
        let a = Task { await world.respond("POST", "/v1/models/tone/start", firstHeader) }
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        let b = Task { await world.respond("POST", "/v1/models/tone/start", secondHeader) }
        await ServiceDriverTests().until { world.starts == 2 }
        #expect(world.starts == 2)
        #expect(await world.respond("POST", "/v1/models/tone/stop", secondHeader).status == 409)
        #expect(world.stops == 0)
        var ready = ServiceLifecycleTests.state(.running, server: ServerID(1))
        ready.running = .init(pid: 4242, port: ready.port, rate: 24000, model: nil, since: Date())
        world.replacement = ready
        #expect(await world.respond("POST", "/v1/models/tone/stop", secondHeader).status == 409)
        #expect(world.probes == 0 && world.stops == 0)
        world.replacement = nil
        switch change {
        case .none: break
        case .revokeFirst: world.credentials.revoke(first.id)
        case .revokeSecond: world.credentials.revoke(second.id)
        case .revokeBoth:
            world.credentials.revoke(first.id)
            world.credentials.revoke(second.id)
        case .disable: world.credentials.enabled = false
        case .generation: world.generation += 1
        case .phase: world.phase = .resetting
        case .lifecycle: await world.driver.refresh()
        case .portBusy:
            world.driver.dependencies.isPortFree = { _ in
                // A second attempt would see the port free. The batch must share the first conflict.
                portChecks.withLock { count in count += 1; return count > 1 }
            }
        case .unqualified: break
        }
        resume.signal()
        resume.signal()
        let expected: (Int, Int) = switch change {
        case .none: (202, 202)
        case .revokeFirst: (401, 202)
        case .revokeSecond: (202, 401)
        case .revokeBoth: (401, 401)
        case .disable: (403, 403)
        case .generation, .phase: (503, 503)
        case .lifecycle, .portBusy, .unqualified: (409, 409)
        }
        #expect(await a.value.status == expected.0)
        #expect(await b.value.status == expected.1)
        #expect(checks.withLock { $0 } == 1)
        if change == .portBusy { #expect(portChecks.withLock { $0 } == 1) }
        let launched = expected.0 == 202 || expected.1 == 202
        #expect((world.driver.state.server != nil) == launched)
        // A denied batch must release the reservation.
        if !launched {
            world.phase = .ready
            world.credentials.enabled = true
            let third = world.credentials.issue(name: "retry")
            #expect(await world.respond("POST", "/v1/models/tone/stop", "Bearer " + third.token).status == 200)
        }
    }

    @Test(arguments: [ClientCount.known(0), .known(1), .unknown], [false, true])
    func toolbarStoppingDuringProbeAcknowledgesWithoutDispatch(count: ClientCount, expired: Bool) async throws {
        let world = World()
        defer { world.cleanup() }
        await world.driver.refresh()
        world.credentials.enabled = true
        let client = world.credentials.issue(name: "test")
        #expect(await world.driver.requestAPIStart() == .accepted)
        world.process.emit(#"{"event":"ready","port":8665,"rate":24000,"pid":4242}"#)
        await ServiceDriverTests().until { world.driver.state.phase == .running }
        world.count = count
        world.duringProbe = {
            world.replacement = world.driver.state
            world.replacement?.phase = .stopping
            if expired { world.now += .seconds(6) }
        }
        #expect(await world.respond("POST", "/v1/models/tone/stop", "Bearer " + client.token).status == 202)
        #expect(world.stops == 0)
    }

    @Test func toolbarStopCompletesDuringProbe() async throws {
        let world = World()
        defer { world.cleanup() }
        await world.driver.refresh()
        world.credentials.enabled = true
        let client = world.credentials.issue(name: "test")
        #expect(await world.driver.requestAPIStart() == .accepted)
        world.process.emit(#"{"event":"ready","port":8665,"rate":24000,"pid":4242}"#)
        await ServiceDriverTests().until { world.driver.state.phase == .running }
        world.duringProbe = {
            world.driver.stop()
            await ServiceDriverTests().until { world.driver.state.phase == .installed }
        }
        #expect(await world.respond("POST", "/v1/models/tone/stop", "Bearer " + client.token).status == 200)
        #expect(world.stops == 0)
    }

    enum CompletionChange: CaseIterable { case unchanged, cacheChanged, replacement, removed, revoked, generation, shutdown }
    @Test(arguments: [Service.appleSpeech, .tone], CompletionChange.allCases)
    func completedStopIsBoundToOwnerAndAuthorization(service: Service, change: CompletionChange) async {
        let world = World()
        defer { world.cleanup() }
        world.credentials.enabled = true
        let client = world.credentials.issue(name: "test")
        let owner = ServerID(1)
        var state = ServiceLifecycleTests.state(.running, info: service.info, server: service == .tone ? owner : nil)
        if service == .appleSpeech { state.native = owner }
        state.running = .init(pid: 42, port: state.port, rate: 16000, model: nil, since: Date())
        var appGeneration: UInt64 = 0
        var appPhase = AppPhase.ready
        let response = await ModelAPI.control(target: "/v1/models/\(service.rawValue)/stop",
            authorization: "Bearer " + client.token, credentials: world.credentials,
            phase: { appPhase }, generation: { appGeneration }, state: { _ in state },
            hasPendingStart: { _ in false }, probe: { _ in
                _ = ServiceLifecycle.reduce(&state, .stopRequested)
                if service == .tone { _ = ServiceLifecycle.reduce(&state, .exited(owner, status: 0, logTail: [])) }
                #expect(state.completedStop == owner)
                switch change {
                case .unchanged: break
                case .cacheChanged:
                    _ = ServiceLifecycle.reduce(&state, .refreshed(.needsModel, epoch: state.epoch))
                case .replacement:
                    let replacement = ServerID(2)
                    _ = ServiceLifecycle.reduce(&state, service == .tone ? .launched(replacement) : .nativeLaunched(replacement))
                    _ = ServiceLifecycle.reduce(&state, .stopRequested)
                    if service == .tone { _ = ServiceLifecycle.reduce(&state, .exited(replacement, status: 0, logTail: [])) }
                case .removed:
                    _ = ServiceLifecycle.reduce(&state, .removeRequested(deleteModel: false, managerAvailable: true))
                case .revoked: world.credentials.revoke(client.id)
                case .generation: appGeneration += 1
                case .shutdown: appPhase = .shuttingDown
                }
                return .unknown
            }, start: { _, _ in .conflict }, stop: { _, _ in
                Issue.record("completed Stop dispatched again")
                return .conflict
            })
        let expected = switch change {
        case .unchanged, .cacheChanged: 200
        case .replacement: 409
        case .removed: service == .appleSpeech ? 200 : 409
        case .revoked: 401
        case .generation, .shutdown: 503
        }
        #expect(response.status == expected)
    }

    enum Change: CaseIterable { case busy, unknown, expired, replacement, foreignListener, revoked, disabled, resetting, shutdown, generation }
    @Test(arguments: Change.allCases)
    func deniedStopPreservesOwner(change: Change) async throws {
        let world = World()
        defer { world.cleanup() }
        await world.driver.refresh()
        world.credentials.enabled = true
        let client = world.credentials.issue(name: "test")
        #expect(await world.driver.requestAPIStart() == .accepted)
        world.process.emit(#"{"event":"ready","port":8665,"rate":24000,"pid":4242}"#)
        await ServiceDriverTests().until { world.driver.state.phase == .running }
        let owner = try #require(world.driver.state.server)
        world.duringProbe = {
            switch change {
            case .busy: world.count = .known(1)
            case .expired: world.now += .seconds(6)
            case .unknown: world.count = .unknown
            case .foreignListener: world.count = .ownershipChanged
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
        case .busy, .replacement, .foreignListener: 409
        case .revoked: 401
        case .disabled: 403
        case .unknown, .expired, .resetting, .shutdown, .generation: 503
        }
        #expect(response.status == expected)
        #expect(world.probes == 1 && world.stops == 0)
        #expect(world.driver.state.server == owner && world.driver.state.phase == .running && world.process.stops == 0)
        if change == .expired {
            world.duringProbe = {}
            #expect(await world.respond("POST", "/v1/models/tone/stop", "Bearer " + client.token).status == 202)
            #expect(world.probes == 2 && world.stops == 1)
        }
    }
}
