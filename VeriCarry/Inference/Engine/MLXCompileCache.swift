import Foundation

#if canImport(Cmlx)
import Cmlx

/// MLX keeps every thread's traced-graph compile cache in a `thread_local`
/// (`mlx/compile.cpp: compile_cache_unsafe()`). `Memory.clearCache()` only
/// drains the Metal buffer cache; the traced graphs of every thread that ever
/// ran a compiled model function stay alive for the process lifetime. After an
/// idle unload the process kept 16k+ `ArrayDesc` nodes and the allocator pages
/// around them, which is one of the two reasons the footprint stayed at 330M+
/// instead of returning to the 70–120M baseline.
///
/// `mlx_detail_compile_cache()` returns a weak handle to the calling thread's
/// cache, and `mlx_detail_compile_clear_cache()` clears it under the cache's
/// own mutex — MLX explicitly supports erasing from a thread other than the
/// one that created the entries (`CompileCache`: "The cache may get its key
/// erased from a separate thread"). The engine captures the calling thread's
/// handle wherever MLX work runs and drops every captured cache on unload.
enum MLXCompileCache {
    private static let lock = NSLock()
    private static let captureKey = "VeriCarry.MLXCompileCache.captured"
    private static var handles: [UInt: mlx_compile_cache] = [:]

    /// Capture the calling thread's compile-cache handle. Cheap to call on
    /// every token: after the first call on a thread it is one
    /// thread-dictionary lookup.
    static func captureCurrentThread() {
        let dictionary = Thread.current.threadDictionary
        if dictionary[captureKey] != nil { return }
        var handle = mlx_compile_cache_new()
        guard mlx_detail_compile_cache(&handle) == 0, let ctx = handle.ctx else {
            _ = mlx_compile_cache_free(handle)
            return
        }
        dictionary[captureKey] = true
        lock.lock()
        handles[UInt(bitPattern: ctx)] = handle
        lock.unlock()
    }

    /// Drop every traced graph held by the compile caches captured so far.
    /// Only call while no generation is in flight — unload is quiescent by
    /// construction (`suspendIfIdle` / `stop` drain the operation gate first).
    /// Returns how many thread caches were cleared (for the trace line).
    @discardableResult
    static func clearAll() -> Int {
        lock.lock()
        let current = Array(handles.values)
        lock.unlock()
        guard !current.isEmpty else { return 0 }
        for handle in current {
            _ = mlx_detail_compile_clear_cache(handle)
        }
        return current.count
    }
}
#endif
