import Foundation
import SimiGoRuntimeContract

/// 模型上下文窗口的**已知事实**，不是我们设的门。
///
/// - 云端：owner 2026-12-03 改按 200K 算。依据是 agent 客户端给用户的提示：
///   上下文越长 token 越贵，它的默认长上下文档位就设在 200K。SimiGo 若按 1M
///   算比例，读出来的占用永远接近 0，和 agent 真正会压缩的位置对不上——两把
///   尺子量同一件事，必须以会动手的那一把为准。供应商若在 `/v1/models` 里报了
///   `context_window`（见 `CloudAPIRuntime.parseModels`），以报的为准；这里只是
///   没有更好来源时的声明值。
/// - 本地：没有声明就不写数。猜一个数，第二天就变成判据。
///
/// 用它算的是「digest 替换后离窗口还有多远」，以及报告里的占用比例；
/// 不拿它当压缩触发器的硬阈值——触发仍看 agent 自己的压缩边界。
enum ModelContextWindow {
    static let cloudDeclared = 200_000

    /// Context windows the provider actually reported in `/v1/models`.
    /// Recorded as fact only — no inference, no defaulting; a miss falls back
    /// to the declared value above.
    private static let reportedLock = NSLock()
    private static var reported: [String: Int] = [:]

    static func record(modelID: String, contextWindow: Int?) {
        guard let contextWindow, contextWindow > 0 else { return }
        reportedLock.lock()
        defer { reportedLock.unlock() }
        // Keep the smallest window seen for an id. The lookup is keyed by model
        // id only (that is how routing works), so two profiles reporting the
        // same id would otherwise overwrite each other, and the last writer
        // could turn the reading optimistic. A smaller denominator can only
        // overstate occupancy, never hide it.
        let key = ModelRouteID.normalize(modelID)
        if let existing = reported[key], existing <= contextWindow { return }
        reported[key] = contextWindow
    }

    static func tokens(for modelID: String) -> Int? {
        let normalized = ModelRouteID.normalize(modelID)
        reportedLock.lock()
        let reportedWindow = reported[normalized]
        reportedLock.unlock()
        if let reportedWindow { return reportedWindow }
        return ModelRouteID.isCloud(normalized) ? cloudDeclared : nil
    }
}
