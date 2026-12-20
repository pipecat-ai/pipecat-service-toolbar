import CryptoKit
import Foundation
import Observation

@MainActor
@Observable
public final class ModelControlAuthorization {
    public struct Client: Codable, Identifiable {
        public let id: UUID
        public let name: String
        fileprivate let verifier: Data
    }

    private let defaults: UserDefaults
    public var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: "modelControlEnabled")
            if !enabled {
                epoch &+= 1
                checkingStops.removeAll()
            }
        }
    }
    public private(set) var clients: [Client]
    private(set) var epoch: UInt64 = 0
    @MainActor final class StopObservation {
        let owner: ServerID
        let generation: UInt64
        @MainActor final class Sample {
            let started: ContinuousClock.Instant
            private(set) var completed = false
            private let probe: @MainActor () async -> ClientCount
            lazy var task: Task<ClientCount, Never> = Task { @MainActor in
                let count = await probe()
                completed = true
                return count
            }

            init(started: ContinuousClock.Instant, probe: @escaping @MainActor () async -> ClientCount) {
                self.started = started
                self.probe = probe
            }
        }
        private var latest: Sample?
        var waiters = 0
        var dispatched: APIIntentResult?

        init(owner: ServerID, generation: UInt64) {
            self.owner = owner
            self.generation = generation
        }

        // A new sample cannot release the reservation of an earlier participant.
        func observation(started: ContinuousClock.Instant, probe: @escaping @MainActor () async -> ClientCount) -> Sample {
            if let latest, !latest.completed || dispatched != nil { return latest }
            let sample = Sample(started: started, probe: probe)
            latest = sample
            return sample
        }
    }

    @ObservationIgnored var checkingStops: [Service: StopObservation] = [:]

    public init(defaults: UserDefaults) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: "modelControlEnabled")
        clients = defaults.data(forKey: "modelControlClients").flatMap {
            try? JSONDecoder().decode([Client].self, from: $0)
        } ?? []
    }

    public func issue(name: String) -> (id: UUID, token: String) {
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
        let client = Client(id: UUID(), name: name, verifier: Data(SHA256.hash(data: Data(secret.utf8))))
        clients.append(client)
        persist()
        return (client.id, secret)
    }

    public func revoke(_ id: UUID) {
        clients.removeAll { $0.id == id }
        persist()
    }

    public func accepts(_ authorization: String?) -> Bool {
        guard enabled, let parts = authorization?.split(separator: " "), parts.count == 2,
            parts[0].lowercased() == "bearer" else { return false }
        let verifier = Data(SHA256.hash(data: Data(parts[1].utf8)))
        return clients.contains { $0.verifier == verifier }
    }

    private func persist() {
        defaults.set(try! JSONEncoder().encode(clients), forKey: "modelControlClients")
    }
}
