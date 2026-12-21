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

    enum InstallFixture: CaseIterable {
        case qualified, changedWheel, changedConstraints, override, repository, otherBackend, existing
        case unavailablePython, unavailableVenv, unavailableBoth
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["REQUIRE_TONE_QUALIFICATION_TEST"] == "1"
        || FileManager.default.fileExists(atPath: manifest.path)), arguments: InstallFixture.allCases, [false, true])
    func freshInstallUsesQualifiedInterpreter(fixture: InstallFixture, movedStagedPin: Bool) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = AppPaths(supportDir: root, cacheDir: root.appending(path: "cache"), logsDir: root.appending(path: "logs"))
        let wheelName = try String(contentsOf: Self.manifest, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let wheel = root.appending(path: wheelName)
        let constraints = root.appending(path: "constraints.txt")
        try fm.copyItem(at: Self.stagedWheels.appending(path: wheelName), to: wheel)
        try fm.copyItem(at: Self.stagedWheels.appending(path: "constraints.txt"), to: constraints)
        // Simulate a future staged release in this fixture only.
        if movedStagedPin { try (Data(contentsOf: constraints) + Data([32])).write(to: constraints) }
        if fixture == .changedWheel { try (Data(contentsOf: wheel) + Data([10])).write(to: wheel) }
        if fixture == .changedConstraints { try (Data(contentsOf: constraints) + Data([10])).write(to: constraints) }
        let uv = root.appending(path: "uv")
        let log = root.appending(path: "commands")
        let failPython = fixture == .unavailablePython || fixture == .unavailableBoth
        let failVenv = fixture == .unavailableVenv
        let failBroad = fixture == .unavailableBoth
        try """
        #!/bin/sh
        echo "$@" >> '\(log.path)'
        if [ "$1" = python ] && [ "$3" = 3.12.14 ] && [ "\(failPython ? 1 : 0)" = 1 ]; then exit 17; fi
        if [ "$1" = python ] && [ "$3" = 3.12 ] && [ "\(failBroad ? 1 : 0)" = 1 ]; then exit 18; fi
        if [ "$1" = venv ]; then
            mkdir -p "$4/bin"
            if [ "$3" = 3.12.14 ] && [ "\(failVenv ? 1 : 0)" = 1 ]; then
                touch "$4/partial"
                exit 17
            fi
            test ! -e "$4/partial" || exit 18
            version="$3"
            if [ "\(failPython ? 1 : 0)" = 1 ]; then version=3.12.14; fi
            printf '#!/bin/sh\\necho %s\\n' "$version" > "$4/bin/python"
            chmod 755 "$4/bin/python"
        fi
        """.write(to: uv, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: uv.path)
        let service: Service = fixture == .otherBackend ? .kokoro : .tone
        let source: Tools.Source = fixture == .override ? .override : fixture == .repository ? .repository : .bundle
        let tools = Tools(uv: uv, wheel: wheel, constraints: constraints, source: source)
        let manager = EnvironmentManager(paths: paths, tools: tools)
        let qualifiedInput = try [.qualified, .unavailablePython, .unavailableVenv, .unavailableBoth].contains(fixture)
            && SHA256.hash(data: Data(contentsOf: wheel)).map { String(format: "%02x", $0) }.joined() == "52be38c2732158e999d27f9d7c1770cad43f97bbf123bbeeab80ce4f5ce7fb2d"
            && SHA256.hash(data: Data(contentsOf: constraints)).map { String(format: "%02x", $0) }.joined() == "f684e8ce29c76c45e30a0c6082d01837de474158cf6d80f55852d1003c96fe88"
        let qualified = qualifiedInput && !failPython && !failVenv
        if fixture == .existing {
            try fm.createDirectory(at: paths.python(service).deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: paths.python(service), withDestinationURL: URL(filePath: "/usr/bin/true"))
            try EnvironmentMarker(service: service.rawValue, fingerprint: tools.wheelName, python: "3.12.0", createdAt: Date())
                .write(paths.marker(service))
        }
        if failBroad {
            do {
                try await manager.install(service, mode: .packages).consume { _ in }
                Issue.record("The fallback interpreter installation should fail")
            } catch let error as InstallError {
                #expect(error.stage == .python)
            }
            let commands = try String(contentsOf: log, encoding: .utf8).components(separatedBy: "\n")
            #expect(commands.contains("python install 3.12.14") == qualifiedInput)
            #expect(commands.contains("python install 3.12"))
            #expect(!commands.contains { $0.hasPrefix("venv") })
            #expect(!manager.isRequested(service))
            #expect(manager.qualifiedAPIStartSpec(for: service, port: service.info.port) == nil)
            return
        }
        try await manager.install(service, mode: .packages).consume { _ in }
        let commands = try String(contentsOf: log, encoding: .utf8).components(separatedBy: "\n")
        if fixture == .existing {
            #expect(!commands.contains { $0.hasPrefix("python install") || $0.hasPrefix("venv") })
        } else {
            let selector = qualified ? "3.12.14" : "3.12"
            #expect(commands.contains("python install " + selector))
            #expect(commands.contains("venv --python " + selector + " " + paths.envDir(service).path))
            if qualifiedInput && !qualified {
                #expect(commands.contains("python install 3.12.14"))
                #expect(commands.contains("venv --python 3.12.14 " + paths.envDir(service).path) == failVenv)
                #expect(!fm.fileExists(atPath: paths.envDir(.tone).appending(path: ".offline-tone-v1").path))
            }
        }
        #expect((manager.qualifiedAPIStartSpec(for: service, port: service.info.port) != nil) == qualified)
    }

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
