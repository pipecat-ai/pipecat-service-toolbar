import Foundation

public struct ServiceUsageSnapshot: Sendable {
    public let generation: UInt64
    public let observedAt: Date?
    public let counts: [Int: ClientCount]
    public let owners: [Int: Int32]
}

@MainActor
public final class ServiceUsageSampler {
    private let instant: @Sendable () -> ContinuousClock.Instant
    private let now: @Sendable () -> Date
    private let probe: @Sendable ([Int: Int32]) async -> [Int: ClientCount]
    private var owners: [Int: Int32] = [:]
    private var generation: UInt64 = 0
    private var started: ContinuousClock.Instant?
    private var observedAt: Date?
    private var counts: [Int: ClientCount] = [:]
    private var inFlight: Task<Void, Never>?
    private var probes: [UUID: Task<[Int: ClientCount], Never>] = [:]
    private var closed = false

    public convenience init(
        instant: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(instant: instant, now: now, blockingProbe: { owners in
            PortProbe.sample(owners: owners, appPid: ProcessInfo.processInfo.processIdentifier).inclusive
        })
    }

    public init(
        instant: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        now: @escaping @Sendable () -> Date = { Date() },
        probe: @escaping @Sendable ([Int: Int32]) async -> [Int: ClientCount]
    ) {
        self.instant = instant
        self.now = now
        self.probe = probe
    }

    package convenience init(
        instant: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        now: @escaping @Sendable () -> Date = { Date() },
        blockingProbe: @escaping @Sendable ([Int: Int32]) -> [Int: ClientCount]
    ) {
        let workers = OperationQueue()
        workers.maxConcurrentOperationCount = 2
        workers.qualityOfService = .utility
        self.init(instant: instant, now: now, probe: { owners in
            let admitted = instant()
            return await withCheckedContinuation { continuation in
                workers.addOperation {
                    // Leave time for the two-second probe before the observation expires.
                    guard instant() - admitted <= .seconds(2) else {
                        continuation.resume(returning: owners.mapValues { _ in .unknown })
                        return
                    }
                    continuation.resume(returning: blockingProbe(owners))
                }
            }
        })
    }

    public func setOwners(_ owners: [Int: Int32]) {
        guard !closed else { return }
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
        let valid = started.map { instant() - $0 <= .seconds(5) } ?? false
        return ServiceUsageSnapshot(
            generation: generation, observedAt: observedAt,
            counts: Dictionary(uniqueKeysWithValues: owners.keys.map { ($0, valid ? counts[$0] ?? .unknown : .unknown) }),
            owners: owners)
    }

    public func expiryDeadline() -> ContinuousClock.Instant? {
        guard let started, instant() - started <= .seconds(5) else { return nil }
        return started + .seconds(5) + .nanoseconds(1)
    }

    /// Schedule from probe start. Skip missed ticks when a slow probe spans polling intervals.
    public func nextPanelRefresh() -> ContinuousClock.Instant {
        let current = instant()
        guard let started else { return current + .seconds(2) }
        let elapsed = started.duration(to: current)
        let ticks = max(1, elapsed.components.seconds / 2)
        let deadline = started + .seconds(ticks * 2)
        return deadline < current ? deadline + .seconds(2) : deadline
    }

    /// A control request needs an independent observation, but shutdown must still drain its child.
    public func freshProbe(_ owners: [Int: Int32]) async -> [Int: ClientCount] {
        guard !closed else { return [:] }
        let id = UUID()
        let task = Task { await probe(owners) }
        probes[id] = task
        defer { probes.removeValue(forKey: id) }
        return await task.value
    }

    public func close() {
        closed = true
        invalidate()
    }

    public func drain() async {
        for task in probes.values { _ = await task.value }
    }

    public func refresh() async -> ServiceUsageSnapshot {
        guard !closed else { return snapshot() }
        if let inFlight {
            await inFlight.value
        } else if !owners.isEmpty, started.map({ instant() - $0 >= .seconds(2) }) ?? true {
            let target = generation
            let owners = self.owners
            let task = Task {
                guard generation == target else { return }
                let start = instant()
                let date = now()
                let result = await freshProbe(owners)
                guard generation == target else { return }
                started = start
                observedAt = date
                counts = result.mapValues { $0 == .ownershipChanged ? .unknown : $0 }
                inFlight = nil
            }
            inFlight = task
            await task.value
        }
        return snapshot()
    }
}
