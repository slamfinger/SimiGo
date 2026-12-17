import Foundation
import XCTest
@testable import VeriCarryTray
#if os(Windows)
import WinSDK
#endif

/// Login-time start is stored by the OS (Windows Run key / XDG autostart),
/// never in `config.json`. These tests pin the path rules, the Desktop Entry
/// escaping, and the round trip without touching the machine's real entry.
final class AutostartTests: XCTestCase {

    func testAbsoluteXDGConfigHomeWins() {
        let url = Autostart.linuxAutostartURL(
            environment: ["XDG_CONFIG_HOME": "/tmp/xdg", "HOME": "/home/ignored"])
        XCTAssertEqual(url.path, "/tmp/xdg/autostart/vericarry.desktop")
    }

    func testRelativeOrMissingXDGConfigHomeFallsBackToHome() {
        let relative = Autostart.linuxAutostartURL(
            environment: ["XDG_CONFIG_HOME": "relative/path", "HOME": "/home/veri"])
        XCTAssertEqual(relative.path, "/home/veri/.config/autostart/vericarry.desktop")

        let missing = Autostart.linuxAutostartURL(environment: ["HOME": "/home/veri"])
        XCTAssertEqual(missing.path, "/home/veri/.config/autostart/vericarry.desktop")
    }

    func testDesktopExecArgumentQuotesSpacesAndDoublesPercent() {
        XCTAssertEqual(
            Autostart.desktopExecArgument("/opt/My Apps/veri%carry"),
            #""/opt/My Apps/veri%%carry""#)
    }

    func testDesktopExecArgumentEscapesEveryReservedCharacter() {
        XCTAssertEqual(
            Autostart.desktopExecArgument(#"/a\b"c$d`e"#),
            #""/a\\b\"c\$d\`e""#)
    }

    func testDesktopEntryCarriesTheExecutableAndNoFieldCodes() {
        let entry = Autostart.desktopEntry(executable: "/opt/VeriCarry/vericarry-tray")
        XCTAssertTrue(entry.contains("Type=Application\n"))
        XCTAssertTrue(entry.contains("Name=VeriCarry\n"))
        XCTAssertTrue(entry.contains("Exec=\"/opt/VeriCarry/vericarry-tray\"\n"))
        XCTAssertTrue(entry.contains("Terminal=false\n"))
        XCTAssertTrue(entry.contains("X-GNOME-Autostart-enabled=true\n"))
    }

    #if !os(Windows)
    func testEnableDisableRoundTripWritesAndRemovesTheDesktopEntry() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-autostart-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let environment = ["XDG_CONFIG_HOME": root.path]
        let executable = "/opt/My Apps/vericarry-tray"

        XCTAssertFalse(Autostart.isEnabled(environment: environment))
        try Autostart.setEnabled(
            true, environment: environment, executable: executable)
        XCTAssertTrue(Autostart.isEnabled(environment: environment))

        let url = Autostart.linuxAutostartURL(environment: environment)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains(
            "Exec=\"/opt/My Apps/vericarry-tray\""))

        try Autostart.setEnabled(false, environment: environment)
        XCTAssertFalse(Autostart.isEnabled(environment: environment))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNoThrow(try Autostart.setEnabled(false, environment: environment))
    }

    func testEnablingWithoutAnExecutableFailsClosed() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-autostart-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let environment = ["XDG_CONFIG_HOME": root.path]

        XCTAssertThrowsError(
            try Autostart.setEnabled(true, environment: environment, executable: "")
        ) { error in
            XCTAssertEqual(error as? Autostart.Failure, .missingExecutable)
        }
        XCTAssertFalse(Autostart.isEnabled(environment: environment))
    }
    #endif

    #if os(Windows)
    func testWindowsRunValueRoundTripsTheQuotedExecutable() throws {
        let key = #"Software\VeriCarryTests\Run-"# + UUID().uuidString
        defer {
            try? Autostart.setEnabled(false, windowsKeyPath: key)
            deleteRegistryKey(key)
        }
        let executable = #"C:\Program Files\VeriCarry\vericarry-tray.exe"#

        XCTAssertFalse(Autostart.isEnabled(windowsKeyPath: key))
        try Autostart.setEnabled(
            true, executable: executable, windowsKeyPath: key)
        XCTAssertTrue(Autostart.isEnabled(windowsKeyPath: key))
        XCTAssertEqual(
            Autostart.windowsRegisteredValue(keyPath: key),
            "\"\(executable)\"")

        try Autostart.setEnabled(false, windowsKeyPath: key)
        XCTAssertFalse(Autostart.isEnabled(windowsKeyPath: key))
        XCTAssertNoThrow(try Autostart.setEnabled(false, windowsKeyPath: key))
    }

    private func deleteRegistryKey(_ path: String) {
        let units = Array(path.utf16) + [0]
        _ = units.withUnsafeBufferPointer {
            RegDeleteKeyW(HKEY_CURRENT_USER, $0.baseAddress)
        }
    }
    #endif
}
