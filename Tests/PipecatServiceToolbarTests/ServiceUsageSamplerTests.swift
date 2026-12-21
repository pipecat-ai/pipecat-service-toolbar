import Foundation
import Testing

@testable import PipecatToolbarCore

@MainActor
@Suite struct ServiceUsageSamplerTests {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var tick = ContinuousClock.now
        private var date = Date(timeIntervalSince1970: 1000)

        var instant: ContinuousClock.Instant { lock.withLock { tick } }
        var now: Date { lock.withLock { date } }

        func advance(_ interval: TimeInterval) {
            lock.withLock {
                tick += .seconds(interval)
                // A backward wall-clock adjustment cannot extend a sample's lifetime.
                date = date.addingTimeInterval(-interval)
            }
        }
    }

    private actor Probe {
        var batches: [[Int]] = []
        let started = AsyncStream<Void>.makeStream()
        private var released = false
        private var continuation: CheckedContinuation<Void, Never>?

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }

        func run(_ ports: [Int]) async -> [Int: ClientCount] {
            batches.append(ports)
            let call = batches.count
            if call == 1 {
                started.continuation.finish()
                if !released {
                    // A process can finish after ownership changes despite cancellation.
                    await withCheckedContinuation { continuation = $0 }
                }
            }
            return Dictionary(uniqueKeysWithValues: ports.map { ($0, call == 3 ? ClientCount.unknown : .known(call - 1)) })
        }
    }

    private final class BlockingProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var active = 0
        private var peak = 0
        private var taskCount = 0
        private var calls = 0
        let release = DispatchSemaphore(value: 0)

        func run(_ owners: [Int: Int32]) -> [Int: ClientCount] {
            lock.withLock {
                active += 1
                calls += 1
                peak = max(peak, active)
                if withUnsafeCurrentTask(body: { $0 != nil }) { taskCount += 1 }
            }
            _ = release.wait(timeout: .now() + 10)
            lock.withLock { active -= 1 }
            return owners.mapValues { _ in .known(0) }
        }

        var results: (Int, Int, Int) { lock.withLock { (peak, taskCount, calls) } }
    }

    private func waitForCalls(_ count: Int, probe: BlockingProbe) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while probe.results.2 < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(probe.results.2 >= count)
    }

    @Test func blockingProbeWorkersAreBoundedAndDrainQueuedAdmissions() async throws {
        let clock = Clock()
        let probe = BlockingProbe()
        defer { for _ in 0..<6 { probe.release.signal() } }
        let sampler = ServiceUsageSampler(instant: { clock.instant }, blockingProbe: probe.run)
        sampler.setOwners([8011: 11])
        let first = Task { await sampler.refresh() }
        try await waitForCalls(1, probe: probe)
        let fresh = (0..<5).map { index in
            Task { await sampler.freshProbe([8012 + index: 12]) }
        }
        try await waitForCalls(2, probe: probe)
        try await Task.sleep(for: .milliseconds(50))
        sampler.close()
        #expect(await sampler.freshProbe([9000: 90]).isEmpty)
        var drained = false
        let shutdown = Task { await sampler.drain(); drained = true }
        await Task.yield()
        #expect(!drained)
        for _ in 0..<6 { probe.release.signal() }
        await shutdown.value
        #expect(drained)
        #expect(await first.value.counts.isEmpty)
        for (index, task) in fresh.enumerated() {
            #expect(await task.value == [8012 + index: .known(0)])
        }
        let (peak, taskCount, calls) = probe.results
        #expect(peak == 2)
        #expect(taskCount == 0)
        #expect(calls == 6)
    }

    @Test func queuedProbePastAdmissionBudgetReturnsUnknownWithoutStartingWorker() async throws {
        let clock = Clock()
        let probe = BlockingProbe()
        defer { for _ in 0..<3 { probe.release.signal() } }
        let sampler = ServiceUsageSampler(instant: { clock.instant }, blockingProbe: probe.run)
        let first = Task { await sampler.freshProbe([8011: 11]) }
        let second = Task { await sampler.freshProbe([8012: 12]) }
        try await waitForCalls(2, probe: probe)
        let pending = Task { await sampler.freshProbe([8013: 13]) }
        try await Task.sleep(for: .milliseconds(50))
        clock.advance(2.1)
        sampler.close()
        probe.release.signal()
        probe.release.signal()
        await sampler.drain()
        #expect(await first.value == [8011: .known(0)])
        #expect(await second.value == [8012: .known(0)])
        #expect(await pending.value == [8013: .unknown])
        #expect(probe.results.2 == 2)
    }

    @Test func readsJoinOneBatchAndUseProbeStartForRefreshAndExpiry() async {
        let clock = Clock()
        let probe = Probe()
        let sampler = ServiceUsageSampler(instant: { clock.instant }, now: { clock.now }, probe: { await probe.run(Array($0.keys)) })
        sampler.setOwners([8011: 10, 8012: 20])
        let first = Task { await sampler.refresh() }
        for await _ in probe.started.stream {}
        clock.advance(1)
        let joining = AsyncStream<Void>.makeStream()
        let joined = Task {
            joining.continuation.finish()
            return await sampler.refresh()
        }
        for await _ in joining.stream {}
        await probe.release()
        let sample = await first.value
        let other = await joined.value
        #expect(sample.observedAt == Date(timeIntervalSince1970: 1000))
        #expect(other.observedAt == sample.observedAt)
        #expect(other.counts == [8011: .known(0), 8012: .known(0)])
        _ = await sampler.refresh()
        #expect(await probe.batches.map { $0.sorted() } == [[8011, 8012]])

        clock.advance(1.5)
        let refreshed = await sampler.refresh()
        #expect(refreshed.observedAt == clock.now)
        #expect(refreshed.counts == [8011: .known(1), 8012: .known(1)])
        clock.advance(4.9)
        #expect(sampler.snapshot().counts == refreshed.counts)
        clock.advance(0.2)
        #expect(sampler.snapshot().counts == [8011: .unknown, 8012: .unknown])
        #expect(await probe.batches.count == 2)
    }

    @Test func panelDeadlineSkipsTicksMissedDuringALongProbe() async {
        let clock = Clock()
        let start = clock.instant
        let sampler = ServiceUsageSampler(instant: { clock.instant }, probe: { _ in
            clock.advance(5.5)
            return [8011: .known(0)]
        })
        sampler.setOwners([8011: 10])
        _ = await sampler.refresh()
        #expect(sampler.nextPanelRefresh() == start + .seconds(6))
    }

    @Test func firstReadAfterSleepExpiresAndRefreshesTheSample() async {
        let clock = Clock()
        let probe = Probe()
        await probe.release()
        let sampler = ServiceUsageSampler(instant: { clock.instant }, now: { clock.now }, probe: { await probe.run(Array($0.keys)) })
        sampler.setOwners([8011: 10])
        #expect(await sampler.refresh().counts[8011] == .known(0))
        clock.advance(3600)
        #expect(sampler.snapshot().counts[8011] == .unknown)
        let fresh = await sampler.refresh()
        #expect(fresh.observedAt == clock.now)
        #expect(fresh.counts[8011] == .known(1))
        #expect(await probe.batches.count == 2)
    }

    @Test func failedRefreshImmediatelyReplacesKnownUsage() async {
        let clock = Clock()
        let probe = Probe()
        await probe.release()
        let sampler = ServiceUsageSampler(instant: { clock.instant }, now: { clock.now }, probe: { await probe.run(Array($0.keys)) })
        sampler.setOwners([8011: 10])
        _ = await sampler.refresh()
        clock.advance(2.1)
        #expect(await sampler.refresh().counts[8011] == .known(1))
        clock.advance(2.1)
        #expect(await sampler.refresh().counts[8011] == .unknown)
        #expect(sampler.snapshot().counts[8011] == .unknown)
    }

    @Test func foreignListenerIsUnknownForDiscoveryAndConflictForFreshStop() async {
        let sampler = ServiceUsageSampler(probe: { _ in [8011: .ownershipChanged] })
        sampler.setOwners([8011: 11])
        let sample = await sampler.refresh()
        #expect(sample.counts == [8011: .unknown])
        #expect(sample.owners == [8011: 11])
        #expect(await sampler.freshProbe([8011: 11]) == [8011: .ownershipChanged])
    }

    @Test func closeDrainsInvalidatedAndFreshProbesAndRejectsNewWork() async {
        let probe = Probe()
        let sampler = ServiceUsageSampler(probe: { await probe.run(Array($0.keys)) })
        sampler.setOwners([8011: 10])
        let delayed = Task { await sampler.refresh() }
        for await _ in probe.started.stream {}
        sampler.invalidate()
        sampler.setOwners([8011: 11])
        #expect(await sampler.refresh().counts == [8011: .known(1)])
        #expect(await sampler.freshProbe([8011: 11]) == [8011: .unknown])
        #expect(sampler.snapshot().counts == [8011: .known(1)])
        sampler.close()
        var drained = false
        let shutdown = Task { await sampler.drain(); drained = true }
        await Task.yield()
        #expect(!drained)
        sampler.setOwners([8012: 12])
        #expect(await sampler.refresh().counts.isEmpty)
        #expect(await sampler.freshProbe([8012: 12]).isEmpty)
        #expect(await probe.batches.count == 3)
        await probe.release()
        await shutdown.value
        #expect(drained)
        #expect(await delayed.value.counts.isEmpty)
    }

    @Test func delayedZeroFromPreviousOwnerCannotOverwriteSamePortReplacement() async {
        let probe = Probe()
        let sampler = ServiceUsageSampler(probe: { await probe.run(Array($0.keys)) })
        sampler.setOwners([8011: 10])
        let formerGeneration = sampler.snapshot().generation
        let delayed = Task { await sampler.refresh() }
        for await _ in probe.started.stream {}
        sampler.setOwners([8011: 11])
        let replacement = sampler.snapshot()
        #expect(replacement.generation != formerGeneration)
        #expect(replacement.counts[8011] == .unknown)
        let fresh = await sampler.refresh()
        #expect(fresh.counts[8011] == .known(1))
        await probe.release()
        let late = await delayed.value
        #expect(late.generation == replacement.generation)
        #expect(late.counts == fresh.counts)
        #expect(sampler.snapshot().counts == fresh.counts)
    }
}
