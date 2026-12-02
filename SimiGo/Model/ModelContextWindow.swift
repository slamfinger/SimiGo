import Foundation
import SimiGoRuntimeContract

/// 模型上下文窗口的**已知事实**，不是我们设的门。
///
/// - 云端：owner 2026-12-03 声明为 1M（DeepSeek 这一档）。供应商若在
///   `/v1/models` 里报了 `context_window`（见 `CloudAPIRuntime.parseModels`），
///   以报的为准；这里只是没有更好来源时的声明值。
/// - 本地：没有声明就不写数。猜一个数，第二天就变成判据。
///
/// 用它算的是「digest 替换后离窗口还有多远」，以及报告里的占用比例；
/// 不拿它当压缩触发器的硬阈值——触发仍看 agent 自己的压缩边界。
enum ModelContextWindow {
    static let cloudDeclared = 1_000_000

    static func tokens(for modelID: String) -> Int? {
        ModelRouteID.isCloud(modelID) ? cloudDeclared : nil
    }
}
