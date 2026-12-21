import Darwin
import Foundation
import Testing

@testable import PipecatToolbarCore

struct DiscoveryFixture {
    let root = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
    var directory: URL { root.appendingPathComponent("api") }
    var socket: URL { directory.appendingPathComponent("v1.sock") }

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    func remove() throws {
        try FileManager.default.removeItem(at: root)
    }

    func pythonAsync(_ script: String) async throws {
        // Keep blocking subprocess I/O off the cooperative executor, including
        // detached tasks: the socket handler needs executor threads to answer.
        let result = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try pythonResult(script) })
            }
        }
        #expect(result.status == 0, "\(result.diagnostics)")
    }

    private func pythonResult(_ script: String) throws -> (status: Int32, diagnostics: String) {
        try #require(withUnsafeCurrentTask { $0 == nil }, "Blocking Python client must run outside a Swift task")
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", Self.client + "\n" + script, socket.path]
        process.standardError = output
        try process.run()
        let diagnostics = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: diagnostics, as: UTF8.self))
    }

    static let client = """
        import http.client, json, os, socket, sys
        from urllib.parse import urlsplit
        path = sys.argv[1]

        class Client(http.client.HTTPConnection):
            def connect(self):
                self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                self.sock.settimeout(5)
                self.sock.connect(path)

        def request(target, method="GET", headers=None):
            client = Client("localhost")
            try:
                client.request(method, target, headers=headers or {})
                response = client.getresponse()
                assert response.getheader("Content-Type").split(";")[0] == "application/json"
                return response.status, json.load(response)
            finally:
                client.close()
        """
}

struct ModelAPISocketTests {
    @Test func headResponsesOmitBodyAndPreserveMethodMetadata() async throws {
        let world = try DiscoveryFixture()
        defer { try? world.remove() }
        let listener = try world.listen()
        defer { listener.stop() }
        try await world.pythonAsync("""
            def raw_response(method, target):
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
                    client.settimeout(5)
                    client.connect(path)
                    client.sendall(f"{method} {target} HTTP/1.1\\r\\nHost: localhost\\r\\n\\r\\n".encode())
                    chunks = []
                    while True:
                        chunk = client.recv(4096)
                        if not chunk:
                            break
                        chunks.append(chunk)
                header, body = b"".join(chunks).split(b"\\r\\n\\r\\n", 1)
                status, *fields = header.decode().split("\\r\\n")
                headers = dict((name.lower(), value.strip()) for name, value in (field.split(":", 1) for field in fields))
                return int(status.split()[1]), headers, body

            for target, allow in [("/v1/models", "GET"), ("/v1/models/tone/start", "POST")]:
                status, headers, body = raw_response("HEAD", target)
                assert status == 405 and headers["allow"] == allow
                assert "content-length" not in headers
                assert body == b"", (target, body)
                status, headers, body = raw_response("PUT", target)
                assert status == 405 and headers["allow"] == allow
                assert int(headers["content-length"]) == len(body)
                assert json.loads(body) == {"error": "method_not_allowed"}
            """)
    }

    @Test func headerAndPeerContract() {
        for method in ["GET", "POST"] {
            for (headers, valid) in [
                ("", true), ("Content-Length: 0", true), ("content-length: 00", true),
                ("Content-Length: 1", false), ("Content-Length: -1", false),
                ("Content-Length:", false), ("Content-Length: 0\r\nContent-Length: 0", false),
                ("Transfer-Encoding: chunked", false), ("Transfer-Encoding: identity\r\nContent-Length: 0", false),
            ] {
                let line = "\(method) /v1/models HTTP/1.1\r\nHost: localhost"
                let header = headers.isEmpty ? line : line + "\r\n" + headers
                #expect((ModelAPISocket.parseHeader(header) != nil) == valid)
            }
        }
        for (host, valid) in [
            ("", false), ("Host: localhost", true), ("host: localhost:80", true),
            ("Host: [::1]:80", true), ("Host: [garbage]", false), ("Host: [:::]", false),
            ("Host: [v1.foo]", true), ("Host: [vg.foo]", false), ("Host: [v1.]", false),
            ("Host: [fe80::1%25en0]", true), ("Host: [fe80::1%00]", false), ("Host: [::1%25]", false),
            ("Host: [fe80::1%25en%30]", true), ("Host: [fe80::1%25en%xx]", false),
            ("Host: [::ffff:127.0.0.1]", true), ("Host: [2001:db8::1]", true),
            ("Host: 127.0.0.1:80", true), ("Host:", false), ("Host: localhost/path", false),
            ("Host: user@localhost", false), ("Host: a b", false),
            ("Host: localhost\r\nHost: localhost", false),
        ] {
            let line = "POST /v1/models/tone/start HTTP/1.1"
            let header = host.isEmpty ? line : line + "\r\n" + host
            #expect((ModelAPISocket.parseHeader(header) != nil) == valid, "\(header)")
        }
        for rc: Int32 in [0, -1] {
            for uid: uid_t in [10, 11] {
                #expect(ModelAPISocket.authorizedPeer(result: rc, uid: uid, owner: 10) == (rc == 0 && uid == 10))
            }
        }
        for (remaining, wait) in [
            (Duration.seconds(2), Int32(2000)), (.milliseconds(350), 350), (.nanoseconds(1), 1),
            (.zero, 0), (.nanoseconds(-1), 0),
        ] {
            #expect(ModelAPISocket.headerWaitMilliseconds(remaining: remaining) == wait)
        }
    }

