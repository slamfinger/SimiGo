import Foundation
import VeriCarryRuntimeContract

/// One-off replay of turns that already have a digest but no semantics. New turns
/// are written at digest time by `TopicSemanticCoordinator`; this covers history
/// only, started by `--backfill-topic-semantics`. Delete when the gap reaches 0.
enum TopicSemanticsBackfill {
    static func runIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains("--backfill-topic-semantics")
        else { return }
        Task.detached(priority: .utility) { await replay() }
    }

    private static func replay() async {
        var skipped = Set<String>()
        while true {
            // The local engine loads on its own schedule; a turn asked for before
            // that only spends a failed call, so wait for the alias to resolve.
            guard ModelHubCatalog.resolveAlias(ModelRouteID.localAlias) != nil else {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                continue
            }
            guard let db = try? ESISDatabase(
                      url: ManagedPaths.databaseURL, createIfNeeded: false),
                  let gap = try? db.turnsNeedingTopicSemantics(limit: 64)
                      .first(where: { !skipped.contains("\($0.sessionID)#\($0.turnIndex)") })
            else {
                Service.log("[backfill] done")
                return
            }
            db.close()
            do {
                _ = try await TopicSemanticCoordinator.processNext(sessionID: gap.sessionID)
            } catch {
                // An unwritable turn is a defect to inspect, not a row to spin on:
                // skip it and keep the rest of history moving.
                skipped.insert("\(gap.sessionID)#\(gap.turnIndex)")
                Service.log("[backfill] skip \(gap.sessionID)#\(gap.turnIndex): \(error)")
            }
        }
    }
}
