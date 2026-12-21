import Darwin
import Foundation

/// One HTTP request per connection. The dispatch source owns the listening descriptor.
public final class ModelAPISocket: Sendable {
    private static let runtimeDirectoryName = ".pipecat-service-toolbar"

    public static func launchPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        if let suite = environment[PreferencesDomain.suiteVariable], !suite.isEmpty { return nil }
        return defaultPath()
    }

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
            var uid = uid_t.max
            var gid = gid_t.max
            guard Self.authorizedPeer(result: getpeereid(client, &uid, &gid), uid: uid, owner: geteuid()) else {
                close(client)
                return
            }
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
                        Self.reply(result, omitBody: request?.0 == "HEAD", to: client)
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
        // POSIX mode bits do not describe permissions granted by a Darwin extended ACL.
        if let acl = acl_get_link_np(url.path, ACL_TYPE_EXTENDED) {
            acl_free(UnsafeMutableRawPointer(acl))
            throw POSIXError(.EACCES)
        }
        guard errno == ENOENT else { throw failure() }
    }

    static func authorizedPeer(result: Int32, uid: uid_t, owner: uid_t) -> Bool {
        result == 0 && uid == owner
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
        while data.count < 8192 {
            let milliseconds = headerWaitMilliseconds(remaining: ContinuousClock.now.duration(to: end))
            guard milliseconds > 0 else { return nil }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, milliseconds) > 0 else { return nil }
            let n = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
            guard n > 0, ContinuousClock.now < end else { return nil }
            data.append(contentsOf: buffer.prefix(n))
            if let end = data.range(of: Data("\r\n\r\n".utf8)) {
                guard end.upperBound == data.count, end.upperBound <= 8192,
                    let header = String(data: data[..<end.lowerBound], encoding: .utf8)
                else { return nil }
                return parseHeader(header)
            }
        }
        return nil
    }

    static func headerWaitMilliseconds(remaining: Duration) -> Int32 {
        guard remaining > .zero else { return 0 }
        let parts = remaining.components
        let attosecondsPerMillisecond: Int64 = 1_000_000_000_000_000
        let partial = (parts.attoseconds + attosecondsPerMillisecond - 1) / attosecondsPerMillisecond
        return Int32(parts.seconds * 1000 + partial)
    }

    static func parseHeader(_ header: String) -> (String, String, String?)? {
        let lines = header.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count == 3, parts[2] == "HTTP/1.1" else { return nil }
        var authorization: String?
        var sawLength = false
        var sawHost = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                line[..<colon].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "!#$%&'*+-.^_`|~".contains($0)) })
            else { return nil }
            let rawValue = line[line.index(after: colon)...]
            guard rawValue.utf8.allSatisfy({ $0 == 9 || ($0 >= 32 && $0 != 127) }) else { return nil }
            let value = rawValue.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            switch line[..<colon].lowercased() {
            case "host":
                guard !sawHost, !value.isEmpty,
                    value.utf8.allSatisfy({ $0 > 32 && $0 < 127 }),
                    !value.contains(where: { "/?#@,\\".contains($0) }),
                    let authority = URLComponents(string: "http://" + value),
                    let host = authority.host, !host.isEmpty,
                    validIPLiteral(value),
                    authority.user == nil, authority.password == nil,
                    authority.path.isEmpty, authority.query == nil, authority.fragment == nil
                else { return nil }
                sawHost = true
            case "transfer-encoding": return nil
            case "content-length":
                guard !sawLength, !value.isEmpty, value.allSatisfy({ $0 == "0" }) else { return nil }
                sawLength = true
            case "authorization":
                guard authorization == nil else { return nil }
                authorization = value
            default: break
            }
        }
        guard sawHost else { return nil }
        return (String(parts[0]), String(parts[1]), authorization)
    }

    private static func validIPLiteral(_ authority: String) -> Bool {
        guard authority.hasPrefix("[") else { return !authority.contains("[") && !authority.contains("]") }
        guard let end = authority.firstIndex(of: "]") else { return false }
        let literal = authority[authority.index(after: authority.startIndex)..<end]
        if literal.first == "v" || literal.first == "V" {
            let parts = literal.dropFirst().split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
            return parts.count == 2 && !parts[0].isEmpty && parts[0].allSatisfy { $0.isASCII && $0.isHexDigit }
                && !parts[1].isEmpty && parts[1].allSatisfy {
                    $0.isASCII && ($0.isLetter || $0.isNumber || "-._~!$&'()*+;=:".contains($0))
                }
        }
        let addressText: Substring
        if let zone = literal.range(of: "%25") {
            addressText = literal[..<zone.lowerBound]
            let scope = literal[zone.upperBound...]
            guard !scope.isEmpty else { return false }
            var remaining = scope[...]
            while let first = remaining.first {
                remaining = remaining.dropFirst()
                if first == "%" {
                    let hex = remaining.prefix(2)
                    guard hex.count == 2, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return false }
                    remaining = remaining.dropFirst(2)
                } else if !(first.isASCII && (first.isLetter || first.isNumber || "-._~".contains(first))) {
                    return false
                }
            }
        } else {
            addressText = literal
        }
        guard !addressText.contains("%") else { return false }
        var address = in6_addr()
        return inet_pton(AF_INET6, String(addressText), &address) == 1
    }

    private static func reply(_ result: ModelAPIResponse, omitBody: Bool, to fd: Int32) {
        var one: Int32 = 1
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        guard
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
                == 0,
            setsockopt(
                fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0
        else { return }
        let phrase = HTTPURLResponse.localizedString(forStatusCode: result.status)
        let metadata: String
        switch result.status {
        case 401: metadata = "WWW-Authenticate: Bearer\r\n"
        case 405:
            metadata = result.allowedMethod.map { "Allow: \($0.rawValue)\r\n" } ?? ""
        default: metadata = ""
        }
        let contentLength = omitBody ? "" : "Content-Length: \(result.body.count)\r\n"
        var bytes = Data(
            "HTTP/1.1 \(result.status) \(phrase)\r\nContent-Type: application/json\r\n\(contentLength)Connection: close\r\n\(metadata)\r\n"
                .utf8)
        if !omitBody { bytes.append(result.body) }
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