    @Test func fieldValueOctetContract() {
        for name in ["Host", "Authorization", "Content-Length", "Transfer-Encoding", "X-Ignored"] {
            for octet in Array(0...31) + [127] {
                let character = String(UnicodeScalar(octet)!)
                let value = name == "Host" ? "localhost" : name == "Content-Length" ? "0" : "Bearer token"
                let prefix = name == "Host" ? "" : "\r\nHost: localhost"
                let header = "POST /v1/models/tone/start HTTP/1.1" + prefix + "\r\n" + name + ": " + value + character
                #expect((ModelAPISocket.parseHeader(header) != nil) == (octet == 9 && name != "Transfer-Encoding"))
            }
        }
    }

    @Test func extendedDirectoryACLIsRefused() throws {
        let world = try DiscoveryFixture()
        defer { try? world.remove() }
        try FileManager.default.createDirectory(at: world.directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = ["+a", "everyone allow search", world.directory.path]
        try chmod.run()
        chmod.waitUntilExit()
        try #require(chmod.terminationStatus == 0)
        #expect(throws: POSIXError.self) { try world.listen() }
    }

    @Test func defaultLayoutInAnIsolatedHome() throws {
        let world = try DiscoveryFixture()
        defer { try? world.remove() }
        let root = world.root.appending(path: ".pipecat-service-toolbar")
        let directory = root.appending(path: "api")
        let path = ModelAPISocket.defaultPath(home: world.root)
        #expect(path.path == directory.appending(path: "v1.sock").path)
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: world.root)
        #expect(throws: POSIXError(.EACCES)) {
            try ModelAPISocket(path: path) { _, _ in .error(404, "not_found") }
        }
        try FileManager.default.removeItem(at: root)
        let listener = try ModelAPISocket(path: path) { _, _ in .error(404, "not_found") }
        defer { listener.stop() }
        for (item, mode): (URL, mode_t) in [
            (root, 0o700), (directory, 0o700), (path, 0o600), (directory.appending(path: ".lock"), 0o600)
        ] {
            var info = stat()
            try #require(lstat(item.path, &info) == 0)
            #expect(info.st_mode & 0o777 == mode)
        }
    }

    @Test func privateListenerIsExclusiveAndCanBeRestarted() async throws {
        let world = try DiscoveryFixture()
        defer { try? world.remove() }
        try await world.pythonAsync("""
            try:
                request("/v1/models")
            except FileNotFoundError:
                pass
            else:
                raise AssertionError("unexpected listener")
            """)
        let listener = try world.listen()
        defer { listener.stop() }
        #expect(throws: (any Error).self) { try world.listen() }
        try await world.pythonAsync("""
            import stat
            directory = os.stat(os.path.dirname(path))
            node = os.lstat(path)
            assert stat.S_IMODE(directory.st_mode) == 0o700
            assert stat.S_ISSOCK(node.st_mode) and stat.S_IMODE(node.st_mode) == 0o600
            assert request("/v1/models")[0] == 200
            """)
        listener.stop()
        #expect(!FileManager.default.fileExists(atPath: world.socket.path))
        let replacement = try world.listen()
        defer { replacement.stop() }
        listener.stop()
        try await world.pythonAsync("assert request('/v1/models')[0] == 200")
    }

    @Test func recoversStaleSocketAndPreservesReplacementOnStop() async throws {
        let world = try DiscoveryFixture()
        defer { try? world.remove() }
        try await world.pythonAsync("""
            os.mkdir(os.path.dirname(path), 0o700)
            with socket.socket(socket.AF_UNIX) as stale:
                stale.bind(path)
                os.chmod(path, 0o600)
            """)
        let listener = try world.listen()
        defer { listener.stop() }
        try await world.pythonAsync("""
            assert request("/v1/models")[0] == 200
            os.unlink(path)
            with open(path, "x") as f:
                f.write("replacement")
            """)
        listener.stop()
        #expect(try String(contentsOf: world.socket, encoding: .utf8) == "replacement")
    }

    @Test func refusesLivePeerEvenWithoutToolbarLock() async throws {
        let world = try DiscoveryFixture()
        defer { try? world.remove() }
        let peer = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(peer >= 0)
        defer { close(peer) }
        try FileManager.default.createDirectory(at: world.directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(world.socket.path.utf8CString)
        try #require(bytes.count <= MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes.map { UInt8(bitPattern: $0) })
        }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        address.sun_len = UInt8(size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(peer, $0, size) }
        }
        try #require(bound == 0)
        try #require(chmod(world.socket.path, 0o600) == 0)
        try #require(Darwin.listen(peer, 4) == 0)
        #expect(throws: (any Error).self) { try world.listen() }
        try await world.pythonAsync("""
            with socket.socket(socket.AF_UNIX) as client:
                client.settimeout(3)
                client.connect(path)
            """)
    }

    @Test func refusesSymlinksAndOversizedPath() throws {
        let world = try DiscoveryFixture()
        defer { try? world.remove() }
        let target = world.root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: world.directory, withDestinationURL: target)
        #expect(throws: (any Error).self) { try world.listen() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        try FileManager.default.removeItem(at: world.directory)
        try FileManager.default.moveItem(at: target, to: world.directory)
        try Data("sentinel".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: world.socket, withDestinationURL: target)
        #expect(throws: (any Error).self) { try world.listen() }
        #expect(try String(contentsOf: target, encoding: .utf8) == "sentinel")
        let oversized = world.directory.appendingPathComponent(String(repeating: "x", count: 110))
        #expect(throws: POSIXError(.ENAMETOOLONG)) {
            try ModelAPISocket(path: oversized) { _, _ in
                .error(404, "not_found")
            }
        }
    }
}
