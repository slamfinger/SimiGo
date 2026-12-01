import Foundation
import SimiGoBridge

setvbuf(stdout, nil, _IONBF, 0)

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("simigo-bridge: \(message)\n".utf8))
    exit(2)
}

var configPath = BridgeConfig.defaultPath()
var portOverride: UInt16?

var index = 1
while index < CommandLine.arguments.count {
    switch CommandLine.arguments[index] {
    case "--config":
        guard index + 1 < CommandLine.arguments.count else { fail("--config needs a path") }
        configPath = URL(fileURLWithPath: CommandLine.arguments[index + 1])
        index += 2
    case "--port":
        guard index + 1 < CommandLine.arguments.count,
              let value = UInt16(CommandLine.arguments[index + 1]) else {
            fail("--port needs a number")
        }
        portOverride = value
        index += 2
    case "--help", "-h":
        print("usage: simigo-bridge [--config PATH] [--port N]")
        exit(0)
    default:
        fail("unknown argument: \(CommandLine.arguments[index])")
    }
}

let config: BridgeConfig
do {
    config = try BridgeConfig.load(path: configPath)
} catch {
    fail("cannot read \(configPath.path): \(error)")
}
guard config.host == "127.0.0.1" || config.host == "localhost" else {
    fail("host must be loopback; got \(config.host)")
}
guard !config.authToken.isEmpty else {
    fail("auth_token is empty in \(configPath.path)")
}

let port = portOverride ?? UInt16(config.port)
let server = HTTPServer(bridge: Bridge(config: config), port: port)
do {
    try server.start()
} catch {
    fail("\(error)")
}

print("simigo-bridge listening on http://127.0.0.1:\(server.port)/mcp")
print("grants: \(config.grants.count) · codex tasks: \(config.enableCodexTasks) · profile: \(config.toolProfile)")
RunLoop.current.run()
