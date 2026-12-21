import Foundation
import Testing

@testable import PipecatToolbarCore

extension DiscoveryFixture {
    func listen(
        phase: AppPhase = .ready, states: [Service: LifecycleState] = [:],
        counts: [Int: ClientCount] = [:]
    ) throws -> ModelAPISocket {
        let sample = ServiceUsageSnapshot(
            generation: 1, observedAt: Date(timeIntervalSince1970: 0), counts: counts,
            owners: Dictionary(uniqueKeysWithValues: states.values.compactMap { $0.running.map { ($0.port, $0.pid) } }))
        return try ModelAPISocket(path: socket) { method, target in
            ModelAPI.respond(method: method, target: target, phase: phase, states: states, usage: sample)
        }
    }
}

struct ModelAPITests {
    @Test(arguments: ["", "smoke-fixture"])
    func launchSocketRespectsPreferencesIsolation(suite: String) {
        let path = ModelAPISocket.launchPath(environment: [PreferencesDomain.suiteVariable: suite])
        #expect(path == (suite.isEmpty ? ModelAPISocket.defaultPath() : nil))
        #expect(ModelAPISocket.launchPath(environment: [:]) == ModelAPISocket.defaultPath())
    }

    @Test func parsedDiscoveryRoutesAndQualificationAgree() {
        let states = Dictionary(uniqueKeysWithValues: Service.allCases.map {
            ($0, ServiceLifecycleTests.state(.installed, info: $0.info, server: nil))
        })
        let usage = ServiceUsageSnapshot(generation: 1, observedAt: nil, counts: [:], owners: [:])
        let all = Set(Service.allCases)
        let cells: [(String, Int, Set<Service>)] = [
            ("/v1/models", 200, all), ("/v1/models?kind=tts", 200, all),
            ("/v1/models/tone", 200, [.tone]), ("/v1/models/tone/config", 200, []),
            ("/v1/models?connected=false", 400, []), ("/v1/models/tone?kind=tts", 400, []),
            ("/v1/models#fragment", 400, []), ("http://example.com/v1/models", 400, []),
            ("/v1/models/unknown", 404, []), ("/v1/models/%74one", 404, []),
            ("/v1/models/tone/%63onfig", 404, []), ("/v1/models/", 404, []),
            ("/v1/models/tone/config/extra", 404, []), ("/v1/%6dodels", 404, []),
        ]
        for (target, readyStatus, candidates) in cells {
            for phase in [AppPhase.ready, .idle, .bootstrapping, .failed("fixture"), .resetting, .shuttingDown] {
                for method in ["GET", "DELETE", "PUT", "POST"] {
                    let route = ModelAPI.discoveryRoute(method: method, target: target, phase: phase)
                    let expected = method != "GET" ? 405 : phase != .ready ? 503 : readyStatus
                    #expect(route.qualificationCandidates(states: states) == (expected == 200 ? candidates : []))
                    #expect(ModelAPI.respond(route: route, phase: phase, states: states, usage: usage, qualifiedStarts: []).status == expected)
                }
            }
        }
    }

    @Test func discoveryOnlyResponsePreservesUnsupportedControlMethodContract() {
        let usage = ServiceUsageSnapshot(generation: 1, observedAt: nil, counts: [:], owners: [:])
        for action in ["start", "stop"] {
            let target = "/v1/models/tone/" + action
            for method in ["GET", "POST", "DELETE", "PUT"] {
                let response = ModelAPI.respond(method: method, target: target, phase: .ready, states: [:], usage: usage)
                #expect(response.status == 405 && response.allowedMethod == .post)
            }
            if case .control(let route) = ModelAPI.requestRoute(method: "POST", target: target, phase: .ready) {
                #expect(route?.service == .tone)
            } else {
                Issue.record("POST did not select control dispatch")
            }
        }
    }

