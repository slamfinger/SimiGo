#if os(Windows)
import WinSDK

extension String {
    /// NUL-terminated UTF-16 for the duration of the call. Win32 copies every
    /// string it is given here (class name, window title, menu item, shell
    /// verb/URL), so a scoped buffer is enough and nothing leaks.
    func withWide<T>(_ body: (UnsafePointer<WCHAR>) throws -> T) rethrows -> T {
        var units = Array(self.utf16)
        units.append(0)
        return try units.withUnsafeBufferPointer { buffer in
            try body(buffer.baseAddress!)
        }
    }
}
#endif
