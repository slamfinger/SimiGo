import Foundation
import XCTest

@testable import VeriCarryProcessSupport

final class ProcessRunnerTests: XCTestCase {
    private var separator: String {
        #if os(Windows)
        ";"
        #else
        ":"
        #endif
    }

    private var pathKey: String {
        #if os(Windows)
        "Path"
        #else
        "PATH"
        #endif
    }

    func testManagedBinPrecedesExistingPathWithoutDuplication() {
        let home: String
        #if os(Windows)
        home = #"C:\Users\tester"#
        #else
        home = "/home/tester"
        #endif
        let managedBin = "\(home)/.vericarry/bin"
        let existingPath = ["/usr/bin", "/bin"].joined(separator: separator)
        let result = ProcessRunner.env(
            environment: [pathKey: existingPath], homeDirectory: home)

        XCTAssertEqual(result[pathKey], [managedBin, existingPath].joined(separator: separator))
        XCTAssertEqual(result["HF_ENDPOINT"], ProcessRunner.defaultHFEndpoint)
        XCTAssertNil(result["HOME"])

        let repeated = ProcessRunner.env(environment: result, homeDirectory: home)
        XCTAssertEqual(repeated[pathKey], result[pathKey])
    }

    func testPrependsDirectoriesInOrderWithoutDuplication() {
        let existingPath = ["/usr/bin", "/bin"].joined(separator: separator)
        let result = ProcessRunner.prependingToPath(
            ["/engine/bin", "/opt/homebrew/bin", "/engine/bin", ""],
            environment: [pathKey: existingPath])

        XCTAssertEqual(
            result[pathKey],
            ["/engine/bin", "/opt/homebrew/bin", existingPath].joined(separator: separator))
        XCTAssertEqual(
            ProcessRunner.prependingToPath(["/engine/bin"], environment: result)[pathKey],
            result[pathKey])
    }

    #if os(Windows)
    func testWindowsPrependPreservesPathKeyAndDeduplicatesCaseInsensitively() {
        let result = ProcessRunner.prependingToPath(
            [#"c:\tools"#, #"E:\Engine"#],
            environment: ["Path": #"C:\Tools;D:\Bin"#])

        XCTAssertEqual(result["Path"], #"E:\Engine;C:\Tools;D:\Bin"#)
        XCTAssertNil(result["PATH"])
    }
    #endif

    func testExplicitEndpointAndOtherEnvironmentValuesArePreserved() {
        let result = ProcessRunner.env(
            environment: ["HF_ENDPOINT": "https://example.test", "KEEP": "value"],
            homeDirectory: "/home/tester")

        XCTAssertEqual(result["HF_ENDPOINT"], "https://example.test")
        XCTAssertEqual(result["KEEP"], "value")
    }

    func testEmptyEndpointUsesMirrorAndMissingPathDoesNotAddCurrentDirectory() {
        for pathValue in [nil, ""] as [String?] {
            var environment = ["HF_ENDPOINT": ""]
            if let pathValue { environment[pathKey] = pathValue }
            let result = ProcessRunner.env(environment: environment, homeDirectory: "/home/tester")

            XCTAssertEqual(result[pathKey], "/home/tester/.vericarry/bin")
            XCTAssertEqual(result["HF_ENDPOINT"], ProcessRunner.defaultHFEndpoint)
        }
    }
}
