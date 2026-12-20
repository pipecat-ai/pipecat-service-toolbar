import Foundation

public struct ModelAPIResponse: Sendable {
    public let status: Int
    public let body: Data
    package let allowedMethod: ModelAPI.Method?

    fileprivate init(_ status: Int, _ object: [String: Any], allowedMethod: ModelAPI.Method? = nil) {
        self.status = status
        self.allowedMethod = allowedMethod
        body = try! JSONSerialization.data(withJSONObject: object)
    }

    package static func error(_ status: Int, _ code: String) -> Self {
        Self(status, ["error": code])
    }
}

public enum ModelAPI {
    private enum RuntimeState: String {
        case stopped, ready, starting, stopping, removing, installing, failed, unavailable
        case needsModel = "needs_model"
        case portConflict = "port_conflict"
    }

    private static func validFilter(_ item: URLQueryItem) -> Bool {
        guard let value = item.value else { return false }
        switch item.name {
        case "kind": return ServiceKind(rawValue: value) != nil
        case "state": return RuntimeState(rawValue: value) != nil
        case "connected": return value == "true"
        default: return false
        }
    }

    public static func readyListener(_ state: LifecycleState) -> ServiceRunningInfo? {
        state.phase == .running && ServiceCounts.isOwned(state) ? state.running : nil
    }

    package enum DiscoveryRoute {
        case list([URLQueryItem])
        case detail(Service)
        case config(Service)
        case rejected(ModelAPIResponse)

        package func qualificationCandidates(states: [Service: LifecycleState]) -> Set<Service> {
            let candidates: [Service]
            switch self {
            case .list: candidates = Service.allCases
            case .detail(let service): candidates = [service]
            case .config, .rejected: candidates = []
            }
            return Set(candidates.filter { service in
                guard let state = states[service] else { return false }
                return state.isInstalled && !state.phase.isExternal
            })
        }
    }

    package enum Method: String { case get = "GET", post = "POST" }
    package enum ControlAction { case start, stop }
    package struct ControlRoute {
        let service: Service
        let action: ControlAction
    }
    package enum RequestRoute {
        case discovery(DiscoveryRoute)
        case control(ControlRoute?)
        case rejected(ModelAPIResponse)
    }

    private static func methodNotAllowed(_ method: Method) -> ModelAPIResponse {
        ModelAPIResponse(405, ["error": "method_not_allowed"], allowedMethod: method)
    }

    package static func requestRoute(method: String, target: String, phase: @autoclosure () -> AppPhase) -> RequestRoute {
        let parsed = parseTarget(target)
        switch parsed {
        case .control:
            guard method == Method.post.rawValue else { return .rejected(methodNotAllowed(.post)) }
            return parsed
        case .discovery:
            guard method == Method.get.rawValue else { return .rejected(methodNotAllowed(.get)) }
        case .rejected:
            // Preserve authorization and phase precedence for unmatched POST targets.
            if method == Method.post.rawValue { return .control(nil) }
            guard method == Method.get.rawValue else { return .rejected(methodNotAllowed(.get)) }
        }
        if let error = phaseError(phase()) { return .rejected(error) }
        return parsed
    }

    private static func parseTarget(_ target: String) -> RequestRoute {
        guard let url = URLComponents(string: target), url.host == nil, url.scheme == nil,
            url.fragment == nil
        else { return .rejected(.error(400, "bad_request")) }
        let path = url.percentEncodedPath.components(separatedBy: "/")
        guard path.starts(with: ["", "v1", "models"]) else { return .rejected(.error(404, "not_found")) }
        let filters = url.queryItems ?? []
        let service = path.count >= 4 ? Service(rawValue: path[3]) : nil
        // Control accepts only the literal target, with no query or encoded alias.
        if path.count == 5, let service,
            target == "/v1/models/\(service.rawValue)/\(path[4])" {
            switch path[4] {
            case "start": return .control(.init(service: service, action: .start))
            case "stop": return .control(.init(service: service, action: .stop))
            default: break
            }
        }
        let route: DiscoveryRoute
        if path.count == 3 { route = .list(filters) }
        else if path.count == 4, let service { route = .detail(service) }
        else if path.count == 5, let service, path[4] == "config" { route = .config(service) }
        else {
            if !filters.isEmpty { return .rejected(.error(400, "invalid_filter")) }
            return .rejected(.error(404, "not_found"))
        }
        guard filters.allSatisfy(validFilter), filters.isEmpty || path.count == 3
        else { return .discovery(.rejected(.error(400, "invalid_filter"))) }
        return .discovery(route)
    }

    package static func discoveryRoute(method: String, target: String, phase: AppPhase) -> DiscoveryRoute {
        switch requestRoute(method: method, target: target, phase: phase) {
        case .discovery(let route): return route
        case .rejected(let response): return .rejected(response)
        case .control(let route):
            return .rejected(methodNotAllowed(route == nil ? .get : .post))
        }
    }

