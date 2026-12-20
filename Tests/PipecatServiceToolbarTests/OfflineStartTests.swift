import CryptoKit
import Foundation
import Testing

@testable import PipecatToolbarCore

@MainActor @Suite struct OfflineStartTests {
    struct CacheFixture: ServiceEnvironment {
        let cached: Bool?
        var status: EnvironmentStatus = ServiceDriverTests.FakeEnvironment().environmentStatus(.tone)
        var qualified = false
        var qualificationHook: @Sendable () -> Void = {}
        func qualifiedAPIStartSpec(for service: Service, port: Int) -> Subprocess.Spec? {
            guard service == .tone else { return nil }
            qualificationHook()
            guard qualified else { return nil }
            return .init(executable: URL(filePath: "/fake/qualified-tone"), arguments: [], environment: [:])
        }
        func environmentStatus(_ backend: Service) -> EnvironmentStatus {
            status
        }
        func isRequested(_ service: Service) -> Bool { true }
        func modelCacheStatus(_ backend: Service, includeOutdated: Bool) async -> ModelCacheStatus? {
            cached.map { ModelCacheStatus(cached: $0, sizeBytes: $0 ? 100 : 1, repoFolders: []) }
        }
        func install(_ backend: Service, mode: InstallMode) -> AsyncThrowingStream<InstallEvent, Error> {
            Issue.record("API start requested installation")
            return AsyncThrowingStream { $0.finish() }
        }
        func remove(_ backend: Service, deleteModel: Bool, known: ModelCacheStatus?) async throws {
            Issue.record("API start requested removal")
        }
        func serveArguments(for info: ServiceInfo, port: Int) -> [String]? {
            Issue.record("API start prepared a process")
            return nil
        }
    }

    @Test(arguments: Service.allCases, [nil, false, true] as [Bool?])
    func installedBackendRequiresOfflineQualification(service: Service, cached: Bool?) async {
        let host = ServiceDriverTests.FakeHost(environment: CacheFixture(cached: cached))
        let wanted = MemoryWantedStore([.tone])
        let lastUsed = MemoryLastUsedStore()
        var deps = ServiceDependencies()
        deps.wanted = wanted
        deps.lastUsed = lastUsed
        deps.isPortFree = { _ in false }
        deps.appleSpeechPhase = { cached == true ? .installed : .notInstalled }
        deps.appleSpeechInstall = { _ in Issue.record("API start requested native assets") }
        deps.makeNativeServer = { Issue.record("API start launched Apple Speech"); return nil }
        deps.makeProcess = { _ in Issue.record("API start launched a process"); return ServiceDriverTests.FakeProcess() }
        let driver = ServiceDriver(info: service.info, dependencies: deps)
        driver.host = host
        await driver.refresh()
        let initial = driver.state
        if cached == true { #expect(initial.phase == .installed) }
        let reason = service.apiStartDenialReason
        #expect(!reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(await driver.requestAPIStart() == .unqualified(reason))
        #expect(driver.state == initial)
        #expect(host.externalProbes.isEmpty)
        #expect(lastUsed.writes.isEmpty && wanted.current == [.tone])
    }

    @Test(arguments: [EnvironmentStatus.missing, .outdated(ServiceDriverTests.ScriptedEnvironment.marker)])
    func apiStartDoesNotRepairEnvironment(status: EnvironmentStatus) async {
        let host = ServiceDriverTests.FakeHost(environment: CacheFixture(cached: true, status: status))
        let driver = ServiceDriver(info: Service.kokoro.info, dependencies: ServiceDependencies())
        driver.host = host
        await driver.refresh()
        let before = driver.state
        #expect(await driver.requestAPIStart() == .unqualified(Service.kokoro.apiStartDenialReason))
        #expect(driver.state == before)
    }
}

extension OfflineStartTests {
    nonisolated static let stagedWheels = URL(filePath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appending(path: ".build/app-staging/wheels")
    nonisolated static let manifest = stagedWheels.appending(path: "MANIFEST")

    @Test(.enabled(if: ProcessInfo.processInfo.environment["REQUIRE_TONE_QUALIFICATION_TEST"] == "1"
        || FileManager.default.fileExists(atPath: manifest.path)), arguments: [false, true], [false, true])
    func qualifiedSpecRequiresExactWheelConstraintsAndReceipt(moveWheel: Bool, moveConstraints: Bool) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let paths = AppPaths(supportDir: root, cacheDir: root.appending(path: "cache"), logsDir: root.appending(path: "logs"))
        try fm.createDirectory(at: paths.python(.tone).deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createSymbolicLink(at: paths.python(.tone), withDestinationURL: URL(filePath: "/usr/bin/true"))
        let wheelName = try String(contentsOf: Self.manifest, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let wheel = root.appending(path: moveWheel ? "next-" + wheelName : wheelName)
        let constraints = root.appending(path: "constraints.txt")
        try fm.copyItem(at: Self.stagedWheels.appending(path: wheelName), to: wheel)
        try fm.copyItem(at: Self.stagedWheels.appending(path: "constraints.txt"), to: constraints)
        for (changed, file) in [(moveWheel, wheel), (moveConstraints, constraints)] where changed {
            try (Data(contentsOf: file) + Data([10])).write(to: file)
        }
        let tools = Tools(uv: URL(filePath: "/unused"), wheel: wheel, constraints: constraints, source: .bundle)
        let manager = EnvironmentManager(paths: paths, tools: tools)
        let marker = paths.marker(.tone)
        try EnvironmentMarker(service: "tone", fingerprint: tools.wheelName, python: "3.12.14", createdAt: Date()).write(marker)
        func spec() -> Subprocess.Spec? { manager.qualifiedAPIStartSpec(for: .tone, port: 8665) }
        #expect(spec() == nil)
        let receipt = paths.envDir(.tone).appending(path: ".offline-tone-v1")
        let hash = SHA256.hash(data: try Data(contentsOf: marker)).map { String(format: "%02x", $0) }.joined()
        try hash.write(to: receipt, atomically: true, encoding: .utf8)
        func digest(_ file: URL) throws -> String {
            SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
        }
        let wheelHash = try digest(wheel)
        let constraintsHash = try digest(constraints)
        let qualified = wheelHash == "52be38c2732158e999d27f9d7c1770cad43f97bbf123bbeeab80ce4f5ce7fb2d"
            && constraintsHash == "f684e8ce29c76c45e30a0c6082d01837de474158cf6d80f55852d1003c96fe88"
        #expect(await manager.qualifiedAPIStarts(for: [.tone, .kokoro]) == (qualified ? [.tone] : []))
        if qualified {
            let approved = try #require(spec())
            #expect(approved.executable.path == "/usr/bin/sandbox-exec")
            #expect(approved.arguments.contains(where: { $0.contains("(deny network-outbound)") && $0.contains("(deny file-write*)") }))
            #expect(approved.environment["HF_HUB_OFFLINE"] == "1")
        } else {
            #expect(spec() == nil)
        }
        for file in [wheel, constraints, receipt, marker] {
            let original = try Data(contentsOf: file)
            try (original + Data([10])).write(to: file)
            #expect(spec() == nil, "\(file.lastPathComponent)")
            #expect(await manager.qualifiedAPIStarts(for: [.tone]).isEmpty)
            try original.write(to: file)
            #expect((spec() != nil) == qualified)
        }
    }
}
