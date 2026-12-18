import Foundation

public struct ServiceUsageSnapshot: Sendable {
    public let generation: UInt64
    public let observedAt: Date?
    public let counts: [Int: ClientCount]
}

@MainActor
public final class ServiceUsageSampler {
    private let uptime: @Sendable () -> TimeInterval
    private let now: @Sendable () -> Date
    private let probe: @Sendable ([Int: Int32]) async -> [Int: ClientCount]
    private var owners: [Int: Int32] = [:]
    private var generation: UInt64 = 0
    private var started: TimeInterval?
    private var observedAt: Date?
    private var counts: [Int: ClientCount] = [:]
    private var inFlight: Task<Void, Never>?

    public init(
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        now: @escaping @Sendable () -> Date = { Date() },
        probe: @escaping @Sendable ([Int: Int32]) async -> [Int: ClientCount] = { owners in
            await Task.detached(priority: .utility) {
                PortProbe.sample(owners: owners, appPid: ProcessInfo.processInfo.processIdentifier).inclusive
            }.value
        }
    ) {
        self.uptime = uptime
        self.now = now
        self.probe = probe
    }

    public func setOwners(_ owners: [Int: Int32]) {
        guard self.owners != owners else { return }
        invalidate()
        self.owners = owners
    }

    /// Invalidate on reset, shutdown, or a listener restart that reuses both PID and port.
    public func invalidate() {
        generation += 1
        inFlight?.cancel()
        inFlight = nil
        started = nil
        observedAt = nil
        counts = [:]
        owners = [:]
    }

    public func snapshot() -> ServiceUsageSnapshot {
        let valid = started.map { uptime() - $0 <= 5 } ?? false
        return ServiceUsageSnapshot(
            generation: generation, observedAt: observedAt,
            counts: Dictionary(uniqueKeysWithValues: owners.keys.map { ($0, valid ? counts[$0] ?? .unknown : .unknown) }))
    }

    public func refresh() async -> ServiceUsageSnapshot {
        if let inFlight {
            await inFlight.value
        } else if !owners.isEmpty, started.map({ uptime() - $0 >= 2 }) ?? true {
            let target = generation
            let owners = self.owners
            let task = Task {
                guard generation == target else { return }
                let start = uptime()
                let date = now()
                let result = await probe(owners)
                guard generation == target else { return }
                started = start
                observedAt = date
                counts = result
                inFlight = nil
            }
            inFlight = task
            await task.value
        }
        return snapshot()
    }
}
