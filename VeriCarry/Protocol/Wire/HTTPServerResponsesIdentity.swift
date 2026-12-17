import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension HTTPServer {

    // MARK: - Responses Identity

    func resolveResponsesIdentity(
        from json: [String: Any],
        headers: [String: String],
        responseId: String
    ) -> ResponsesIdentity? {

        let explicitAgent =
            resolveExplicitAgentId(
                from: json,
                headers: headers
            )

        // 1. Explicit parent response chain.
        //
        // Responses parent linkage is explicit,
        // so inherit parent.sessionId here.
        if let previousId =
            normalizeIdentifier(
                json["previous_response_id"] as? String
            ) {

            guard
                let parent =
                    responsesStore.get(previousId)
            else {
                print(
                    "[VeriCarry Protocol] " +
                    "[RESPONSES] unknown previous_response_id=" +
                    "\(previousId)"
                )

                return nil
            }

            if let requestAgent = explicitAgent,
               let parentAgent = parent.agentId,
               requestAgent != parentAgent {

                print(
                    "[VeriCarry Protocol] " +
                    "[RESPONSES] agent mismatch " +
                    "previous=\(previousId) " +
                    "parent=\(parentAgent) " +
                    "request=\(requestAgent)"
                )

                return nil
            }

            if let explicitSession =
                resolveExplicitSession(
                    from: json,
                    headers: headers
                ) {

                let normalizedExplicit =
                    normalizedSessionTopology(
                        explicitSession
                    ).sessionId

                if normalizedExplicit != parent.sessionId {
                    print(
                        "[VeriCarry Protocol] " +
                        "[RESPONSES] session mismatch " +
                        "previous=\(previousId) " +
                        "parent=\(parent.sessionId) " +
                        "request=\(normalizedExplicit)"
                    )

                    return nil
                }
            }

            if let explicitBranch =
                resolveExplicitBranch(
                    from: json,
                    headers: headers
                ),
               explicitBranch != parent.logicalBranchId {

                print(
                    "[VeriCarry Protocol] " +
                    "[RESPONSES] branch mismatch " +
                    "previous=\(previousId) " +
                    "parent=\(parent.logicalBranchId) " +
                    "request=\(explicitBranch)"
                )

                return nil
            }

            return ResponsesIdentity(
                agentId:
                    parent.agentId ?? explicitAgent,
                sessionId:
                    parent.sessionId,
                logicalBranchId:
                    parent.logicalBranchId,
                source:
                    "previous_response_id",
                parentResponseId:
                    parent.responseId
            )
        }

        // 2. Explicit client session.
        //
        // No canonical merge; normalize only.
        if let explicitSession =
            resolveExplicitSession(
                from: json,
                headers: headers
            ) {

            let topology =
                normalizedSessionTopology(
                    explicitSession
                )

            return ResponsesIdentity(
                agentId: explicitAgent,
                sessionId: topology.sessionId,
                logicalBranchId:
                    resolveExplicitBranch(
                        from: json,
                        headers: headers
                    )
                    ?? topology.branchId
                    ?? "main",
                source:
                    topology.branchId == nil
                    ? "explicit_session"
                    : "explicit_session_topology",
                parentResponseId: nil
            )
        }

        // 3. Codex thread identity.
        if let threadId =
            resolveThreadId(
                from: json,
                headers: headers
            ) {

            return ResponsesIdentity(
                agentId: explicitAgent,
                sessionId:
                    "codex-thread:\(threadId)",
                logicalBranchId:
                    resolveExplicitBranch(
                        from: json,
                        headers: headers
                    )
                    ?? "main",
                source: "codex.thread_id",
                parentResponseId: nil
            )
        }

        // 4. No explicit session:
        //
        // Do not derive from user or messages.
        // This request uses an independent execution session.
        //
        // To continue the chain later, Responses must explicitly restore the parent via
        // previous_response_id.
        let requestSessionId =
            makeRequestScopedSessionId(
                requestNamespace: "responses"
            )

        return ResponsesIdentity(
            agentId: explicitAgent,
            sessionId: requestSessionId,
            logicalBranchId:
                resolveExplicitBranch(
                    from: json,
                    headers: headers
                )
                ?? "main",
            source:
                "generated_request_session",
            parentResponseId: nil
        )
    }

    func resolveThreadId(
        from json: [String: Any],
        headers: [String: String]
    ) -> String? {

        if let value =
            normalizeIdentifier(
                json["thread_id"] as? String
            ) {
            return value
        }

        if let value =
            normalizeIdentifier(
                json["threadId"] as? String
            ) {
            return value
        }

        if let metadata =
            json["client_metadata"] as? [String: Any],
           let value =
            normalizeIdentifier(
                metadata["thread_id"] as? String
            ) {
            return value
        }

        if let metadata =
            json["metadata"] as? [String: Any],
           let value =
            normalizeIdentifier(
                metadata["thread_id"] as? String
            ) {
            return value
        }

        if let raw =
            normalizedHeaderValue(
                headers["x-codex-turn-metadata"]
            ),
           let data =
            raw.data(using: .utf8),
           let object =
            try? JSONSerialization.jsonObject(
                with: data
            ) as? [String: Any],
           let value =
            normalizeIdentifier(
                object["thread_id"] as? String
            ) {
            return value
        }

        for key in [
            "thread-id",
            "x-codex-thread-id",
            "x-thread-id"
        ] {
            if let value =
                normalizeIdentifier(
                    headers[key]
                ) {
                return value
            }
        }

        return nil
    }

    func resolveExplicitSession(
        from json: [String: Any],
        headers: [String: String]
    ) -> String? {

        if let value =
            normalizeIdentifier(
                json["session_id"] as? String
            ) {
            return value
        }

        if let value =
            normalizeIdentifier(
                json["conversation_id"] as? String
            ) {
            return value
        }

        if let value =
            normalizedHeaderValue(
                headers["x-vericarry-session"]
            ) {
            return value
        }

        if let value =
            normalizedHeaderValue(
                headers["x-session-id"]
            ) {
            return value
        }

        if let value =
            normalizedHeaderValue(
                headers["session-id"]
            ) {
            return value
        }

        if let metadata =
            json["client_metadata"] as? [String: Any],
           let value =
            normalizeIdentifier(
                metadata["session_id"] as? String
            ) {
            return value
        }

        if let metadata =
            json["metadata"] as? [String: Any],
           let value =
            normalizeIdentifier(
                metadata["session_id"] as? String
            ) {
            return value
        }

        return nil
    }

    func resolveExplicitBranch(
        from json: [String: Any],
        headers: [String: String]
    ) -> String? {

        if let value =
            normalizeIdentifier(
                json["logical_branch_id"] as? String
            ) {
            return value
        }

        if let value =
            normalizeIdentifier(
                json["branch_id"] as? String
            ) {
            return value
        }

        if let value =
            normalizedHeaderValue(
                headers["x-logical-branch-id"]
            ) {
            return value
        }

        if let value =
            normalizedHeaderValue(
                headers["x-branch-id"]
            ) {
            return value
        }

        return nil
    }

    func normalizedSessionTopology(
        _ raw: String
    ) -> (
        sessionId: String,
        branchId: String?
    ) {

        let normalized =
            normalizeIdentifier(raw) ?? raw

        if normalized.contains("/") {
            let parts =
                normalized.split(
                    separator: "/",
                    maxSplits: 1,
                    omittingEmptySubsequences: true
                )

            if parts.count == 2,
               !parts[0].isEmpty,
               !parts[1].isEmpty {

                return (String(parts[0]), String(parts[1]))
            }
        }

        return (
            normalized,
            nil
        )
    }


}
