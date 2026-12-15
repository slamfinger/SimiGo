#if os(Windows)
import WinSDK
import SimiGoTray
// The tray owns a message loop, so `main` is spelled out instead of using
// `@main` on a struct: the loop must run on the thread that created the window.
exit(WindowsTray.run())
#else
import Foundation

// One shell per platform: macOS has the menu bar app, Windows has this tray,
// and Linux runs `simigo-server` directly. A `simigo-tray` binary that printed
// nothing on those platforms would look like a broken build.
FileHandle.standardError.write(
    Data("""
    simigo-tray: the tray is the Windows shell. On macOS the menu bar app is the
    shell; on Linux run simigo-server and point agents at
    http://127.0.0.1:<port> — no tray adapter yet.

    """.utf8))
exit(0)
#endif
