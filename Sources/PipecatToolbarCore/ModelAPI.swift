import Foundation

public struct ModelAPIResponse: Sendable {
    public let status: Int
    public let body: Data

    fileprivate init(_ status: Int, _ object: [String: Any]) {
        self.status = status
        body = try! JSONSerialization.data(withJSONObject: object)
    }

    static func error(_ status: Int, _ code: String) -> Self {
        Self(status, ["error": code])
    }
}

public enum ModelAPI {
    public static func readyListener(_ state: LifecycleState) -> ServiceRunningInfo? {
        state.phase == .running && ServiceCounts.isOwned(state) ? state.running : nil
    }

    public static func respond(
        method: String, target: String, phase: AppPhase, states: [Service: LifecycleState],
        usage: ServiceUsageSnapshot
    ) -> ModelAPIResponse {
        guard method == "GET" else { return .error(405, "method_not_allowed") }
        switch phase {
        case .idle, .bootstrapping: return .error(503, "bootstrap_pending")
        case .failed: return .error(503, "bootstrap_failed")
        case .resetting: return .error(503, "resetting")
        case .shuttingDown: return .error(503, "shutting_down")
        case .ready: break
        }
        guard let url = URLComponents(string: target), url.host == nil, url.scheme == nil,
            url.fragment == nil
        else { return .error(400, "bad_request") }
        let path = url.percentEncodedPath.components(separatedBy: "/")
        guard path.starts(with: ["", "v1", "models"]) else { return .error(404, "not_found") }
        let filters = url.queryItems ?? []
        guard
            filters.allSatisfy({ ["kind", "state", "connected"].contains($0.name) && $0.value != nil }),
            filters.allSatisfy({ $0.name != "connected" || $0.value == "true" }),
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
                state.phase == .running && running == nil ? "unavailable" : runtimeState(state.phase)
            var count: Int? = running == nil && state.phase != .running ? 0 : nil
            if let running, case .known(let value) = usage.counts[running.port] { count = value }
            let endpoint = running.map { "ws://\(ServiceCatalog.host):\($0.port)/" }
            let observedAt = running.flatMap { _ in usage.observedAt?.ISO8601Format() }
            let row: [String: Any] = [
                "id": service.rawValue, "kind": info.kind.rawValue, "installed": true,
                "state": status, "connectionCount": count as Any, "observedAt": observedAt as Any,
                "endpoint": endpoint as Any,
            ]
            if path.count >= 4, path[3] == service.rawValue {
                if path.count == 4 { return ModelAPIResponse(200, row) }
                if path.count == 5, path[4] == "config" {
                    var format: [String: Any] = ["encoding": "pcm16le", "channels": 1]
                    if info.kind == .stt { format["sampleRate"] = 16000 }
                    let defaults: [String: Any] = [
                        "modelID": info.displayModel as Any,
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

    private static func runtimeState(_ phase: ServicePhase) -> String {
        switch phase {
        case .installed: "stopped"
        case .running: "ready"
        case .starting: "starting"
        case .stopping: "stopping"
        case .needsModel: "needs_model"
        case .removing: "removing"
        case .installing: "installing"
        case .failed(let error):
            if case .portBusy = error.kind { "port_conflict" } else { "failed" }
        default: "unavailable"
        }
    }
}
