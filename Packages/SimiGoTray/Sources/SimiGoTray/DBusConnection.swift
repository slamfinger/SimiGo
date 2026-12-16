#if canImport(Glibc) || canImport(Darwin)
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Where the session bus listens. Parsed from `DBUS_SESSION_BUS_ADDRESS` the
/// same way libdbus does for the `unix:` transport, with the runtime-dir
/// fallback systemd user sessions rely on.
public struct DBusAddress: Equatable, Sendable {
    public let path: String
    public let isAbstract: Bool

    public init(path: String, isAbstract: Bool = false) {
        self.path = path
        self.isAbstract = isAbstract
    }
}

public struct DBusConnectionError: Error, CustomStringConvertible {
    public let description: String

    public init(_ description: String) {
        self.description = description
    }
}

/// A single-threaded D-Bus connection over a Unix socket: SASL EXTERNAL
/// authentication, then the ordinary message stream. It knows nothing about
/// trays; it sends calls and answers them.
public final class DBusConnection {
    private var fd: Int32
    private var readBuffer: [UInt8] = []
    private var serialCounter: UInt32 = 0
    public private(set) var uniqueName = ""

    public static func sessionAddress(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> DBusAddress? {
        if let raw = environment["DBUS_SESSION_BUS_ADDRESS"] {
            for entry in raw.split(separator: ";") {
                let text = String(entry)
                guard text.hasPrefix("unix:") else { continue }
                let body = String(text.dropFirst("unix:".count))
                var path: String?
                var isAbstract = false
                var wantsRuntime = false
                for pair in body.split(separator: ",") {
                    let parts = pair.split(separator: "=", maxSplits: 1)
                    guard parts.count == 2 else { continue }
                    let key = String(parts[0])
                    let value = percentDecode(String(parts[1]))
                    switch key {
                    case "path":
                        path = value
                    case "abstract":
                        path = value
                        isAbstract = true
                    case "runtime":
                        wantsRuntime = value == "yes"
                    default:
                        break
                    }
                }
                if wantsRuntime, path == nil {
                    let directory = environment["XDG_RUNTIME_DIR"] ?? "/run/user/\(getuid())"
                    path = directory + "/bus"
                }
                if let path {
                    return DBusAddress(path: path, isAbstract: isAbstract)
                }
            }
        }
        let directory = environment["XDG_RUNTIME_DIR"] ?? "/run/user/\(getuid())"
        let candidate = directory + "/bus"
        if FileManager.default.fileExists(atPath: candidate) {
            return DBusAddress(path: candidate)
        }
        return nil
    }

    public init(address: DBusAddress) throws {
        #if canImport(Glibc)
        let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        guard descriptor >= 0 else {
            throw DBusConnectionError(
                "socket: \(String(cString: strerror(errno)))")
        }
        #if canImport(Darwin)
        var noSIGPIPE: Int32 = 1
        _ = setsockopt(
            descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE,
            socklen_t(MemoryLayout<Int32>.size))
        #endif

        var addressValue = sockaddr_un()
        addressValue.sun_family = sa_family_t(AF_UNIX)
        #if canImport(Darwin)
        addressValue.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        let pathBytes = Array(address.path.utf8)
        let pathOffset =
            MemoryLayout<sockaddr_un>.size - MemoryLayout.size(ofValue: addressValue.sun_path)
        var addressLength: socklen_t
        if address.isAbstract {
            #if canImport(Glibc)
            let capacity = MemoryLayout.size(ofValue: addressValue.sun_path)
            guard pathBytes.count + 1 <= capacity else {
                _ = close(descriptor)
                throw DBusConnectionError("abstract socket name is too long")
            }
            withUnsafeMutableBytes(of: &addressValue.sun_path) { raw in
                raw[0] = 0
                for (index, byte) in pathBytes.enumerated() {
                    raw[index + 1] = byte
                }
            }
            addressLength = socklen_t(pathOffset + 1 + pathBytes.count)
            #else
            _ = close(descriptor)
            throw DBusConnectionError("abstract sockets are Linux-only")
            #endif
        } else {
            let capacity = MemoryLayout.size(ofValue: addressValue.sun_path)
            guard pathBytes.count + 1 <= capacity else {
                _ = close(descriptor)
                throw DBusConnectionError("socket path is too long: \(address.path)")
            }
            withUnsafeMutableBytes(of: &addressValue.sun_path) { raw in
                for (index, byte) in pathBytes.enumerated() {
                    raw[index] = byte
                }
            }
            addressLength = socklen_t(pathOffset + pathBytes.count + 1)
        }

        let connected = withUnsafePointer(to: &addressValue) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, addressLength)
            }
        }
        guard connected == 0 else {
            let code = errno
            _ = close(descriptor)
            throw DBusConnectionError(
                "connect \(address.path): \(String(cString: strerror(code)))")
        }
        self.fd = descriptor
    }

    deinit {
        closeConnection()
    }

    // MARK: - Authentication

    public func authenticate() throws {
        let uid = String(getuid())
        let hex = uid.utf8.map { String(format: "%02x", $0) }.joined()
        var request: [UInt8] = [0]
        request.append(contentsOf: Array("AUTH EXTERNAL \(hex)\r\n".utf8))
        try write(request)
        let reply = try readLine()
        guard reply == "OK" || reply.hasPrefix("OK ") else {
            throw DBusConnectionError("D-Bus authentication rejected: \(reply)")
        }
        try write(Array("BEGIN\r\n".utf8))
    }

    // MARK: - Sending

    public func write(_ bytes: [UInt8]) throws {
        var sent = 0
        while sent < bytes.count {
            let written: Int = bytes.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return 0 }
                let pointer = base.advanced(by: sent)
                #if canImport(Glibc)
                return send(fd, pointer, bytes.count - sent, Int32(MSG_NOSIGNAL))
                #else
                return send(fd, pointer, bytes.count - sent, 0)
                #endif
            }
            if written < 0 {
                if errno == EINTR { continue }
                throw DBusConnectionError(
                    "send: \(String(cString: strerror(errno)))")
            }
            sent += written
        }
    }

    public func nextSerial() -> UInt32 {
        serialCounter &+= 1
        if serialCounter == 0 { serialCounter = 1 }
        return serialCounter
    }

    public func call(
        destination: String,
        path: String,
        interfaceName: String,
        member: String,
        signature: String = "",
        body: (inout DBusWire.Encoder) -> Void = { _ in },
        whileWaiting: ((DBusWire.Message) throws -> Void)? = nil
    ) throws -> DBusWire.Message {
        let serial = nextSerial()
        let bytes = DBusMessageBuilder.methodCall(
            serial: serial,
            destination: destination,
            path: path,
            interfaceName: interfaceName,
            member: member,
            signature: signature,
            body: body)
        try write(bytes)
        while true {
            let message = try readMessage()
            if message.type == .methodReturn, message.replySerial == serial {
                return message
            }
            if message.type == .error, message.replySerial == serial {
                var reader = DBusWire.Reader(
                    bytes: message.body, endianness: message.endianness)
                let text = (try? reader.readString()) ?? ""
                throw DBusConnectionError(
                    "\(message.errorName ?? "D-Bus error"): \(text)")
            }
            // The counterpart may ask us questions before it answers this call
            // (GNOME's watcher does: it starts the indicator proxy inside
            // RegisterStatusNotifierItem). Dropping those requests deadlocks
            // both sides until the default 25 s call timeout.
            if message.type == .methodCall, let whileWaiting {
                try whileWaiting(message)
            }
        }
    }

    public func hello() throws -> String {
        let reply = try call(
            destination: "org.freedesktop.DBus",
            path: "/org/freedesktop/DBus",
            interfaceName: "org.freedesktop.DBus",
            member: "Hello")
        var reader = DBusWire.Reader(
            bytes: reply.body, endianness: reply.endianness)
        let name = try reader.readString()
        uniqueName = name
        return name
    }

    @discardableResult
    public func requestName(_ name: String) throws -> UInt32 {
        let reply = try call(
            destination: "org.freedesktop.DBus",
            path: "/org/freedesktop/DBus",
            interfaceName: "org.freedesktop.DBus",
            member: "RequestName",
            signature: "su"
        ) { encoder in
            encoder.writeString(name)
            encoder.writeUInt32(0)
        }
        var reader = DBusWire.Reader(
            bytes: reply.body, endianness: reply.endianness)
        return try reader.readUInt32()
    }

    public func sendReply(
        to message: DBusWire.Message,
        signature: String = "",
        body: [UInt8] = []
    ) throws {
        let serial = nextSerial()
        let bytes = DBusMessageBuilder.methodReturn(
            serial: serial,
            replySerial: message.serial,
            destination: message.sender,
            signature: signature,
            body: body)
        try write(bytes)
    }

    public func sendError(
        to message: DBusWire.Message,
        name: String,
        text: String
    ) throws {
        let serial = nextSerial()
        let bytes = DBusMessageBuilder.error(
            serial: serial,
            replySerial: message.serial,
            destination: message.sender,
            name: name,
            message: text)
        try write(bytes)
    }

    // MARK: - Receiving

    public func readMessage() throws -> DBusWire.Message {
        while readBuffer.count < 16 {
            try fill()
        }
        let endianness: DBusWire.Endianness =
            readBuffer[0] == DBusWire.Endianness.big.rawValue ? .big : .little
        let bodyLength = Int(readUInt32(readBuffer, 4, endianness))
        let fieldsLength = Int(readUInt32(readBuffer, 12, endianness))
        guard fieldsLength <= 16 * 1024 * 1024, bodyLength <= 64 * 1024 * 1024 else {
            throw DBusConnectionError("D-Bus message exceeds the accepted size")
        }
        let bodyStart = (16 + fieldsLength + 7) & ~7
        let total = bodyStart + bodyLength
        while readBuffer.count < total {
            try fill()
        }
        let messageBytes = Array(readBuffer[0..<total])
        readBuffer.removeFirst(total)
        return try DBusWire.parse(messageBytes)
    }

    public func shutdownConnection() {
        if fd >= 0 {
            #if canImport(Glibc)
            _ = Glibc.shutdown(fd, Int32(SHUT_RDWR))
            #else
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            #endif
        }
    }

    public func closeConnection() {
        if fd >= 0 {
            _ = close(fd)
            fd = -1
        }
    }

    // MARK: - Socket helpers

    private func fill() throws {
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = chunk.withUnsafeMutableBytes { rawBuffer in
                read(fd, rawBuffer.baseAddress, rawBuffer.count)
            }
            if count > 0 {
                readBuffer.append(contentsOf: chunk[0..<count])
                return
            }
            if count < 0 && errno == EINTR { continue }
            if count == 0 { throw DBusConnectionError("D-Bus connection closed") }
            throw DBusConnectionError(
                "read: \(String(cString: strerror(errno)))")
        }
    }

    private func readLine() throws -> String {
        var bytes: [UInt8] = []
        while true {
            var byte: UInt8 = 0
            let count = read(fd, &byte, 1)
            if count == 1 {
                if byte == 0x0A { break }
                bytes.append(byte)
                continue
            }
            if count < 0 && errno == EINTR { continue }
            throw DBusConnectionError("D-Bus connection closed during authentication")
        }
        if bytes.last == 0x0D { bytes.removeLast() }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func readUInt32(
        _ bytes: [UInt8], _ offset: Int, _ endianness: DBusWire.Endianness
    ) -> UInt32 {
        let b0 = UInt32(bytes[offset])
        let b1 = UInt32(bytes[offset + 1])
        let b2 = UInt32(bytes[offset + 2])
        let b3 = UInt32(bytes[offset + 3])
        return endianness == .little
            ? b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
            : (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }

    private static func percentDecode(_ value: String) -> String {
        let input = Array(value.utf8)
        var output: [UInt8] = []
        var index = 0
        while index < input.count {
            if input[index] == 0x25, index + 2 < input.count,
               let high = hexValue(input[index + 1]),
               let low = hexValue(input[index + 2]) {
                output.append(high << 4 | low)
                index += 3
            } else {
                output.append(input[index])
                index += 1
            }
        }
        return String(decoding: output, as: UTF8.self)
    }
}
#endif
