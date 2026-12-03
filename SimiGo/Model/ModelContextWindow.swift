import Foundation
import SimiGoRuntimeContract

/// A **known fact** about the model context window, not a limit we impose.
///
/// - Cloud: 200K is the reference because the agent client warns that longer context
///   costs more and its default long-context tier is 200K. Against 1M, reported
///   occupancy stays near zero and misses where the agent actually compresses; the
///   same quantity must use the ruler the agent acts on. A provider-reported
///   `context_window` in `/v1/models` (see `CloudAPIRuntime.parseModels`) wins;
///   this is only the declared value when no better source exists.
/// - Local: no declaration means no number; a guess becomes a criterion.
///
/// It measures remaining window after digest replacement and report occupancy;
/// it is not a hard compression trigger—the agent's compression boundary decides.
enum ModelContextWindow {
    static let cloudDeclared = 200_000

    static func tokens(for modelID: String) -> Int? {
        ModelRouteID.isCloud(modelID) ? cloudDeclared : nil
    }
}
