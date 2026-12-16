import Foundation
import VeriCarryPlatformSockets
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
}

struct HTTPResponseWriter: Sendable {
    let connection: Socket

    func respond(status: Int, contentType: String = "application/json", body: Data) {
        let reason = switch status {
        case 200: "OK"
        case 400: "Bad Request"
        case 404: "Not Found"
        case 413: "Payload Too Large"
        case 502: "Bad Gateway"
        default: "Error"
        }
        let header = Data(("HTTP/1.1 \(status) \(reason)\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n\r\n").utf8)
        send(header)
        send(body)
    }

    func begin(status: Int, headers: [String: String]) {
        var lines = ["HTTP/1.1 \(status) OK", "Connection: close"]
        lines += headers.map { "\($0.key): \($0.value)" }
        lines.append("")
        send(Data((lines.joined(separator: "\r\n") + "\r\n").utf8))
    }

    func chunk(_ data: Data) {
        var bytes = Data("\(String(data.count, radix: 16))\r\n".utf8)
        bytes.append(data)
        bytes.append(Data("\r\n".utf8))
        send(bytes)
    }

    func finish() {
        send(Data("0\r\n\r\n".utf8))
    }

    private func send(_ data: Data) {
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                guard let pointer = buffer.baseAddress?.advanced(by: offset) else { return }
                let sent = PlatformSockets.send(
                    connection, bytes: pointer, count: buffer.count - offset)
                guard sent > 0 else { return }
                offset += sent
            }
        }
    }
}

actor LoopbackHTTPServer {
    let configuration: HeadlessConfiguration
    let relay: OpenAIRelay

    init(configuration: HeadlessConfiguration, session: URLSession) {
        self.configuration = configuration
        self.relay = OpenAIRelay(configuration: configuration, session: session)
    }

    func run() async throws {
        let descriptor = try PlatformSockets.listen(port: configuration.port)
        defer { PlatformSockets.close(descriptor) }
        try Task.checkCancellation()
        await withTaskCancellationHandler {
            // shortcut: loopback connections are serial; add a bounded connection pool if multi-client latency matters.
            accepting: while !Task.isCancelled {
                let accepted = await Task.detached {
                    PlatformSockets.accept(descriptor, waitingMilliseconds: 250)
                }.value
                switch accepted {
                case .connection(let connection):
                    let bytes = await Task.detached {
                        receiveRequest(connection: connection)
                    }.value
                    await handle(bytes, connection: connection)
                    PlatformSockets.close(connection)
                case .timedOut:
                    // The loop's only job here is to re-check cancellation.
                    continue
                case .failed:
                    break accepting
                }
            }
        } onCancel: {
            PlatformSockets.shutdown(descriptor)
        }
    }

    private func handle(_ bytes: Data, connection: Socket) async {
        let writer = HTTPResponseWriter(connection: connection)
        do {
            let request = try parseRequest(bytes)
            if (request.method, request.path) == ("GET", "/health") {
                writer.respond(status: 200, body: Data(#"{"status":"ok"}"#.utf8))
                return
            }
            await relay.handle(request, writer: writer)
        } catch let error as HeadlessError {
            switch error {
            case .invalidRequest:
                writer.respond(status: 400, body: Data("{\"error\":\"invalid_request\"}".utf8))
            default:
                writer.respond(status: 400, body: Data(#"{"error":"bad_request"}"#.utf8))
            }
        } catch {
            writer.respond(status: 400, body: Data(#"{"error":"bad_request"}"#.utf8))
        }
    }
}

func receiveRequest(connection: Socket) -> Data {
    var bytes = Data()
    var buffer = [UInt8](repeating: 0, count: 8 * 1024)
    while bytes.count <= 1024 * 1024 + 64 * 1024 {
        guard let count = PlatformSockets.receive(connection, maximum: buffer.count, into: &buffer) else { break }
        if count == 0 { break }
        bytes.append(contentsOf: buffer.prefix(count))
        if let marker = bytes.range(of: Data("\r\n\r\n".utf8)),
           let headers = String(data: bytes[..<marker.upperBound], encoding: .utf8) {
            let length = headers.split(whereSeparator: \.isNewline).dropFirst().compactMap { line -> Int? in
                let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, parts[0].lowercased() == "content-length" else { return nil }
                return Int(parts[1].trimmingCharacters(in: .whitespaces))
            }.first
            if bytes.count >= marker.upperBound + (length ?? 0) { break }
        }
    }
    return bytes
}

func parseRequest(_ bytes: Data) throws -> HTTPRequest {
    guard let separator = bytes.range(of: Data("\r\n\r\n".utf8)),
          separator.lowerBound <= 64 * 1024,
          let text = String(data: bytes[..<separator.lowerBound], encoding: .utf8)
    else { throw HeadlessError.invalidRequest("incomplete headers") }
    var lines = text.split(separator: "\r\n", omittingEmptySubsequences: false).makeIterator()
    guard let first = lines.next() else { throw HeadlessError.invalidRequest("missing request line") }
    let parts = first.split(separator: " ", omittingEmptySubsequences: false)
    guard parts.count == 3, parts[2] == "HTTP/1.1" else {
        throw HeadlessError.invalidRequest("invalid request line")
    }
    var headers: [String: String] = [:]
    var contentLength = 0
    while let line = lines.next(), !line.isEmpty {
        guard let colon = line.firstIndex(of: ":") else {
            throw HeadlessError.invalidRequest("invalid header")
        }
        let name = line[..<colon].lowercased()
        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        if name == "transfer-encoding" {
            throw HeadlessError.invalidRequest("chunked requests are not supported")
        }
        if name == "content-length" {
            guard headers.updateValue(value, forKey: name) == nil else {
                throw HeadlessError.invalidRequest("duplicate content length")
            }
            guard let length = Int(value), length >= 0 else {
                throw HeadlessError.invalidRequest("invalid content length")
            }
            contentLength = length
        } else {
            headers[name] = value
        }
    }
    guard contentLength <= 1024 * 1024,
          bytes.count >= separator.upperBound + contentLength else {
        throw HeadlessError.invalidRequest("incomplete or oversized body")
    }
    return HTTPRequest(
        method: String(parts[0]), path: String(parts[1].split(separator: "?", maxSplits: 1)[0]),
        headers: headers,
        body: Data(bytes[separator.upperBound..<separator.upperBound + contentLength]))
}