    public static func respond(
        method: String, target: String, phase: AppPhase, states: [Service: LifecycleState],
        usage: ServiceUsageSnapshot, qualifiedStarts: Set<Service> = []
    ) -> ModelAPIResponse {
        respond(route: discoveryRoute(method: method, target: target, phase: phase),
                phase: phase, states: states, usage: usage, qualifiedStarts: qualifiedStarts)
    }

    package static func respond(
        route: DiscoveryRoute, phase: AppPhase, states: [Service: LifecycleState],
        usage: ServiceUsageSnapshot, qualifiedStarts: Set<Service>
    ) -> ModelAPIResponse {
        if case .rejected(let response) = route { return response }
        if let error = phaseError(phase) { return error }
        var rows: [[String: Any]] = []
        for service in Service.allCases {
            guard let state = states[service], state.isInstalled, !state.phase.isExternal else {
                continue
            }
            let info = ServiceCatalog.info(for: service)
            let sampled = readyListener(state).flatMap { info in usage.owners[info.port] == info.pid ? info : nil }
            let running = sampled.flatMap { info -> ServiceRunningInfo? in
                guard case .known = usage.counts[info.port] else { return nil }
                return info
            }
            let status =
                state.phase == .running && running == nil ? "unavailable" : runtimeState(state.phase).rawValue
            var count: Int? = !ServiceCounts.isOwned(state) && state.phase != .running && state.phase != .stopping ? 0 : nil
            if let running, case .known(let value) = usage.counts[running.port] { count = value }
            let endpoint = running.map { "ws://\(ServiceCatalog.host):\($0.port)/" }
            let observedAt = sampled.flatMap { _ in usage.observedAt?.ISO8601Format() }
            let row: [String: Any] = [
                "id": service.rawValue, "kind": info.kind.rawValue, "installed": true,
                "state": status, "connectionCount": count as Any, "observedAt": observedAt as Any,
                "endpoint": endpoint as Any,
                "apiStartAvailable": qualifiedStarts.contains(service),
                "apiStartDenialReason": (qualifiedStarts.contains(service) ? nil : service.apiStartDenialReason) as Any,
            ]
            if case .detail(let requested) = route, requested == service { return ModelAPIResponse(200, row) }
            if case .config(let requested) = route, requested == service {
                var format: [String: Any] = ["encoding": "pcm16le", "channels": 1]
                if info.kind == .stt { format["sampleRate"] = 16000 }
                let defaults: [String: Any] = [
                    "modelID": info.expectedModel as Any,
                    "protocol": ServerHelloFrame.supportedProtocolVersion,
                    "streaming": info.streaming, "port": info.port, "audioFormat": format,
                ]
                let runtime = running.map {
                    ["modelID": $0.model as Any, "port": $0.port, "sampleRate": $0.rate]
                }
                return ModelAPIResponse(
                    200, ["id": service.rawValue, "defaults": defaults, "runtime": runtime as Any])
            }
            if case .list(let filters) = route, filters.allSatisfy({ filter in
                switch filter.name {
                case "kind": filter.value == info.kind.rawValue
                case "state": filter.value == status
                default: (count ?? 0) > 0
                }
            }) {
                rows.append(row)
            }
        }
        if case .list = route { return ModelAPIResponse(200, ["models": rows]) }
        return .error(404, "not_found")
    }

    private static func phaseError(_ phase: AppPhase) -> ModelAPIResponse? {
        switch phase {
        case .idle, .bootstrapping: return .error(503, "bootstrap_pending")
        case .failed: return .error(503, "bootstrap_failed")
        case .resetting: return .error(503, "resetting")
        case .shuttingDown: return .error(503, "shutting_down")
        case .ready: return nil
        }
    }

    @MainActor
    public static func control(
        target: String, authorization: String?, credentials: ModelControlAuthorization,
        phase: @escaping @MainActor () -> AppPhase, generation: @escaping @MainActor () -> UInt64, state: (Service) -> LifecycleState?,
        hasPendingStart: (Service) -> Bool,
        instant: () -> ContinuousClock.Instant = { .now },
        probe: @escaping @MainActor (ServiceRunningInfo) async -> ClientCount,
        start: @MainActor (Service, () -> Bool) async -> APIIntentResult, stop: (Service, ServerID?) -> APIIntentResult
    ) async -> ModelAPIResponse {
        switch requestRoute(method: "POST", target: target, phase: phase()) {
        case .rejected(let response): return response
        case .discovery: return methodNotAllowed(.get)
        case .control(let route):
            return await control(route: route, authorization: authorization, credentials: credentials,
                phase: phase, generation: generation, state: state, hasPendingStart: hasPendingStart,
                instant: instant, probe: probe, start: start, stop: stop)
        }
    }

