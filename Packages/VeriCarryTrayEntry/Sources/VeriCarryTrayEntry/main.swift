#if os(Windows)
import WinSDK
import VeriCarryTray
// The tray owns a message loop, so `main` is spelled out instead of using
// `@main` on a struct: the loop must run on the thread that created the window.
exit(WindowsTray.run())
#elseif os(Linux)
import Foundation
import VeriCarryTray
// The Linux tray serves a StatusNotifierItem on the session bus and loops on
// the connection, so `main` is spelled out here too.
exit(LinuxTray.run())
#else
import Foundation

// One shell per platform: macOS has the menu bar app, Windows has this tray,
// and Linux has the StatusNotifierItem tray. A `vericarry-tray` binary that
// printed nothing on macOS would look like a broken build.
FileHandle.standardError.write(
    Data("""
    vericarry-tray: on macOS the menu bar app is the shell. On Linux this binary is
    the tray; on a machine without a desktop run vericarry-server directly and
    point agents at http://127.0.0.1:<port>.

    """.utf8))
exit(0)
#endif
