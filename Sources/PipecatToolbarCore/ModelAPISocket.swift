import Darwin
import Foundation

/// One HTTP request per connection. The dispatch source owns the listening descriptor.
public final class ModelAPISocket: Sendable {
    private static let runtimeDirectoryName = ".pipecat-service-toolbar"

    public static func defaultPath(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appending(path: runtimeDirectoryName).appending(path: "api/v1.sock")
    }

    public typealias Handler = @Sendable (String, String) async -> ModelAPIResponse
    private let source: DispatchSourceRead
    private let cleanup: @Sendable () -> Void
    private let stopped = NSLock()
    private nonisolated(unsafe) var isStopped = false

    public convenience init(path: URL, handler: @escaping Handler) throws {
        try self.init(path: path) { method, target, _ in await handler(method, target) }
    }

    public init(path: URL, handler: @escaping @Sendable (String, String, String?) async -> ModelAPIResponse) throws {
        let directory = path.deletingLastPathComponent()
        var address = sockaddr_un()
        let bytes = Array(path.path.utf8) + [UInt8(0)]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw POSIXError(.ENAMETOOLONG)
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let root = directory.deletingLastPathComponent()
        if root.lastPathComponent == Self.runtimeDirectoryName {
            try Self.ensurePrivateDirectory(root)
        } else {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        try Self.ensurePrivateDirectory(directory)
        var statbuf = stat()
        let lock = open(
            directory.appending(path: ".lock").path,
            O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard lock >= 0 else { throw Self.failure() }
        var success = false
        defer { if !success { close(lock) } }
        guard fstat(lock, &statbuf) == 0, statbuf.st_uid == geteuid(),
            statbuf.st_mode & S_IFMT == S_IFREG,
            statbuf.st_nlink == 1
        else { throw POSIXError(.EACCES) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Self.failure() }
        defer { if !success { _ = flock(lock, LOCK_UN) } }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.failure() }
        defer { if !success { close(fd) } }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            throw Self.failure()
        }
        try withUnsafePointer(to: &address) { ptr in
            try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                let length = socklen_t(MemoryLayout<sockaddr_un>.size)
                if lstat(path.path, &statbuf) == 0 {
                    guard statbuf.st_uid == geteuid(), statbuf.st_mode & S_IFMT == S_IFSOCK else {
                        throw POSIXError(.EACCES)
                    }
                    let probe = socket(AF_UNIX, SOCK_STREAM, 0)
                    guard probe >= 0 else { throw Self.failure() }
                    defer { close(probe) }
                    guard fcntl(probe, F_SETFL, O_NONBLOCK) == 0 else { throw Self.failure() }
                    guard connect(probe, sa, length) < 0 else { throw POSIXError(.EADDRINUSE) }
                    guard errno == ECONNREFUSED else { throw Self.failure() }
                    guard Self.matches(path, statbuf), unlink(path.path) == 0 else {
                        throw POSIXError(.EACCES)
                    }
                } else if errno != ENOENT {
                    throw Self.failure()
                }
                guard bind(fd, sa, length) == 0 else { throw Self.failure() }
            }
        }
        guard lstat(path.path, &statbuf) == 0 else { throw Self.failure() }
        let identity = statbuf
        cleanup = {
            if Self.matches(path, identity) { unlink(path.path) }
            // A concurrent process launch can briefly hold another reference to this open file.
            _ = flock(lock, LOCK_UN)
            close(lock)
        }
        guard chmod(path.path, 0o600) == 0, listen(fd, 16) == 0 else {
            let error = Self.failure()
            if Self.matches(path, identity) { unlink(path.path) }
            throw error
        }
        let source = DispatchSource.makeReadSource(
            fileDescriptor: fd, queue: DispatchQueue(label: "ai.pipecat.model-api"))
        self.source = source
        let slots = DispatchSemaphore(value: 16)
        source.setEventHandler {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            guard slots.wait(timeout: .now()) == .success else {
                close(client)
                return
            }
            guard fcntl(client, F_SETFD, FD_CLOEXEC) == 0, fcntl(client, F_SETFL, 0) == 0 else {
                close(client)
                slots.signal()
                return
            }
            DispatchQueue.global(qos: .utility).async {
                let request = Self.request(client)
                Task {
                    let result: ModelAPIResponse
                    if let (method, target, authorization) = request {
                        result = await handler(method, target, authorization)
                    } else {
                        result = .error(400, "bad_request")
                    }
                    DispatchQueue.global(qos: .utility).async {
                        Self.reply(result, to: client)
                        close(client)
                        slots.signal()
                    }
                }
            }
        }
        source.setCancelHandler { close(fd) }
        success = true
        source.resume()
    }

    public func stop() {
        stopped.withLock {
            guard !isStopped else { return }
            isStopped = true
            source.cancel()
            cleanup()
        }
    }

    deinit { stop() }

    private static func ensurePrivateDirectory(_ url: URL) throws {
        if mkdir(url.path, 0o700) < 0 && errno != EEXIST { throw failure() }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == geteuid(),
            info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700
        else { throw POSIXError(.EACCES) }
    }

    private static func failure() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func matches(_ url: URL, _ expected: stat) -> Bool {
        var actual = stat()
        return lstat(url.path, &actual) == 0 && actual.st_dev == expected.st_dev
            && actual.st_ino == expected.st_ino
            && actual.st_mode & S_IFMT == S_IFSOCK && actual.st_uid == geteuid()
    }

    private static func request(_ fd: Int32) -> (String, String, String?)? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        let end = ContinuousClock.now + .seconds(2)
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        guard
            setsockopt(
                fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0
        else { return nil }
        while data.count < 8192 && ContinuousClock.now < end {
            let n = recv(fd, &buffer, buffer.count, 0)
            guard n > 0 else { return nil }
            data.append(contentsOf: buffer.prefix(n))
            if let end = data.range(of: Data("\r\n\r\n".utf8)) {
                guard end.upperBound <= 8192,
                    let header = String(data: data[..<end.lowerBound], encoding: .utf8)
                else { return nil }
                let lines = header.components(separatedBy: "\r\n")
                let parts = lines[0].split(separator: " ")
                guard parts.count == 3, parts[2] == "HTTP/1.1" else { return nil }
                var authorization: String?
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                        line[..<colon].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "!#$%&'*+-.^_`|~".contains($0)) })
                    else { return nil }
                    if line[..<colon].lowercased() == "authorization" {
                        guard authorization == nil else { return nil }
                        authorization = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    }
                }
                return (String(parts[0]), String(parts[1]), authorization)
            }
        }
        return nil
    }

    private static func reply(_ result: ModelAPIResponse, to fd: Int32) {
        var one: Int32 = 1
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        guard
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
                == 0,
            setsockopt(
                fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0
        else { return }
        let phrase = HTTPURLResponse.localizedString(forStatusCode: result.status)
        var bytes = Data(
            "HTTP/1.1 \(result.status) \(phrase)\r\nContent-Type: application/json\r\nContent-Length: \(result.body.count)\r\nConnection: close\r\n\r\n"
                .utf8)
        bytes.append(result.body)
        bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, raw.baseAddress! + offset, raw.count - offset, 0)
                guard n > 0 else { break }
                offset += n
            }
        }
    }
}