    @MainActor
    package static func control(
        route: ControlRoute?, authorization: String?, credentials: ModelControlAuthorization,
        phase: @escaping @MainActor () -> AppPhase, generation: @escaping @MainActor () -> UInt64, state: (Service) -> LifecycleState?,
        hasPendingStart: (Service) -> Bool,
        instant: () -> ContinuousClock.Instant = { .now },
        probe: @escaping @MainActor (ServiceRunningInfo) async -> ClientCount,
        start: @MainActor (Service, () -> Bool) async -> APIIntentResult, stop: (Service, ServerID?) -> APIIntentResult
    ) async -> ModelAPIResponse {
        func rejection() -> ModelAPIResponse? {
            guard credentials.enabled else { return .error(403, "control_disabled") }
            guard credentials.accepts(authorization) else { return .error(401, "unauthorized") }
            return phaseError(phase())
        }
        if let error = rejection() { return error }
        guard let route,
            let initial = state(route.service), initial.isInstalled, !initial.phase.isExternal
        else { return .error(404, "not_found") }
        let service = route.service
        let owner = initial.server ?? initial.native
        if route.action == .start {
            if let pending = credentials.checkingStops[service], pending.owner == owner, pending.generation == generation() {
                return .error(409, "transition_conflict")
            }
            let appEpoch = generation()
            let authEpoch = credentials.epoch
            var denial: ModelAPIResponse?
            let result = await start(service) {
                denial = rejection()
                if denial == nil, credentials.epoch != authEpoch { denial = .error(403, "control_disabled") }
                if denial == nil, generation() != appEpoch { denial = .error(503, "generation_changed") }
                if denial == nil, let pending = credentials.checkingStops[service],
                    pending.owner == owner, pending.generation == appEpoch {
                    denial = .error(409, "transition_conflict")
                }
                return denial == nil
            }
            return denial ?? intentResponse(result)
        }
        // A start reservation can resolve while the stop awaits its usage sample.
        guard !hasPendingStart(service) else { return .error(409, "transition_conflict") }
        if initial.phase == .running {
            guard let listener = readyListener(initial), let owner else { return .error(409, "ownership_changed") }
            let appEpoch = generation()
            let authEpoch = credentials.epoch
            let pending: ModelControlAuthorization.StopObservation
            if let existing = credentials.checkingStops[service], existing.owner == owner, existing.generation == appEpoch {
                pending = existing
            } else {
                pending = .init(owner: owner, generation: appEpoch)
                credentials.checkingStops[service] = pending
            }
            pending.waiters += 1
            defer {
                pending.waiters -= 1
                if pending.waiters == 0, credentials.checkingStops[service] === pending {
                    credentials.checkingStops.removeValue(forKey: service)
                }
            }
            let sample = pending.observation(started: instant(), probe: { await probe(listener) })
            let count = await sample.task.value
            if let error = rejection() { return error }
            guard credentials.epoch == authEpoch else { return .error(403, "control_disabled") }
            guard generation() == appEpoch else { return .error(503, "generation_changed") }
            guard let current = state(service) else { return .error(409, "ownership_changed") }
            let currentOwner = current.server ?? current.native
            if let result = pending.dispatched,
                currentOwner == owner || (currentOwner == nil && current.completedStop == owner) {
                return intentResponse(result)
            }
            if currentOwner == nil, current.completedStop == owner { return intentResponse(.completed) }
            guard currentOwner == owner,
                current.phase == .stopping || readyListener(current) == listener
            else { return .error(409, "ownership_changed") }
            if current.phase == .stopping { return intentResponse(.accepted) }
            guard instant() - sample.started <= .seconds(5) else { return .error(503, "usage_unknown") }
            switch count {
            case .unknown: return .error(503, "usage_unknown")
            case .ownershipChanged: return .error(409, "ownership_changed")
            case .known(let value) where value != 0: return .error(409, "model_busy")
            default: break
            }
            let result = stop(service, owner)
            pending.dispatched = result
            return intentResponse(result)
        }
        return intentResponse(stop(service, owner))
    }

    private static func intentResponse(_ result: APIIntentResult) -> ModelAPIResponse {
        switch result {
        case .accepted: ModelAPIResponse(202, ["status": "accepted"])
        case .completed: ModelAPIResponse(200, ["status": "completed"])
        case .alreadySatisfied: ModelAPIResponse(200, ["status": "already_satisfied"])
        case .conflict: .error(409, "transition_conflict")
        case .unavailable: .error(503, "unavailable")
        case .unqualified(let reason): ModelAPIResponse(409, ["error": "start_unqualified", "reason": reason])
        }
    }

    private static func runtimeState(_ phase: ServicePhase) -> RuntimeState {
        switch phase {
        case .installed: .stopped
        case .running: .ready
        case .starting: .starting
        case .stopping: .stopping
        case .needsModel: .needsModel
        case .removing: .removing
        case .installing: .installing
        case .failed(let error):
            if case .portBusy = error.kind { .portConflict } else { .failed }
        default: .unavailable
        }
    }
}
