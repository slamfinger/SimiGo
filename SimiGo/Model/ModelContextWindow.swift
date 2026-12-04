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
