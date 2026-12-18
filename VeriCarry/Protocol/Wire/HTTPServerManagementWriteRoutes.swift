import Foundation
import LOCALBCore
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// HTTP write endpoints: client credentials, notes, chat rounds and root registration.
extension HTTPServer {
    func handleClientCredentialIssue(context: ConnectionContext) throws {
        guard context.isLoopbackPeer else {
            throw HTTPServerError.clientTransportNotTrusted
        }
        let credential = try Self.issueClientCredential(databaseURL: ManagedPaths.databaseURL)
        sendJSON([
            "client_id": credential.digest,
            "token_type": "Bearer",
            "token": credential.token,
            "warning": "Store this token securely; it is shown only once."
        ], status: 201, on: context.connection, context: context)
    }

    func handleClientCredRevocation(
        _ request: HTTPRequest, context: ConnectionContext
    ) throws {
        guard context.isLoopbackPeer else {
            throw HTTPServerError.clientTransportNotTrusted
        }
        let body = try decodeJSONObject(request.body)
        guard let clientID = body["client_id"] as? String,
              clientID.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
        else {
            throw HTTPServerError.badRequest("expected a 64-character client_id")
        }
        let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: false)
        defer { db.close() }
        let revoked = try db.revokeClientIdentity(clientID)
        sendJSON(["client_id": clientID, "revoked": revoked],
                 status: revoked ? 200 : 404,
                 on: context.connection, context: context)
    }

    /// POST /v1/vericarry/notes — append a project note.
    ///
    /// Write logic exists once: call MCP's vericarry_project_note implementation. The
    /// endpoint exists because product hooks must not depend on the MCP compatibility
    /// layer: MCP is an Agent entry point, not a channel between internal components.
    func handleVericarryNotesRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        guard !request.body.isEmpty,
            let arguments = try? JSONSerialization.jsonObject(with: request.body)
                as? [String: Any]
        else {
            sendJSON(
                ["error": "INVALID_BODY", "detail": "a JSON object is required"],
                status: 400, on: context.connection, context: context)
            return
        }
        do {
            let scope = context.clientIdentityID ?? ESISDatabase.ownerNamespace
            let result = try HTTPServer.runInformationTool(
                name: "vericarry_project_note",
                arguments: arguments,
                clientIdentityID: scope)
            sendJSON(result, status: 200, on: context.connection, context: context)
        } catch let error as InformationToolError {
            sendJSON(
                ["error": "NOTE_WRITE_FAILED", "detail": String(describing: error)],
                status: 400, on: context.connection, context: context)
        } catch {
            sendJSON(
                ["error": "NOTE_WRITE_FAILED", "detail": String(describing: error)],
                status: 500, on: context.connection, context: context)
        }
    }

    /// POST /v1/vericarry/chats/rounds — record one externally produced round.
    ///
    /// Same as notes: reuse vericarry_chat_round, no re-implemented settlement or
    /// validation. turn_index is server-assigned; callers cannot supply it.
    func handleVericarryChatRoundRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        try await handleVericarryToolBridgeRequest(
            request, context: context,
            tool: "vericarry_chat_round", errorCode: "ROUND_WRITE_FAILED")
    }

    /// PUT/POST /v1/vericarry/roots {"path": "/abs/work/dir"} — register (or
    /// refresh) a work root in the authoritative database. Absolute paths
    /// only; the directory must exist. Idempotent.
    func handleVericarryRootsPutRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        let body = request.body
        guard !body.isEmpty,
            let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            let rawPath = object["path"] as? String,
            !rawPath.isEmpty, rawPath.hasPrefix("/")
        else {
            sendJSON(
                ["error": "INVALID_REQUEST", "detail": "expected a JSON body like {\"path\": \"/absolute/dir\"}"],
                status: 400, on: context.connection, context: context)
            return
        }
        let standardized = (rawPath as NSString).standardizingPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized, isDirectory: &isDir),
            isDir.boolValue
        else {
            sendJSON(
                ["error": "WORK_ROOT_NOT_FOUND", "detail": standardized],
                status: 422, on: context.connection, context: context)
            return
        }
        do {
            let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
            try db.runMigrations()
            let rootID = "work-" + stableRootID(forPath: standardized)
            try db.upsertRoot(
                rootID: rootID, category: "work", displayName: standardized,
                locatorType: "path", status: "registered")
            let settle = try db.settleWorkRootContents(
                rootID: rootID, rootURL: URL(fileURLWithPath: standardized),
                carryText: false)
            sendJSON(
                [
                    "root_id": rootID, "path": standardized, "registered": true,
                    "content_settle": [
                        "scanned": settle.scanned, "reused": settle.reused,
                        "settled": settle.settled, "skipped": settle.skippedBinaryOrLarge,
                        "changed": settle.changed, "removed": settle.removed,
                        "invalidated_settlements": settle.invalidatedSettlements,
                        "objects_created": settle.objectsCreated,
                        "deduplicated": settle.deduplicated,
                    ],
                ],
                status: 200, on: context.connection, context: context)
        } catch {
            sendJSON(
                ["error": "DATABASE_ERROR", "detail": "\(error)"],
                status: 500, on: context.connection, context: context)
        }
    }
}
