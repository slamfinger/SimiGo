#if os(Windows) || os(Linux)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import VeriCarrySocketTransport
#if canImport(Glibc)
import Glibc
#endif

/// Starting the host the tray was shipped beside. Both off-Apple trays use
/// this: the tray is a launcher, not a second product, so it only spawns a
/// host when nothing answers `/health` and never kills a host it did not start.
enum HostLauncher {

    /// Returns the child this tray started, or nil when a host was already
    /// answering. A host that misses the deadline is reported and the tray
    /// still appears: a tray that refused to exist until a model was loaded
    /// would be unusable on a fresh machine.
    static func ensureRunning(
        plan: TrayPlan, environment: [String: String]
    ) -> Process? {
        if isHealthy(plan: plan) { return nil }
        guard let executable = serverExecutable() else {
            FileHandle.standardError.write(
                Data("vericarry-tray: \(serverName) is not beside this executable\n".utf8))
            return nil
        }
        let process = Process()
        process.executableURL = executable
        var childEnvironment = environment
        childEnvironment["VERICARRY_HTTP_PORT"] = String(plan.port)
        process.environment = childEnvironment
        do {
            try process.run()
        } catch {
            FileHandle.standardError.write(
                Data("vericarry-tray: could not start the host: \(error)\n".utf8))
            return nil
        }
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if isHealthy(plan: plan) { return process }
            if !process.isRunning { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        FileHandle.standardError.write(
            Data("vericarry-tray: host did not answer \(plan.healthURL) within 30s\n".utf8))
        return process.isRunning ? process : nil
    }

    private static var serverName: String {
        #if os(Windows)
        return "vericarry-server.exe"
        #else
        return "vericarry-server"
        #endif
    }

    static func serverExecutable() -> URL? {
        guard let directory = executableDirectory() else { return nil }
        let candidate = directory.appendingPathComponent(serverName)
        return FileManager.default.isExecutableFile(atPath: candidate.path)
            ? candidate : nil
    }

    private static func executableDirectory() -> URL? {
        #if os(Linux)
        var buffer = [CChar](repeating: 0, count: 4096)
        let count = readlink("/proc/self/exe", &buffer, buffer.count - 1)
        if count > 0 {
            let path = String(cString: buffer)
            return URL(fileURLWithPath: path).deletingLastPathComponent()
        }
        #endif
        return Bundle.main.executableURL?.deletingLastPathComponent()
    }

    private static func isHealthy(plan: TrayPlan) -> Bool {
        switch plan.listenMode {
        case .localhost:
            return plaintextHealthy(port: plan.port)
        case .lan:
            // LAN mode terminates TLS on every interface, loopback included.
            return PlatformTLSHealthProbe.healthy(port: UInt16(plan.port))
        }
    }

    private static func plaintextHealthy(port: Int) -> Bool {
        #if os(Windows)
        guard let target = URL(string: "http://127.0.0.1:\(port)/health") else {
            return false
        }
        var request = URLRequest(url: target)
        request.timeoutInterval = 0.75
        let semaphore = DispatchSemaphore(value: 0)
        // A class, not a captured `var`: the completion runs on another thread
        // and a captured var there is an error in the Swift 6 language mode.
        final class Answer { var healthy = false }
        let answer = Answer()
        let task = URLSession.shared.dataTask(with: request) { _, response, _ in
            answer.healthy = (response as? HTTPURLResponse)?.statusCode == 200
            semaphore.signal()
        }
        task.resume()
        _ = semaphore.wait(timeout: .now() + 1.5)
        return answer.healthy
        #else
        return linuxHealth(port: port)
        #endif
    }

    #if os(Linux)
    /// A raw loopback GET instead of URLSession: the tray should not pull
    /// libcurl into the package just to read one status line.
    private static func linuxHealth(port: Int) -> Bool {
        let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        guard descriptor >= 0 else { return false }
        defer { _ = close(descriptor) }

        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        _ = setsockopt(
            descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
            socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(
            descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout,
            socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        _ = inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return false }

        let request = Array(
            "GET /health HTTP/1.0\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n".utf8)
        let sent = request.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return send(descriptor, base, request.count, Int32(MSG_NOSIGNAL))
        }
        guard sent == request.count else { return false }

        var buffer = [UInt8](repeating: 0, count: 256)
        let received = recv(descriptor, &buffer, buffer.count, 0)
        guard received > 0 else { return false }
        let head = String(decoding: buffer[0..<received], as: UTF8.self)
        return head.hasPrefix("HTTP/1.1 200") || head.hasPrefix("HTTP/1.0 200")
    }
    #endif
}
#endif