    @Test(arguments: [Service.appleSpeech, .tone], [ClientCount.known(0), .known(1), .unknown])
    func endpointsRequireOwnedUsageProof(service: Service, count: ClientCount) throws {
        for matchesOwner in [false, true] {
            var state = ServiceLifecycleTests.state(.running, info: service.info, server: service == .tone ? ServerID(1) : nil)
            if service == .appleSpeech { state.native = ServerID(1) }
            state.running = .init(pid: 42, port: state.port, rate: 16000, model: "fixture", since: Date())
            let usage = ServiceUsageSnapshot(generation: 1, observedAt: Date(), counts: [state.port: count],
                owners: [state.port: matchesOwner ? 42 : 99])
            let target = "/v1/models/\(service.rawValue)"
            let response = ModelAPI.respond(method: "GET", target: target, phase: .ready, states: [service: state], usage: usage)
            let config = ModelAPI.respond(method: "GET", target: target + "/config", phase: .ready, states: [service: state], usage: usage)
            let row = try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
            let configRow = try #require(JSONSerialization.jsonObject(with: config.body) as? [String: Any])
            let proven = matchesOwner && count != .unknown
            #expect((row["endpoint"] as? String != nil) == proven)
            #expect((row["connectionCount"] as? Int != nil) == proven)
            #expect((row["state"] as? String) == (proven ? "ready" : "unavailable"))
            #expect((configRow["runtime"] as? [String: Any] != nil) == proven)
        }
    }

    @Test func discoveryContractMatrix() throws {
        let usage = ServiceUsageSnapshot(generation: 1, observedAt: nil, counts: [:], owners: [:])
        func response(_ target: String, _ states: [Service: LifecycleState] = [:]) -> ModelAPIResponse {
            ModelAPI.respond(method: "GET", target: target, phase: .ready, states: states, usage: usage)
        }
        for service in Service.allCases {
            let states = [service: ServiceLifecycleTests.state(.installed, info: service.info, server: nil)]
            let result = response("/v1/models/\(service.rawValue)/config", states)
            let json = try #require(JSONSerialization.jsonObject(with: result.body) as? [String: Any])
            let defaults = try #require(json["defaults"] as? [String: Any])
            #expect(defaults["modelID"] as? String == service.info.expectedModel)
        }
        for filter in ["kind=", "kind=invalid", "state=", "state=invalid", "connected=false", "other=true"] {
            #expect(response("/v1/models?" + filter).status == 400)
        }
        for state in ["ready", "stopped", "starting", "stopping", "needs_model", "installing", "removing", "failed", "port_conflict", "unavailable"] {
            for kind in ServiceKind.allCases {
                #expect(response("/v1/models?kind=\(kind.rawValue)&state=\(state)&connected=true").status == 200)
            }
        }
        for owner in [nil, ServerID(1)] {
            let state = ServiceLifecycleTests.state(.removing, server: owner)
            let result = response("/v1/models/tone", [.tone: state])
            let json = try #require(JSONSerialization.jsonObject(with: result.body) as? [String: Any])
            #expect((json["connectionCount"] as? Int) == (owner == nil ? 0 : nil))
        }
    }

    @Test func unavailablePhasesAndEmptyInventory() async throws {
        let world = try DiscoveryFixture()
        defer { try? world.remove() }
        for (phase, error) in [
            (AppPhase.idle, "bootstrap_pending"), (.bootstrapping, "bootstrap_pending"),
            (.failed("internal diagnostic"), "bootstrap_failed"), (.resetting, "resetting"),
            (.shuttingDown, "shutting_down"),
        ] {
            let listener = try world.listen(phase: phase)
            defer { listener.stop() }
            try await world.pythonAsync("""
                for route in ["/v1/models", "/v1/models/tone", "/v1/models/tone/config"]:
                    status, body = request(route)
                    assert status == 503 and body["error"] == "\(error)", (status, body)
                """)
        }
        let listener = try world.listen()
        defer { listener.stop() }
        try await world.pythonAsync("""
            assert request("/v1/models") == (200, {"models": []})
            assert request("/v1/models/tone")[0] == 404
            """)
    }

