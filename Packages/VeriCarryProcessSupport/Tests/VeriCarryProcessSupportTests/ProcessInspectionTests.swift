import Foundation
import XCTest
@testable import VeriCarryProcessSupport
import VeriCarryPlatformSockets

final class ProcessInspectionTests: XCTestCase {
    #if os(macOS) || os(Windows)
    func testListeningPortIsOwnedByThisProcess() async throws {
        let socket = try PlatformSockets.listen(port: 0)
        defer { PlatformSockets.close(socket) }
        let port = try XCTUnwrap(PlatformSockets.port(of: socket))

        let pids = await ProcessInspection.processIDsOnPort(Int(port))

        XCTAssertTrue(pids.contains(ProcessInfo.processInfo.processIdentifier))
    }
    #endif

    func testCurrentProcessIdentityMatchesAndForeignIdentityDoesNot() async {
        let command = await ProcessInspection.processCommandLine(ProcessInfo.processInfo.processIdentifier)

        XCTAssertFalse(command.isEmpty)
        XCTAssertTrue(ProcessInspection.isProcessMatch(command, executable: CommandLine.arguments[0]))
        XCTAssertFalse(ProcessInspection.isProcessMatch(
            command, executable: "/definitely/not/\(UUID().uuidString)"))
        #if os(Windows)
        XCTAssertTrue(ProcessInspection.isProcessMatch(
            command, executable: CommandLine.arguments[0].uppercased()))
        #endif
    }

    func testInvalidPortsHaveNoOwners() async {
        let zero = await ProcessInspection.processIDsOnPort(0)
        let tooLarge = await ProcessInspection.processIDsOnPort(65536)
        let invalidPID = await ProcessInspection.processCommandLine(0)
        XCTAssertTrue(zero.isEmpty)
        XCTAssertTrue(tooLarge.isEmpty)
        XCTAssertTrue(invalidPID.isEmpty)
    }
}
