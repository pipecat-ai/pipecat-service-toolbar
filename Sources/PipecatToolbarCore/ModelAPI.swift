import Foundation

public struct ModelAPIResponse: Sendable {
    public let status: Int
    public let body: Data

    fileprivate init(_ status: Int, _ object: [String: Any]) {
        self.status = status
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

    public static func respond(
        method: String, target: String, phase: AppPhase, states: [Service: LifecycleState],
        usage: ServiceUsageSnapshot, qualifiedStarts: Set<Service> = []
    ) -> ModelAPIResponse {
        guard method == "GET" else { return .error(405, "method_not_allowed") }
        if let error = phaseError(phase) { return error }
        guard let url = URLComponents(string: target), url.host == nil, url.scheme == nil,
            url.fragment == nil
        else { return .error(400, "bad_request") }
        let path = url.percentEncodedPath.components(separatedBy: "/")
        guard path.starts(with: ["", "v1", "models"]) else { return .error(404, "not_found") }
        let filters = url.queryItems ?? []
        guard
            filters.allSatisfy(validFilter),
            filters.isEmpty || path.count == 3
        else { return .error(400, "invalid_filter") }
        var rows: [[String: Any]] = []
        for service in Service.allCases {
            guard let state = states[service], state.isInstalled, !state.phase.isExternal else {
                continue
            }
            let info = ServiceCatalog.info(for: service)
            let running = readyListener(state)
            let status =
                state.phase == .running && running == nil ? "unavailable" : runtimeState(state.phase).rawValue
            var count: Int? = !ServiceCounts.isOwned(state) && state.phase != .running && state.phase != .stopping ? 0 : nil
            if let running, case .known(let value) = usage.counts[running.port] { count = value }
            let endpoint = running.map { "ws://\(ServiceCatalog.host):\($0.port)/" }
            let observedAt = running.flatMap { _ in usage.observedAt?.ISO8601Format() }
            let row: [String: Any] = [
                "id": service.rawValue, "kind": info.kind.rawValue, "installed": true,
                "state": status, "connectionCount": count as Any, "observedAt": observedAt as Any,
                "endpoint": endpoint as Any,
                "apiStartAvailable": qualifiedStarts.contains(service),
                "apiStartDenialReason": (qualifiedStarts.contains(service) ? nil : service.apiStartDenialReason) as Any,
            ]
            if path.count >= 4, path[3] == service.rawValue {
                if path.count == 4 { return ModelAPIResponse(200, row) }
                if path.count == 5, path[4] == "config" {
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
            }
            if filters.allSatisfy({ filter in
                switch filter.name {
                case "kind": filter.value == info.kind.rawValue
                case "state": filter.value == status
                default: (count ?? 0) > 0
                }
            }) {
                rows.append(row)
            }
        }
        return path.count == 3 ? ModelAPIResponse(200, ["models": rows]) : .error(404, "not_found")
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
        let parts = target.components(separatedBy: "/")
        guard parts.count == 5, parts.starts(with: ["", "v1", "models"]),
            ["start", "stop"].contains(parts[4]), let service = Service(rawValue: parts[3]),
            let initial = state(service), initial.isInstalled, !initial.phase.isExternal
        else { return .error(404, "not_found") }
        let owner = initial.server ?? initial.native
        if parts[4] == "start" {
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
        if initial.phase == .running {
            guard let listener = readyListener(initial), let owner else { return .error(409, "ownership_changed") }
            let appEpoch = generation()
            let authEpoch = credentials.epoch
            let pending: ModelControlAuthorization.StopObservation
            if let existing = credentials.checkingStops[service], existing.owner == owner, existing.generation == appEpoch,
                !existing.completed || existing.dispatched != nil {
                pending = existing
            } else {
                pending = .init(owner: owner, generation: appEpoch, started: instant(), probe: { await probe(listener) })
                credentials.checkingStops[service] = pending
            }
            pending.waiters += 1
            defer {
                pending.waiters -= 1
                if pending.waiters == 0, credentials.checkingStops[service] === pending {
                    credentials.checkingStops.removeValue(forKey: service)
                }
            }
            let count = await pending.sample.value
            if let error = rejection() { return error }
            guard credentials.epoch == authEpoch else { return .error(403, "control_disabled") }
            guard generation() == appEpoch else { return .error(503, "generation_changed") }
            guard let current = state(service) else { return .error(409, "ownership_changed") }
            let currentOwner = current.server ?? current.native
            if let result = pending.dispatched,
                currentOwner == owner || (currentOwner == nil && current.phase == .installed) {
                return intentResponse(result)
            }
            guard currentOwner == owner,
                current.phase == .stopping || readyListener(current) == listener
            else { return .error(409, "ownership_changed") }
            if current.phase == .stopping { return intentResponse(.accepted) }
            guard instant() - pending.started <= .seconds(5) else { return .error(503, "usage_unknown") }
            switch count {
            case .unknown: return .error(503, "usage_unknown")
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