    @Test func pythonDiscoversOwnedSTTAndOpensItsWebSocket() async throws {
        let world = try DiscoveryFixture()
        defer { try? world.remove() }
        let speech = STTWebSocketServer(identity: .init(name: "test", model: "runtime-test")) { _, _ in "" }
        let port = try await speech.start(port: 0)
        defer { speech.stop() }
        func installed(_ service: Service, _ phase: ServicePhase) -> LifecycleState {
            ServiceLifecycleTests.state(phase, info: service.info, server: nil)
        }
        var ready = installed(.whisperSmall, .running)
        ready.server = ServerID(1)
        ready.running = .init(pid: getpid(), port: port, rate: 16000, model: "runtime-test", since: Date())
        var unknown = installed(.moonshine, .running)
        unknown.server = ServerID(2)
        unknown.running = .init(pid: getpid(), port: unknown.port, rate: 16000, model: nil, since: Date())
        let conflict = ServiceFailure.portBusy(port: Service.kokoro.info.port, owner: .init())
        let states: [Service: LifecycleState] = [
            .whisperSmall: ready, .moonshine: unknown, .tone: installed(.tone, .installed),
            .kokoro: installed(.kokoro, .failed(conflict)),
            .phonon: installed(.phonon, .external(Service.phonon.info.port, .init(backendName: "phonon"))),
            .dia: LifecycleState(info: Service.dia.info),
        ]
        let listener = try world.listen(states: states, counts: [port: .known(2), unknown.port: .unknown])
        defer { listener.stop() }
        try await world.pythonAsync("""
            status, body = request("/v1/models")
            assert status == 200
            rows = {m["id"]: m for m in body["models"]}
            assert set(rows) == {"whisper_small", "moonshine", "tone", "kokoro"}, rows
            assert all(row["installed"] is True for row in rows.values())
            assert all(row["apiStartAvailable"] is False and row["apiStartDenialReason"] for row in rows.values())
            assert rows["tone"]["state"] == "stopped" and rows["tone"]["connectionCount"] == 0
            assert rows["kokoro"]["state"] == "port_conflict"
            assert all(rows[k].get("endpoint") is None for k in ["tone", "kokoro"])
            assert rows["moonshine"]["connectionCount"] is None
            assert rows["moonshine"]["endpoint"] is None and rows["moonshine"]["state"] == "unavailable"
            for model in ["dia", "phonon", "missing"]:
                for suffix in ["", "/config"]:
                    assert request("/v1/models/" + model + suffix)[0] == 404
            status, filtered = request("/v1/models?kind=stt&state=ready&connected=true")
            row, = filtered["models"]
            assert row == rows["whisper_small"] and row["connectionCount"] == 2
            assert row["observedAt"].startswith("1970-01-01T00:00:00")
            for query in ["kind=tts&connected=true", "state=stopped&connected=true"]:
                assert request("/v1/models?" + query)[1]["models"] == []
            target = "/v1/models/" + row["id"]
            assert request(target) == (200, row)
            status, config = request(target + "/config")
            assert status == 200 and config["runtime"]["modelID"] == "runtime-test"
            assert config["runtime"]["sampleRate"] == 16000
            assert config["defaults"]["port"] == \(Service.whisperSmall.info.port)
            assert config["defaults"]["modelID"] == "\(Service.whisperSmall.info.expectedModel ?? "")"
            assert config["defaults"]["audioFormat"] and config["defaults"]["protocol"]
            assert config["defaults"]["streaming"] is \(Service.whisperSmall.info.streaming ? "True" : "False")
            assert request("/v1/models/tone/config")[1].get("runtime") is None
            url = urlsplit(row["endpoint"])
            assert url.scheme == "ws" and config["runtime"]["port"] == url.port
            handshake = http.client.HTTPConnection(url.hostname, url.port, timeout=5)
            handshake.request("GET", url.path or "/", headers={
                "Connection": "Upgrade", "Upgrade": "websocket", "Sec-WebSocket-Version": "13",
                "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==",
            })
            assert handshake.getresponse().status == 101
            handshake.close()
            for method, suffix in [("POST", "/start"), ("POST", "/stop"), ("DELETE", ""), ("PUT", "/config")]:
                assert request(target + suffix, method)[0] in (404, 405)
            assert request("/v1/models") == (200, body)
            """)
    }
}
