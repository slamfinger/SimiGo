import Foundation
import LOCALBCore
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// Branch fork/delete/list endpoints.
extension HTTPServer {
    func handleBranchForkRoute(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        let json =
            try decodeJSONObject(
                request.body
            )

        guard
            let sessionId =
                normalizeIdentifier(
                    json["session_id"] as? String
                ),
            let sourceBranch =
                normalizeIdentifier(
                    json["fork_from_branch"] as? String
                ),
            let targetBranch =
                normalizeIdentifier(
                    json["branch_id"] as? String
                )
        else {
            sendError(
                "branches/fork requires session_id, fork_from_branch, branch_id",
                status: 400,
                on: context.connection,
                context: context
            )
            return
        }

        let metadata =
            try await forkBranchHandler(
                resolveExplicitAgentId(
                    from: json,
                    headers: request.headers
                ),
                sessionId,
                sourceBranch,
                targetBranch
            )

        sendJSON(
            [
                "ok": true,
                "session_id": sessionId,
                "fork_from_branch": sourceBranch,
                "branch_id": targetBranch,
                "history_messages": metadata.history.count,
            ],
            status: 200,
            on: context.connection,
            context: context
        )
    }

    func handleBranchDeleteRoute(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        let json =
            try decodeJSONObject(
                request.body
            )

        guard
            let sessionId =
                normalizeIdentifier(
                    json["session_id"] as? String
                ),
            let branchId =
                normalizeIdentifier(
                    json["branch_id"] as? String
                )
        else {
            sendError(
                "branches/delete requires session_id, branch_id",
                status: 400,
                on: context.connection,
                context: context
            )
            return
        }
        // S3-A: optional staleness guard — a client holding a stale view
        // of the branch gets an explicit 409 instead of a silent delete.
        let expectedGeneration = (json["expected_generation"] as? NSNumber)?.uint64Value

        let outcome: BranchDeletionOutcome
        do {
            outcome = try await deleteBranchHandler(
                resolveExplicitAgentId(
                    from: json,
                    headers: request.headers
                ),
                sessionId,
                branchId,
                expectedGeneration
            )
        } catch let error as BranchLifecycleError {
            // Unknown / cross-session / generation-mismatch deletions fail
            // OBSERVABLY — a typed error with its own status, never an
            // `ok:true` body.
            switch error {
            case .branchUnknown(let unknownSession, let unknownBranch):
                sendError(
                    "branch_unknown: no live session for "
                        + "\(unknownSession)/\(unknownBranch)",
                    status: 404,
                    on: context.connection,
                    context: context
                )
            case .branchGenerationMismatch(let expected, let actual):
                sendError(
                    "branch_generation_mismatch: expected \(expected), "
                        + "actual \(actual)",
                    status: 409,
                    on: context.connection,
                    context: context
                )
            }
            return
        }

        // The outcome carries the post-deletion listing (A.3): the
        // caller verifies the target is gone without a second read.
        // generation is reported only when the runtime tracks one
        // (reserved for the llama.cpp ES integration).
        var body: [String: Any] = [
            "ok": true,
            "session_id": sessionId,
            "deleted_branch": outcome.deletedBranch,
            "remaining_live": outcome.remainingLiveBranches,
        ]
        if let generation = outcome.generation {
            body["generation"] = generation
        }
        sendJSON(
            body,
            status: 200,
            on: context.connection,
            context: context
        )
    }

    func handleBranchListRoute(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        let json =
            try decodeJSONObject(
                request.body
            )

        guard
            let sessionId =
                normalizeIdentifier(
                    json["session_id"] as? String
                )
        else {
            sendError(
                "branches/list requires session_id",
                status: 400,
                on: context.connection,
                context: context
            )
            return
        }

        let branches = listBranchesHandler(
            resolveExplicitAgentId(
                from: json,
                headers: request.headers
            ),
            sessionId
        )

        sendJSON(
            [
                "ok": true,
                "session_id": sessionId,
                "live_branches": branches,
            ],
            status: 200,
            on: context.connection,
            context: context
        )
    }
}
