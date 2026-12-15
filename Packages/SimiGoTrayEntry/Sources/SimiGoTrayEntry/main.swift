#if os(Windows)
import WinSDK
// The tray owns a message loop, so `main` is spelled out instead of using
// `@main` on a struct: the loop must run on the thread that created the window.
exit(WindowsTray.run())
#else
import Foundation

// One shell, one page: macOS has the menu bar app, and the page is the part
// that is identical everywhere. A `simigo-tray` binary that printed nothing on
// those platforms would look like a broken build.
FileHandle.standardError.write(
    Data("""
    simigo-tray: the tray is the Windows shell. On macOS the menu bar app is the
    shell; on Linux the page is served at http://127.0.0.1:<port>/ui and the
    tray adapter is not implemented yet.

    """.utf8))
exit(0)
#endif
