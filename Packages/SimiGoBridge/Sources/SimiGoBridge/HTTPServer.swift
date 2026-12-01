import Darwin
import Foundation

public enum HTTPServerError: Error, CustomStringConvertible {
    case bind(String)

    public var description: String {
        switch self {
        case .bind(let reason): return "cannot bind loopback server: \(reason)"
        }
    }
}

/// Minimal HTTP/1.1 server bound to 127.0.0.1 only. One request per connection,
/// `Connection: close`, bounded body. No keep-alive, no chunked encoding.
public final class HTTPServer {
    private let bridge: Bridge
    private let requestedPort: UInt16
    private var listenFD: Int32 = -1
    private var acceptThread: Thread?

    public init(bridge: Bridge, port: UInt16 = 8766) {
        self.bridge = bridge
        self.requestedPort = port
    }

    public private(set) var port: UInt16 = 0

    public func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HTTPServerError.bind("socket() failed") }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = requestedPort.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let reason = String(cString: strerror(errno))
            close(fd)
            throw HTTPServerError.bind(reason)
        }
        guard listen(fd, 16) == 0 else {
            let reason = String(cString: strerror(errno))
            close(fd)
            throw HTTPServerError.bind(reason)
        }
        port = Self.boundPort(fd) ?? requestedPort
        listenFD = fd

        let thread = Thread { [weak self] in self?.acceptLoop() }
        thread.name = "simigo-bridge.accept"
        acceptThread = thread
        thread.start()
    }

    public func stop() {
        if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
    }

    private static func boundPort(_ fd: Int32) -> UInt16? {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard result == 0 else { return nil }
        return UInt16(bigEndian: address.sin_port)
    }

    private func acceptLoop() {
        while listenFD >= 0 {
            let client = accept(listenFD, nil, nil)
            if client < 0 { break }
            DispatchQueue.global().async { [weak self] in
                self?.serve(client)
            }
        }
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            let read = recv(client, &chunk, chunk.count, 0)
            if read <= 0 { return }
            buffer.append(contentsOf: chunk[0..<read])
            headerEnd = buffer.range(of: Data("\r\n\r\n".utf8))
            if buffer.count > 1_048_576 { return }
        }
        guard let headerEnd else { return }
        let headerText = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
        let bodyStart = headerEnd.upperBound

        var lines = headerText.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return }
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return }
        let method = String(requestLine[0])
        let path = String(requestLine[1])

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        if contentLength > 4_194_304 { return }
        while buffer.count - bodyStart < contentLength {
            let read = recv(client, &chunk, chunk.count, 0)
            if read <= 0 { return }
            buffer.append(contentsOf: chunk[0..<read])
        }
        let body = buffer.subdata(in: bodyStart..<(bodyStart + contentLength))

        let response = bridge.handle(method: method, path: path, headers: headers, body: body)
        var payload = Data("HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n".utf8)
        payload.append(Data("Content-Type: \(response.contentType)\r\n".utf8))
        payload.append(Data("Content-Length: \(response.body.count)\r\n".utf8))
        payload.append(Data("Cache-Control: no-store\r\n".utf8))
        payload.append(Data("Connection: close\r\n\r\n".utf8))
        payload.append(response.body)
        payload.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let written = send(client, raw.baseAddress!.advanced(by: sent), raw.count - sent, 0)
                if written <= 0 { break }
                sent += written
            }
        }
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 500: return "Internal Server Error"
        default: return "Response"
        }
    }
}
