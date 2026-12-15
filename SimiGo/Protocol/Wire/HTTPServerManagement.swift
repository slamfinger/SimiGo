import Foundation
import LOCALBCore
import SimiGoRuntimeContract
#if SIMIGO_CORE_PACKAGE
import SimiGoInferenceHost
#endif

/// SimiGo local management endpoints (database interface), moved verbatim
/// from HTTPServer.swift to keep the transport file navigable. Pure file
/// move; no logic changes.
extension HTTPServer {
    // MARK: - SimiGo local management endpoints (database interface)

    private func handleClientCredentialIssue(context: ConnectionContext) throws {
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

    private func handleClientCredRevocation(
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

    /// GET/POST /v1/simigo/search?q=... — demand-driven retrieval:
    /// Settled results are reused directly (reused=true); only a changed input
    /// recomputes and lands a new settlement.
    private func handleSimigoSearchRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        do {
            let arguments = try Self.informationSearchArguments(
                body: request.body, requestTarget: request.requestTarget)
            let result = try Self.runInformationSearch(
                arguments: arguments, databaseURL: ManagedPaths.databaseURL,
                clientIdentityID: context.clientIdentityID ?? ESISDatabase.ownerNamespace)
            sendJSON(result, status: 200, on: context.connection, context: context)
        } catch let error as InformationToolError {
            if case .invalidArguments = error {
                sendJSON(
                    ["error": "INVALID_REQUEST", "detail": String(describing: error)],
                    status: 400, on: context.connection, context: context)
            } else {
                sendJSON(
                    ["error": "SEARCH_FAILED", "detail": String(describing: error)],
                    status: 500, on: context.connection, context: context)
            }
        } catch {
            sendJSON(
                ["error": "SEARCH_FAILED", "detail": "\(error)"],
                status: 500, on: context.connection, context: context)
        }
    }
    struct SimigoDatabaseStatus: Equatable {
        let exists: Bool
        let available: Bool
        let schemaVersion: Int?
        let roots: [String]
        let error: String?
    }

    /// Keep filesystem existence separate from SQLite readability. A corrupt or
    /// partially migrated database is present but unavailable, never "missing".
    static func simigoDatabaseStatus(at url: URL) -> SimigoDatabaseStatus {
        let exists = FileManager.default.fileExists(atPath: url.path)
        guard exists else {
            return SimigoDatabaseStatus(
                exists: false, available: false, schemaVersion: nil,
                roots: [], error: nil)
        }

        var schemaVersion: Int?
        do {
            let database = try ESISDatabase(url: url, createIfNeeded: false, readOnly: true)
            schemaVersion = try database.schemaVersion()
            let roots = try database.listRoots().map(\.rootID)
            return SimigoDatabaseStatus(
                exists: true, available: true, schemaVersion: schemaVersion,
                roots: roots, error: nil)
        } catch {
            return SimigoDatabaseStatus(
                exists: true, available: false, schemaVersion: schemaVersion,
                roots: [], error: String(describing: error))
        }
    }

    /// Read registered roots without converting SQLite failures into an empty
    /// successful registry. The caller owns the HTTP error mapping.
    static func simigoRegisteredRoots(at url: URL) throws -> [ESISDatabase.RootRow] {
        let database = try ESISDatabase(url: url, createIfNeeded: false, readOnly: true)
        return try database.listRoots()
    }

    /// GET /v1/simigo/brief — direct non-MCP Brief access for Agents.
    /// The default response is a bounded section index; section/query fetches
    /// return exact stored text and its note identity.
    private func handleSimigoBriefRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        do {
            guard let components = URLComponents(
                string: "http://simigo.local" + request.requestTarget) else {
                throw InformationToolError.invalidArguments("invalid request target")
            }
            let items = components.queryItems ?? []
            func single(_ name: String) throws -> String? {
                let matches = items.filter { $0.name == name }
                guard matches.count <= 1 else {
                    throw InformationToolError.invalidArguments("\(name) may appear only once")
                }
                guard let item = matches.first else { return nil }
                guard let value = item.value, !value.isEmpty else {
                    throw InformationToolError.invalidArguments("\(name) must have a value")
                }
                return value
            }
            let kind = try single("kind") ?? "brief"
            guard Self.readableProjectKinds.contains(kind) else {
                throw InformationToolError.invalidArguments(
                    "kind must be one of "
                        + Self.readableProjectKinds.sorted().joined(separator: ", "))
            }
            let section = try single("section")
            let query = try single("query")
            guard section == nil || query == nil else {
                throw InformationToolError.invalidArguments("pass either section or query, not both")
            }
            guard section == nil && query == nil || kind == "brief" else {
                throw InformationToolError.invalidArguments("section/query apply only to kind=brief")
            }
            let wantsFull = (try single("full"))
                .map { $0 == "1" || $0.lowercased() == "true" } ?? false
            let scope = context.clientIdentityID ?? ESISDatabase.ownerNamespace

            // Read logic lives in one place: reuse MCP's simigo_project_brief
            // implementation instead of duplicating pagination, scope and newer-notes
            // decisions; the endpoint only trims output to an Agent-readable shape.
            var arguments: [String: Any] = ["kind": kind]
            if let section { arguments["section"] = section }
            if let query { arguments["query"] = query }
            let read = try HTTPServer.runInformationTool(
                name: "simigo_project_brief",
                arguments: arguments,
                clientIdentityID: scope)
            let claim = (read["claim"] as? String) ?? ""
            guard let noteID = read["note_id"] as? String, !noteID.isEmpty else {
                sendJSON([
                    "error": "BRIEF_NOT_FOUND",
                    "scope": scope,
                    "kind": kind,
                ], status: 404, on: context.connection, context: context)
                return
            }

            var response: [String: Any] = [
                "kind": kind,
                "scope": read["scope"] ?? scope,
                "note_id": noteID,
                "recorded_at": read["recorded_at"] ?? "",
                "recorded_at_iso": read["recorded_at_iso"] ?? "",
                "brief_chars": read["brief_chars"] ?? claim.count,
                "history": read["history"] ?? 0,
                "supersedes": read["supersedes"] ?? "",
            ]
            for key in ["newer_notes", "stale", "newer_counts", "addendum"] {
                if let value = read[key] { response[key] = value }
            }
            let exactRead = section != nil || query != nil
            if exactRead {
                response["read_mode"] = "exact_sections"
                response["sections"] = read["sections"] ?? []
                response["section_chars"] = read["section_chars"] ?? 0
            } else {
                // Index by default: a hook or Agent must not pay a full 200k-character
                // prefix for one judgment. claim is included only for text short enough
                // to read whole, when full=1 is explicit, or for small non-brief kinds.
                let includeClaim = wantsFull || kind != "brief" || claim.count <= 8000
                response["read_mode"] = includeClaim ? "full" : "section_index"
                if includeClaim { response["claim"] = claim }
                var sections: [[String: Any]] = []
                var indexChars = 0
                var indexTruncated = false
                for item in Self.parseBriefSections(claim) {
                    let body = String(claim[item.textRange])
                    let cost = item.label.count + item.title.count + item.firstLine.count
                    if !includeClaim, sections.count >= 200 || indexChars + cost > 22_000 {
                        indexTruncated = true
                        break
                    }
                    sections.append([
                        "ordinal": item.ordinal,
                        "label": item.label,
                        "title": item.title,
                        "chars": body.count,
                        "first_line": item.firstLine,
                    ])
                    indexChars += cost
                }
                response["sections"] = sections
                response["index_truncated"] = !includeClaim && indexTruncated
            }
            response["fetch_hint"] = "GET /v1/simigo/brief?section=<section-number>"
            sendJSON(response, status: 200, on: context.connection, context: context)
        } catch let error as InformationToolError {
            sendJSON([
                "error": "INVALID_REQUEST",
                "detail": String(describing: error),
            ], status: 400, on: context.connection, context: context)
        } catch {
            sendJSON([
                "error": "BRIEF_READ_FAILED",
                "detail": String(describing: error),
            ], status: 500, on: context.connection, context: context)
        }
    }

    /// GET /v1/simigo/notes?note_id=<prefix>|kind=<kind>
    ///
    /// A judgment's full text is its content, supersedes included: a reader must see
    /// which generation it is, not an isolated fact, or a superseded conclusion reads
    /// as current. The native replacement for a direct sqlite read: local
    /// clients read through this route instead of opening the database file.
    private func handleSimigoNotesReadRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        let prefix = (simigoQueryItem(request, "note_id") ?? "").uppercased()
        let kind = simigoQueryItem(request, "kind") ?? ""
        guard !prefix.isEmpty || !kind.isEmpty else {
            sendJSON(
                ["error": "INVALID_REQUEST",
                 "detail": "expected note_id=<prefix> or kind=<kind>"],
                status: 400, on: context.connection, context: context)
            return
        }
        guard let db = try? ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: false, readOnly: true)
        else {
            sendJSON(["error": "DATABASE_UNAVAILABLE"],
                     status: 503, on: context.connection, context: context)
            return
        }
        do {
            var notes: [[String: Any]] = []
            if !prefix.isEmpty {
                for note in try db.projectNotesMatching(prefix: prefix, limit: 5) {
                    notes.append(Self.projectNoteBody(note))
                }
            } else {
                let scoped = ESISDatabase.scopedKind(
                    kind, scope: context.clientIdentityID ?? ESISDatabase.ownerNamespace)
                if let note = try db.currentProjectNote(kind: scoped) {
                    notes.append(Self.projectNoteBody(note))
                }
            }
            guard !notes.isEmpty else {
                sendJSON(["error": "NOTE_NOT_FOUND",
                          "detail": prefix.isEmpty ? kind : prefix],
                         status: 404, on: context.connection, context: context)
                return
            }
            sendJSON(["notes": notes], status: 200,
                     on: context.connection, context: context)
        } catch {
            sendJSON(["error": "NOTE_READ_FAILED", "detail": String(describing: error)],
                     status: 500, on: context.connection, context: context)
        }
    }

    static func projectNoteBody(_ note: ESISDatabase.ProjectNote) -> [String: Any] {
        [
            "note_id": note.noteID,
            "kind": note.kind,
            "claim": note.claim,
            "supersedes": note.supersedes ?? "",
            "object_id": note.objectID,
            "recorded_at": note.recordedAt,
        ]
    }

    /// POST /v1/simigo/notes — append a project note.
    ///
    /// Write logic exists once: call MCP's simigo_project_note implementation. The
    /// endpoint exists because product hooks must not depend on the MCP compatibility
    /// layer: MCP is an Agent entry point, not a channel between internal components.
    private func handleSimigoNotesRequest(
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
                name: "simigo_project_note",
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

    /// POST /v1/simigo/chats/rounds — record one externally produced round.
    ///
    /// Same as notes: reuse simigo_chat_round, no re-implemented settlement or
    /// validation. turn_index is server-assigned; callers cannot supply it.
    private func handleSimigoChatRoundRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        try await handleSimigoToolBridgeRequest(
            request, context: context,
            tool: "simigo_chat_round", errorCode: "ROUND_WRITE_FAILED")
    }

    /// The HTTP door onto one MCP tool. A client that speaks plain HTTP — no MCP
    /// configuration, no tool registry — asks and reports through the same
    /// implementation the tool path uses, so the two cannot drift.
    private func handleSimigoToolBridgeRequest(
        _ request: HTTPRequest, context: ConnectionContext,
        tool: String, errorCode: String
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
                name: tool, arguments: arguments, clientIdentityID: scope)
            sendJSON(result, status: 200, on: context.connection, context: context)
        } catch let error as InformationToolError {
            sendJSON(
                ["error": errorCode, "detail": String(describing: error)],
                status: 400, on: context.connection, context: context)
        } catch {
            sendJSON(
                ["error": errorCode, "detail": String(describing: error)],
                status: 500, on: context.connection, context: context)
        }
    }

    /// GET /v1/simigo/env — generation-environment status: managed root,
    /// llama-server, hf, database, registered roots, LOCALB resolution.
    /// Read-only; every field is derived from the managed root at call time.
    private func handleSimigoEnvRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        let fm = FileManager.default
        let root = ManagedPaths.managedRoot()
        let llama = findTool("llama-server")
            ?? (fm.isExecutableFile(atPath: ManagedPaths.bin.appendingPathComponent("llama-server").path)
                ? ManagedPaths.bin.appendingPathComponent("llama-server").path : nil)
        let hf = findTool("hf")
            ?? (fm.isExecutableFile(atPath: ManagedPaths.bin.appendingPathComponent("hf").path)
                ? ManagedPaths.bin.appendingPathComponent("hf").path : nil)
        let databaseStatus = Self.simigoDatabaseStatus(at: ManagedPaths.databaseURL)
        var db: [String: Any] = [
            "path": ManagedPaths.databaseURL.path,
            "exists": databaseStatus.exists,
            "available": databaseStatus.available,
            "roots": databaseStatus.roots,
        ]
        if let version = databaseStatus.schemaVersion {
            db["schema_version"] = version
        }
        if let error = databaseStatus.error {
            db["error"] = error
        }
        let localb: String
        switch try? LOCALBHostRuntime.resolveOperational(
            hostDirectory: LOCALBHostRuntime.defaultHostDirectory()
        ) {
        case .operational: localb = "operational"
        case .notInitialized: localb = "not_initialized"
        default: localb = "unresolvable"
        }
        sendJSON(
            [
                "managed_root": root.path,
                "llama_server": llama ?? NSNull(),
                "hf": hf ?? NSNull(),
                "database": db,
                "localb": localb,
                // Latest row of the engine identity ledger. It rides the existing route
                // and permission bit (`.informationRead`): the ledger stays read-only.
                "engine_ledger": EngineIdentityLedger.latestRow() ?? NSNull(),
            ],
            status: 200,
            on: context.connection,
            context: context
        )
    }

    /// GET /v1/simigo/roots — list registered external roots.
    private func handleSimigoRootsRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        do {
            let rows = try Self.simigoRegisteredRoots(at: ManagedPaths.databaseURL)
            sendJSON(
                ["roots": rows.map { [
                    "root_id": $0.rootID,
                    "category": $0.category,
                    "display_name": $0.displayName,
                    "locator_type": $0.locatorType,
                    "status": $0.status,
                ] }],
                status: 200,
                on: context.connection,
                context: context
            )
        } catch {
            sendJSON(
                ["error": "DATABASE_READ_FAILED", "detail": String(describing: error)],
                status: 503,
                on: context.connection,
                context: context
            )
        }
    }

    /// GET /v1/simigo/is/status[?deep=1] — physical Information-Space carrier
    /// health: object store size, append-only index/dependency history, rows not
    /// yet addressed to an object, dangling references, and (with `deep=1`)
    /// per-object hash verification. Read-only and fail-closed: a database that
    /// cannot be read returns 503 instead of a healthy-looking empty report.
    /// One embedded asset, with the headers that keep a browser from
    /// second-guessing the bytes. `HEAD` answers the same head and no body.
    private func sendWebUIAsset(
        _ request: HTTPRequest, context: ConnectionContext
    ) {
        guard let asset = WebUIAssets.asset(forPath: request.path) else {
            sendJSON(
                ["error": "UI_ASSET_NOT_FOUND", "detail": request.path],
                status: 404, on: context.connection, context: context)
            return
        }
        let body = Data(asset.body.utf8)
        _ = sendResponse(
            status: 200,
            headers: corsHeaders(extra: [
                "Content-Type": asset.contentType,
                "Content-Length": "\(body.count)",
                "Cache-Control": "no-store",
                "Content-Security-Policy": WebUIAssets.contentSecurityPolicy,
                "X-Content-Type-Options": "nosniff",
                "Referrer-Policy": "no-referrer",
            ]),
            body: request.method == "HEAD" ? Data() : body,
            on: context.connection,
            context: context,
            close: true)
    }

    private func handleCarrierStatusRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        do {
            let arguments = try Self.informationStatusArguments(
                requestTarget: request.requestTarget)
            let result = try Self.runInformationStatus(
                arguments: arguments, databaseURL: ManagedPaths.databaseURL)
            sendJSON(result, status: 200, on: context.connection, context: context)
        } catch let error as InformationToolError {
            if case .invalidArguments = error {
                sendJSON(
                    ["error": "INVALID_REQUEST", "detail": String(describing: error)],
                    status: 400, on: context.connection, context: context)
            } else {
                sendJSON(
                    ["error": "CARRIER_UNREADABLE", "detail": String(describing: error)],
                    status: 503, on: context.connection, context: context)
            }
        } catch {
            sendJSON(
                ["error": "CARRIER_UNREADABLE", "detail": String(describing: error)],
                status: 503, on: context.connection, context: context)
        }
    }
    /// SQLite execution faults are 500, an unusable store 503, content-verification failures 409.
    private func simigoReadFailure(
        _ error: Error, contentCode: String, readCode: String
    ) -> (status: Int, body: [String: Any]) {
        if let dbError = error as? ESISDatabase.DatabaseError {
            switch dbError {
            case .executionFailure:
                return (500, ["error": readCode, "detail": "\(error)"])
            case .cannotOpen, .notADatabase:
                return (503, ["error": "DATABASE_UNAVAILABLE", "detail": "\(error)"])
            default:
                return (409, ["error": contentCode, "detail": "\(error)"])
            }
        }
        return (500, ["error": readCode, "detail": "\(error)"])
    }

    private func simigoQueryItem(_ request: HTTPRequest, _ name: String) -> String? {
        guard let url = URL(string: "http://x" + request.requestTarget),
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems
        else { return nil }
        return items.first(where: { $0.name == name })?.value
    }

    private func simigoOptionalJSON(_ value: String?) -> Any {
        value ?? NSNull()
    }

    /// Text when the bytes are UTF-8, base64 otherwise — never lossy.
    private func simigoPayloadFields(_ data: Data) -> [String: Any] {
        let size = data.count
        if let text = String(data: data, encoding: .utf8) {
            return ["encoding": "utf8", "payload": text, "payload_size": size]
        }
        return [
            "encoding": "base64", "payload": data.base64EncodedString(),
            "payload_size": size,
        ]
    }

    private func simigoDependencyJSON(
        _ entry: ESISDatabase.DependencyEntry
    ) -> [String: Any] {
        [
            "dependency_id": entry.dependencyID,
            "content_address": entry.contentAddress,
            "revision": entry.revision,
            "reason": entry.reason,
            "recorded_at": entry.recordedAt,
            "append_order": entry.appendOrder,
        ]
    }

    /// GET /v1/simigo/is/settlement?id=... — read a settled result back with its
    /// verified payload, producer bindings, validity, and dependency revisions.
    private func handleSimigoSettlementRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        guard let id = simigoQueryItem(request, "id"), !id.isEmpty else {
            sendJSON(
                ["error": "INVALID_REQUEST", "detail": "expected id=<settlement_id>"],
                status: 400, on: context.connection, context: context)
            return
        }
        guard let db = try? ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: false, readOnly: true)
        else {
            sendJSON(
                ["error": "DATABASE_UNAVAILABLE"],
                status: 503, on: context.connection, context: context)
            return
        }
        do {
            guard let receipt = try db.settlementReceipt(id) else {
                sendJSON(
                    ["error": "SETTLEMENT_NOT_FOUND", "detail": id],
                    status: 404, on: context.connection, context: context)
                return
            }
            let requestedClientID = context.clientIdentityID ?? ESISDatabase.ownerNamespace
            let storedClientID = try db.settlementClientIdentityID(id)
            guard Self.settlementIsVisible(
                to: requestedClientID, storedClientIdentityID: storedClientID,
                settlementExists: try db.settlementRecordExists(id))
            else {
                sendJSON(["error": "SETTLEMENT_NOT_FOUND", "detail": id],
                         status: 404, on: context.connection, context: context)
                return
            }
            var body: [String: Any] = [
                "settlement_id": receipt.settlementID,
                "state_id": simigoOptionalJSON(receipt.stateID),
                "payload_object_id": simigoOptionalJSON(receipt.payloadObjectID),
                "payload_sha256": receipt.payloadSHA256,
                "schema_version": simigoOptionalJSON(receipt.schemaVersion),
                "contract_version": simigoOptionalJSON(receipt.contractVersion),
                "settled_at": simigoOptionalJSON(receipt.settledAt),
                "validation_status": simigoOptionalJSON(receipt.validationStatus),
                "validity": receipt.validity,
                "invalidated_at": simigoOptionalJSON(receipt.invalidatedAt),
                "bindings": receipt.bindings,
                "dependencies": receipt.dependencies.map(simigoDependencyJSON),
                "risk_notices": receipt.riskNotices.map { notice -> [String: Any] in
                    [
                        "code": notice.code,
                        "settlement_id": notice.settlementID,
                        "detail": notice.detail,
                    ]
                },
            ]
            body.merge(simigoPayloadFields(receipt.payload)) { _, new in new }
            sendJSON(body, status: 200, on: context.connection, context: context)
        } catch {
            let failure = simigoReadFailure(
                error, contentCode: "SETTLEMENT_PAYLOAD_UNVERIFIED",
                readCode: "SETTLEMENT_READ_FAILED")
            sendJSON(
                failure.body, status: failure.status,
                on: context.connection, context: context)
        }
    }

    /// GET /v1/simigo/is/dependency?id=... — current revision plus full history.
    private func handleSimigoDependencyRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        guard let id = simigoQueryItem(request, "id"), !id.isEmpty else {
            sendJSON(
                ["error": "INVALID_REQUEST", "detail": "expected id=<dependency_id>"],
                status: 400, on: context.connection, context: context)
            return
        }
        guard let db = try? ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: false, readOnly: true)
        else {
            sendJSON(
                ["error": "DATABASE_UNAVAILABLE"],
                status: 503, on: context.connection, context: context)
            return
        }
        do {
            let history = try db.dependencyHistory(id)
            guard let current = history.last else {
                sendJSON(
                    ["error": "DEPENDENCY_NOT_FOUND", "detail": id],
                    status: 404, on: context.connection, context: context)
                return
            }
            sendJSON(
                [
                    "dependency_id": id,
                    "current": simigoDependencyJSON(current),
                    "history": history.map(simigoDependencyJSON),
                ],
                status: 200, on: context.connection, context: context)
        } catch {
            sendJSON(
                ["error": "DEPENDENCY_READ_FAILED", "detail": "\(error)"],
                status: 500, on: context.connection, context: context)
        }
    }

    /// GET /v1/simigo/is/file?root_id=...&path=... — settled file content,
    /// read back through its content address.
    private func handleSimigoFileRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        guard let rootID = simigoQueryItem(request, "root_id"), !rootID.isEmpty,
            let path = simigoQueryItem(request, "path"), !path.isEmpty
        else {
            sendJSON(
                ["error": "INVALID_REQUEST", "detail": "expected root_id=<id>&path=<relative>"],
                status: 400, on: context.connection, context: context)
            return
        }
        guard let db = try? ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: false, readOnly: true)
        else {
            sendJSON(
                ["error": "DATABASE_UNAVAILABLE"],
                status: 503, on: context.connection, context: context)
            return
        }
        do {
            guard let content = try db.carriedFileContent(
                rootID: rootID, relativePath: path)
            else {
                sendJSON(
                    ["error": "FILE_NOT_SETTLED", "detail": "\(rootID)/\(path)"],
                    status: 404, on: context.connection, context: context)
                return
            }
            var body: [String: Any] = [
                "root_id": content.rootID,
                "path": content.relativePath,
                "content_sha256": content.contentSHA256,
                "object_id": simigoOptionalJSON(content.objectID),
                "settled_at": content.settledAt,
                "status": simigoOptionalJSON(content.status),
            ]
            body.merge(simigoPayloadFields(content.content)) { _, new in new }
            sendJSON(body, status: 200, on: context.connection, context: context)
        } catch {
            let failure = simigoReadFailure(
                error, contentCode: "FILE_CONTENT_UNVERIFIED",
                readCode: "FILE_READ_FAILED")
            sendJSON(
                failure.body, status: failure.status,
                on: context.connection, context: context)
        }
    }

    /// GET /v1/simigo/is/object?id=... — verify and return one stored object.
    /// The contract hands an Agent `?id=<item_id>`, and a search item's id for an
    /// object is `object:<sha256>`. The object table is keyed by the bare digest, so
    /// this door accepts both spellings: the item id an Agent already holds, and the
    /// digest an operator reads off a log. Only the `object:` prefix is stripped —
    /// a `turn:` / `note:` item has no object of its own and still refuses.
    static func objectIDArgument(_ raw: String) -> String {
        let prefix = "object:"
        return raw.hasPrefix(prefix) ? String(raw.dropFirst(prefix.count)) : raw
    }

    private func handleSimigoObjectRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        guard let raw = simigoQueryItem(request, "id"), !raw.isEmpty else {
            sendJSON(
                ["error": "INVALID_REQUEST",
                 "detail": "expected id=<sha256> or id=object:<sha256>"],
                status: 400, on: context.connection, context: context)
            return
        }
        let id = Self.objectIDArgument(raw)
        guard let db = try? ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: false, readOnly: true)
        else {
            sendJSON(
                ["error": "DATABASE_UNAVAILABLE"],
                status: 503, on: context.connection, context: context)
            return
        }
        do {
            guard let row = try db.objectRow(id) else {
                sendJSON(
                    ["error": "OBJECT_NOT_FOUND", "detail": id],
                    status: 404, on: context.connection, context: context)
                return
            }
            guard try db.verifyObject(id) else {
                sendJSON(
                    ["error": "OBJECT_CORRUPT", "detail": id],
                    status: 409, on: context.connection, context: context)
                return
            }
            var body: [String: Any] = [
                "object_id": row.objectID,
                "created_order": row.createdOrder,
                "verified": true,
            ]
            body.merge(simigoPayloadFields(row.content)) { _, new in new }
            sendJSON(body, status: 200, on: context.connection, context: context)
        } catch {
            sendJSON(
                ["error": "OBJECT_READ_FAILED", "detail": "\(error)"],
                status: 500, on: context.connection, context: context)
        }
    }

    /// POST /v1/simigo/is/declare-reuse — declare the reuse terms of one settled
    /// result, so it becomes consumable verbatim. Body:
    /// `{"settlement_id": "...", "contract_id": "...", "demand_class": "...",
    /// "contract_version": "...", "query": "...", "root_ids": [...],
    /// "extract_field": "content"}`. Runs the SAME library call as the MCP tool
    /// `simigo_is_declare_reuse` (`Self.declareReuseContract`), so there is no
    /// second declaration authority. A missing term, an unknown settlement or a
    /// changed re-declaration is a 400 with the refusal in `detail` — never a
    /// silent success, and never a declaration the product made by itself.
    private func handleDeclareReuseRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        guard !request.body.isEmpty,
            let terms = try? JSONSerialization.jsonObject(with: request.body)
                as? [String: Any]
        else {
            sendJSON(
                ["error": "INVALID_BODY",
                 "detail": "a JSON object of reuse terms is required"],
                status: 400, on: context.connection, context: context)
            return
        }
        guard let db = try? ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: false)
        else {
            sendJSON(
                ["error": "DATABASE_UNAVAILABLE"],
                status: 503, on: context.connection, context: context)
            return
        }
        do {
            if let settlementID = terms["settlement_id"] as? String {
                let requestedClientID = context.clientIdentityID ?? ESISDatabase.ownerNamespace
                let storedClientID = try db.settlementClientIdentityID(settlementID)
                guard Self.settlementIsVisible(
                    to: requestedClientID, storedClientIdentityID: storedClientID,
                    settlementExists: try db.settlementRecordExists(settlementID))
                else {
                    sendJSON(["error": "REUSE_DECLARATION_REFUSED",
                              "detail": "settlement is not in this Client namespace"],
                             status: 404, on: context.connection, context: context)
                    return
                }
            }
            sendJSON(
                Self.reuseContractReply(
                    try Self.declareReuseContract(db, from: terms)),
                status: 200, on: context.connection, context: context)
        } catch {
            sendJSON(
                ["error": "REUSE_DECLARATION_REFUSED", "detail": "\(error)"],
                status: 400, on: context.connection, context: context)
        }
    }

    /// POST /v1/simigo/models/load — load a local model by its `/v1/models` id.
    ///
    /// This is an **engine switch**, not an ordinary call: the old engine unloads
    /// fully before the new one starts (MLX in-process, llama.cpp a child process;
    /// never both on), costing one cold prefill. A switch always rebuilds this
    /// listener, so the 202 completes first; clients poll `state` (loading → loaded).
    ///
    /// This decides only whether the id is accepted; the engine comes from a snapshot.
    private func handleLocalModelLoadRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) {
        var id = ""
        if !request.body.isEmpty,
           let object = try? JSONSerialization.jsonObject(with: request.body)
             as? [String: Any] {
            id = (object["id"] as? String) ?? (object["model"] as? String) ?? ""
        }
        id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else {
            sendJSON(
                ["error": "MISSING_MODEL_ID", "hint": "{\"id\": \"<id from /v1/models>\"}"],
                status: 400, on: context.connection, context: context)
            return
        }
        guard let plan = ModelHubCatalog.plan(for: id) else {
            sendJSON(
                [
                    "error": "MODEL_NOT_LOADABLE",
                    "id": id,
                    "reason": "本机没发现这个可装载的模型：不在 Hugging Face 缓存里，"
                        + "也不在设置面板登记的模型目录里（或缺权重、引擎不可判定）",
                ],
                status: 404, on: context.connection, context: context)
            return
        }
        if ModelArbitration.current.loaded == id {
            sendJSON(
                ["state": "loaded", "id": id, "engine": plan.engine],
                status: 200, on: context.connection, context: context)
            return
        }
        guard ModelArbitration.load != nil else {
            sendJSON(
                ["error": "LOAD_UNAVAILABLE", "detail": "宿主没有装载入口"],
                status: 503, on: context.connection, context: context)
            return
        }
        // Mark "switching to it" in the catalog first: the reply rebuilds the listener.
        ModelArbitration.begin(loading: id, engine: plan.engine)
        sendJSON(
            [
                "state": "loading",
                "id": id,
                "engine": plan.engine,
                "switch": "cold_prefill",
                "note": "listener goes down during the switch; GET /v1/models until it "
                    + "answers and this id says loaded",
            ],
            status: 202, on: context.connection, context: context)
        // Let the 202 leave first, then tear down the listener under our own feet.
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            do {
                _ = try await ModelArbitration.load?(id)
            } catch {
                RuntimeTraceLogger.shared.trace(
                    "[ENGINE] load_failed id=\(id) reason=\"\(error)\"")
                ModelArbitration.fail()
            }
        }
    }

    /// POST /v1/simigo/is/reconcile — re-derive validity for registered roots.
    /// Body is optional: {"category": "work", "max_age_seconds": 0}.
    private func handleSimigoReconcileRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        var category = "work"
        var maxAge: Double = 0
        if !request.body.isEmpty,
            let object = try? JSONSerialization.jsonObject(with: request.body)
                as? [String: Any]
        {
            if let value = object["category"] as? String, !value.isEmpty {
                category = value
            }
            if let value = object["max_age_seconds"] as? Double, value > 0 {
                maxAge = value
            }
        }
        guard let db = try? ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: false)
        else {
            sendJSON(
                ["error": "DATABASE_UNAVAILABLE"],
                status: 503, on: context.connection, context: context)
            return
        }
        do {
            let result = try db.reconcileRegisteredRoots(
                category: category, minAgeSeconds: maxAge)
            sendJSON(
                [
                    "category": category,
                    "root_count": result.rootCount,
                    "settled_roots": result.settledRoots,
                    "fresh_roots": result.freshRoots,
                    "missing_roots": result.missingRoots,
                    "unlocatable_roots": result.unlocatableRoots,
                    "failed_roots": result.failedRoots,
                    "scanned": result.scanned,
                    "reused": result.reused,
                    "changed": result.changed,
                    "removed": result.removed,
                    "invalidated_settlements": result.invalidatedSettlements,
                ],
                status: 200, on: context.connection, context: context)
        } catch {
            sendJSON(
                ["error": "RECONCILE_FAILED", "detail": "\(error)"],
                status: 500, on: context.connection, context: context)
        }
    }

    /// PUT/POST /v1/simigo/roots {"path": "/abs/work/dir"} — register (or
    /// refresh) a work root in the authoritative database. Absolute paths
    /// only; the directory must exist. Idempotent.
    private func handleSimigoRootsPutRequest(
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

    private func handleLOCALBChallengeRequest(
        _ request: HTTPRequest,
        context: ConnectionContext
    ) async throws {
        guard context.transportSecurity.eligibleForLOCALBPairingBinding else {
            throw HTTPServerError.localbTransportNotTrusted
        }
        guard let authorization = localbRequestAuthorization else {
            throw HTTPServerError.localbAuthorizationUnavailable
        }
        guard let clientKeyID = request.headers["x-simigo-localb-client-key-id"]
        else {
            throw HTTPServerError.badRequest("Missing LOCALB client key id")
        }
        guard let body = try? JSONSerialization.jsonObject(with: request.body)
            as? [String: Any],
            let method = body["method"] as? String,
            let target = body["requestTarget"] as? String
        else {
            throw HTTPServerError.badRequest("Malformed challenge request body")
        }
        guard HTTPRequestHeadParser.isCanonicalMethodToken(method),
              target.hasPrefix("/"),
              !target.contains("#"),
              target.utf8.count <= HTTPRequestHeadParser.maxTargetBytes
        else {
            throw HTTPServerError.badRequest("Non-canonical challenge request")
        }
        let routePath = String(
            target.split(
                separator: "?",
                maxSplits: 1,
                omittingEmptySubsequences: false
            ).first ?? ""
        )
        let routePolicy = Self.localbRoutePolicy(
            forMethod: method,
            routePath: routePath
        )
        guard case .protected(let permission) = routePolicy else {
            // Open routes are not protected (no challenge to issue);
            // denied routes — including branch operations — are refused
            // with an explicit denial, never a fallback to open access.
            if case .denied(let reason) = routePolicy {
                throw HTTPServerError.localbRouteDenied(reason: reason)
            }
            throw HTTPServerError.badRequest(
                "No protected route for the given method and target"
            )
        }
        let challenge: [UInt8]
        do {
            // Issuance performs the same registry validation as
            // authorization (unknown/revoked/under-privileged clients are
            // refused before consuming ledger capacity) plus per-client
            // pending and rate limits.
            challenge = try authorization.coordinator.issueRequestChallenge(
                clientKeyID: clientKeyID,
                permission: permission,
                checkpoint: try authorization.trustedCheckpoint()
            )
        } catch let status as LOCALBStatus {
            throw HTTPServerError.badRequest(status.rawValue)
        }
        sendJSON(
            [
                "challenge": Self.encodeLowerHex(challenge),
                "permission": permission.rawValue
            ],
            status: 200,
            on: context.connection,
            context: context
        )
    }

    /// One `/v1/models` entry. The list and the single-model route share it so
    /// a client sees the same window wherever it looks; `context_length` is the
    /// OpenAI-compatible alias of the effective (gate-admitted) window.
    private func modelEntryDocument() -> [String: Any] {
        var entry: [String: Any] = [
            "id": modelId,
            "object": "model",
            "created": Int(Date().timeIntervalSince1970),
            "owned_by": "simigo",
        ]
        // This entry is the model serving this listener, so it is where
        // `state=loaded` belongs — but only if the arbiter agrees. The hub scan
        // labels the arbiter's `loaded` id too, so during a switch both would
        // otherwise claim it.
        if modelId != "simigo-information-space",
           ModelArbitration.current.loaded == modelId {
            entry["state"] = "loaded"
            if let engine = ModelArbitration.current.engine { entry["engine"] = engine }
        }
        // Capability contract: declared, measured and config-constrained surface in
        // three states (unmeasured stays unverified; no inference without evidence).
        if let caps = capabilitiesProvider?(),
           let data = try? JSONEncoder().encode(caps),
           let obj = try? JSONSerialization.jsonObject(with: data)
               as? [String: Any] {
            for key in ["backend", "architecture", "contextLength",
                        "effectiveContextLength", "capabilities", "runtime",
                        "protocolEndpoints"] {
                if let value = obj[key] { entry[key] = value }
            }
            if let window = obj["effectiveContextLength"] as? Int
                ?? obj["contextLength"] as? Int {
                entry["context_length"] = window
            }
        }
        return entry
    }

    /// The one local name the list publishes. `local` names whatever this
    /// machine has loaded; the serving model's facts (window, capabilities)
    /// ride along so a client still reads them under one name instead of
    /// having to import a weight it cannot tell apart from a switch.
    private func publishedLocalEntry() -> [String: Any] {
        var entry = ModelHubCatalog.aliasEntry()
        let serving = modelEntryDocument()
        for key in ["backend", "architecture", "contextLength",
                    "effectiveContextLength", "capabilities", "runtime",
                    "protocolEndpoints", "context_length"] {
            if let value = serving[key] { entry[key] = value }
        }
        return entry
    }

    /// Bootstrap metadata served as the top-level `simigo` object of
    /// `/v1/models`.
    ///
    /// This is a discovery declaration, not a second authority: nothing here
    /// is read from ES/IS, and no counter from it may be cited as one. It
    /// deliberately contains no filesystem paths, database location, process
    /// ids or calibration constants — only the public surface an agent needs
    /// to know that this endpoint is SimiGo, what it can retain, and how to
    /// declare a request's scope. `runtime_status` carries its observation
    /// time so a caller cannot mistake a stale probe for a live one.
    static func simigoBootstrapDocument(
        health: Bool,
        observedAt: Date,
        authorities: RuntimeAuthorityStatus = RuntimeAuthorityStatus()
    ) -> [String: Any] {
        let capabilities: [String: Any] = [
            "es": ["state": "supported"] as [String: Any],
            // Agent orchestration belongs to SimiGo for every model selected
            // from /v1/models. Callers submit a normal inference request; they
            // do not drive ES begin/settle or MCP tools around that request.
            "agent": [
                "state": "server_managed",
                "model_catalog": "/v1/models",
                "request_paths": [
                    "/v1/chat/completions", "/v1/responses", "/v1/messages",
                ],
                "model_selector": "model",
                // Local models are picked the same way cloud ones are — by id
                // from /v1/models — but a local pick is a switch, and a switch
                // is a different animal: it stops the serving engine first.
                "local_models": [
                    "discovery": "GET /v1/models",
                    "state_values": ["loaded", "loading", "on_disk"],
                    "load": [
                        "method": "POST", "path": "/v1/simigo/models/load",
                        "body": ["id": "<id from /v1/models>"],
                        "permission": "P-INFERENCE",
                        "answers": "202 while switching; the listener is down until the new engine is up",
                    ] as [String: Any],
                    "engine": "declared per model; mlx and llama.cpp are mutually exclusive",
                    "switch_cost": "one cold prefill — the old engine is unloaded before the new one starts",
                ] as [String: Any],
                "is_interaction": [
                    "retrieval": "automatic",
                    "brief": "automatic",
                    "settlement": "automatic",
                    "digest": "server_managed",
                    "es_lifecycle": "server_managed",
                    "scope": "authenticated_client",
                ] as [String: Any],
                "mcp_required": false,
            ] as [String: Any],
            "is": [
                "state": "supported",
                "search": ["methods": ["GET", "POST"], "path": "/v1/simigo/search"] as [String: Any],
                // The same doors an MCP client gets, without the tool registry:
                // a plain-HTTP agent reports what it produced and claims a
                // settled result through these two.
                "settle": [
                    "method": "POST", "path": "/v1/simigo/es/settle",
                    "opens": "simigo_es_settle",
                ] as [String: Any],
                "consume": [
                    "method": "POST", "path": "/v1/simigo/es/consume",
                    "opens": "simigo_es_consume",
                ] as [String: Any],
                "round": [
                    "method": "POST", "path": "/v1/simigo/chats/rounds",
                    "opens": "simigo_chat_round",
                ] as [String: Any],
                "brief": [
                    "method": "GET", "path": "/v1/simigo/brief",
                    "reads": ["index", "section", "query"],
                    "scope": "authenticated_client",
                ] as [String: Any],
            ] as [String: Any],
            "memory_kv_cache": ["state": "supported"] as [String: Any],
            // The continuation surface is the same routes everywhere, so the
            // difference between backends has to be stated, not discovered by a
            // failed call. Values come from the handlers this server was built
            // with; a backend that exports no KV representation says so.
            "execution_continuation": [
                "admission": ["state": authorities.continuationAdmission.rawValue],
                "settlement": ["state": authorities.continuationSettlement.rawValue],
                "kv_representation": ["state": authorities.kvRepresentation.rawValue],
                "settlement_consumption": [
                    "state": authorities.settlementConsumption.rawValue,
                ],
                "managed_continuation": [
                    "state": authorities.managedContinuation.rawValue,
                ],
            ] as [String: Any],
            // This is only for callers that still generate outside SimiGo.
            // Configured Cloud API models are managed generation providers, not
            // external result intake, and settle through the normal turn path.
            "external_api_intake": [
                "state": "compatibility_only",
                "channels": ["http_settle"],
                "applies_to": "agent_owned_generation_outside_simigo",
                "managed_generation": "cloud_api",
            ] as [String: Any],
        ]
        let requestScopes: [String: Any] = [
            "declaration": [
                "json_keys": [
                    "metadata.simigo_request_scope",
                    "client_metadata.simigo_request_scope",
                ],
                "headers": ["X-SimiGo-Request-Scope"],
                "internal_values": ["internal", "internal_operation", "internal-op"],
                "default": "ordinary",
            ] as [String: Any],
            "surfaces": [
                [
                    "path": "/v1/chat/completions",
                    "managed": true,
                    "identifiers": ["session_id", "conversation_id"],
                    "fallback": "message_prefix_digest",
                ] as [String: Any],
                [
                    "path": "/v1/responses",
                    "managed": true,
                    "identifiers": ["session_id", "thread_id", "previous_response_id"],
                    "fallback": "message_prefix_digest",
                ] as [String: Any],
                [
                    "path": "/v1/messages",
                    "managed": true,
                    "identifiers": ["session_id", "conversation_id"],
                    "fallback": "message_prefix_digest",
                ] as [String: Any],
                [
                    "path": "/v1/completions",
                    "managed": false,
                    "reason": "legacy_text_completions",
                ] as [String: Any],
            ],
        ]
        let carrier: [String: Any] = [
            "kv_cache": [
                "mode": "memory",
            ] as [String: Any],
            "information_space": [
                "mode": "content_addressed_object_store",
                "durability": "disk",
            ] as [String: String],
        ]
        return [
            "schema_version": 1,
            "capabilities": capabilities,
            "request_scopes": requestScopes,
            "carrier": carrier,
            "runtime_status": [
                "health": health ? "ok" : "unavailable",
                "observed_at": ISO8601DateFormatter().string(from: observedAt),
            ],
        ]
    }

    func route(
        _ request: HTTPRequest,
        context: ConnectionContext
    ) async throws {
        // LOCALB B3 gate: protected routes are dispatched ONLY after proof
        // verification, and only the verified request object (routePath for
        // routing, bodyRaw for the body, allowlisted headers) reaches the
        // switch below. Denied routes are refused here — before any handler
        // and regardless of proof material — and open routes are exactly
        // the enumerated set in localbRoutePolicy, so no route can bypass
        // this gate by being absent from the table.
        // CORS preflight is itself an explicitly open OPTIONS route in the
        // LOCALB policy table. Browsers must send Origin on that request, so
        // do not apply the ordinary cross-origin API rejection to preflight.
        // The actual follow-up request still passes this guard and the full
        // route-specific LOCALB proof gate below.
        guard request.method == "OPTIONS" || !Self.hasBrowserOriginHeader(request.headers) else {
            throw HTTPServerError.localbRouteDenied(
                reason: "SIMGIO_CROSS_ORIGIN_REQUEST_DENIED")
        }
        var request = request
        // Bind the route once, here, so any downstream rejection can name it.
        context.bindRequestLine("\(request.method) \(request.path)")
        // Establish the shared API/MCP Client identity before LOCALB rebuilds
        // the signed request from its allowlisted headers. LOCALB remains a
        // separate request-permission check and never selects client_id.
        if Self.requiresClientIdentity(method: request.method, routePath: request.path) {
            let clientID = try Self.resolveHTTPClientIdentity(
                authorizationHeader: request.headers["authorization"],
                isLoopbackPeer: context.isLoopbackPeer,
                isTLS: context.transportSecurity.isTLS,
                databaseURL: ManagedPaths.databaseURL)
            context.bindClientIdentity(clientID)
        }
        if context.clientIdentityID != nil,
           context.clientIdentityID != ESISDatabase.ownerNamespace,
           Self.isOwnerOnlyInformationRoute(method: request.method, path: request.path) {
            throw HTTPServerError.localbRouteDenied(
                reason: "SIMGIO_ROUTE_REQUIRES_OWNER_IDENTITY")
        }
        // The PLAINTEXT loopback listener is the product's local developer/tool
        // surface — protected routes are served on it without the LOCALB proof
        // ceremony (responses carry "unprotected-by-LOCALB"). The TLS listener
        // keeps the full proof gate unchanged.
        // The exemption is an explicit allowlist
        // (localbPlaintextLoopbackPermissions). Permissions off the allowlist —
        // P-BRANCH-CONTROL first — fall through to the full proof ceremony even
        // on plaintext loopback.
        let plaintextLoopback =
            !context.transportSecurity.isTLS
        switch Self.localbRoutePolicy(
            forMethod: request.method,
            routePath: request.path
        ) {
        case .open:
            break
        case .protected(let permission):
            if plaintextLoopback,
               Self.localbPlaintextLoopbackPermissions.contains(permission) {
                break
            }
            request = try verifyLOCALBProtectedRequest(
                request,
                tablePermission: permission,
                context: context
            )
        case .operatorSurface(let reason):
            // The page belongs to the operator, and the operator is at this
            // keyboard: a loopback peer on the plaintext listener. A TLS
            // listener demands the LOCALB proof ceremony, which no browser
            // performs; a non-loopback peer is not the operator. Both are
            // refused with the reason instead of being handed a page whose
            // fetches would fail one by one.
            guard context.isLoopbackPeer, plaintextLoopback else {
                throw HTTPServerError.localbRouteDenied(reason: reason)
            }
        case .denied(let reason):
            throw HTTPServerError.localbRouteDenied(reason: reason)
        }

        // The portable shell's page lives beside the API switch rather than in
        // it: one prefix, one embedded table, and an unknown name under it is a
        // 404 from that table — never a filesystem lookup. The policy gate above
        // already restricted this prefix to GET/HEAD on loopback plaintext, so an
        // arrival here is the operator's own browser.
        if request.path == WebUIAssets.routePrefix
            || request.path.hasPrefix(WebUIAssets.routePrefix + "/") {
            sendWebUIAsset(request, context: context)
            return
        }

        switch (request.method, request.path) {

        case ("OPTIONS", _):
            _ = sendResponse(
                status: 204,
                headers: corsHeaders(
                    extra: [
                        "Content-Length": "0"
                    ]
                ),
                body: Data(),
                on: context.connection,
                context: context,
                close: true
            )

        case ("POST", "/localb/auth/challenge"):
            try await handleLOCALBChallengeRequest(
                request,
                context: context
            )


        case ("POST", "/v1/simigo/clients"):
            try handleClientCredentialIssue(context: context)

        case ("POST", "/v1/simigo/clients/revoke"):
            try handleClientCredRevocation(request, context: context)

        case ("GET", "/v1/simigo/search"),
             ("POST", "/v1/simigo/search"):
            try await handleSimigoSearchRequest(request, context: context)

        case ("GET", "/v1/simigo/brief"):
            try await handleSimigoBriefRequest(request, context: context)

        case ("POST", "/v1/simigo/notes"):
            try await handleSimigoNotesRequest(request, context: context)

        case ("GET", "/v1/simigo/notes"):
            try await handleSimigoNotesReadRequest(request, context: context)

        case ("POST", "/v1/simigo/chats/rounds"):
            try await handleSimigoChatRoundRequest(request, context: context)

        case ("POST", "/v1/simigo/es/settle"):
            try await handleSimigoToolBridgeRequest(
                request, context: context,
                tool: "simigo_es_settle", errorCode: "SETTLE_FAILED")

        case ("POST", "/v1/simigo/es/consume"):
            try await handleSimigoToolBridgeRequest(
                request, context: context,
                tool: "simigo_es_consume", errorCode: "CONSUME_FAILED")

        case ("GET", "/v1/simigo/env"):
            try await handleSimigoEnvRequest(request, context: context)

        case ("GET", "/v1/simigo/roots"):
            try await handleSimigoRootsRequest(request, context: context)

        case ("GET", "/v1/simigo/is/status"):
            try await handleCarrierStatusRequest(request, context: context)

        case ("GET", "/v1/simigo/is/settlement"):
            try await handleSimigoSettlementRequest(request, context: context)

        case ("GET", "/v1/simigo/is/dependency"):
            try await handleSimigoDependencyRequest(request, context: context)

        case ("GET", "/v1/simigo/is/file"):
            try await handleSimigoFileRequest(request, context: context)

        case ("GET", "/v1/simigo/is/object"):
            try await handleSimigoObjectRequest(request, context: context)

        case ("POST", "/v1/simigo/is/reconcile"):
            try await handleSimigoReconcileRequest(request, context: context)

        case ("POST", "/v1/simigo/is/declare-reuse"):
            try await handleDeclareReuseRequest(request, context: context)

        case ("POST", "/v1/simigo/models/load"):
            handleLocalModelLoadRequest(request, context: context)

        // The MCP door is closed (owner 2026-12-12): every agent, codex included,
        // reads the IS contract over HTTP. Answer 410 rather than 404 so a client
        // with a stale MCP entry gets one truthful, non-retryable answer that names
        // the routes that replaced it; an auth failure or 5xx would be retried.
        case ("POST", "/mcp"), ("GET", "/mcp"):
            sendJSON(
                [
                    "error": "mcp_retired",
                    "message":
                        "The MCP door is closed. Agents use the IS contract over HTTP: "
                        + "POST /v1/simigo/search, GET /v1/simigo/is/object, "
                        + "POST /v1/simigo/es/consume, POST /v1/simigo/es/settle, "
                        + "POST /v1/simigo/chats/rounds.",
                ],
                status: 410,
                on: context.connection,
                context: context
            )

        case ("PUT", "/v1/simigo/roots"), ("POST", "/v1/simigo/roots"):
            try await handleSimigoRootsPutRequest(request, context: context)

        case ("GET", "/health"):
            let ok =
                await checkHealthHandler()

            sendJSON(
                [
                    "status": ok ? "ok" : "unavailable",
                    "model": reportedModelID()
                ],
                status: ok ? 200 : 503,
                on: context.connection,
                context: context
            )

        case ("HEAD", "/health"):
            let ok =
                await checkHealthHandler()

            let response: [String: Any] = [
                "status": ok ? "ok" : "unavailable",
                "model": reportedModelID()
            ]

            let body =
                (try? JSONSerialization.data(
                    withJSONObject: response
                )) ?? Data()

            _ = sendResponse(
                status: ok ? 200 : 503,
                headers: corsHeaders(
                    extra: [
                        "Content-Type":
                            "application/json; charset=utf-8",
                        "Content-Length":
                            "\(body.count)"
                    ]
                ),
                body: Data(),
                on: context.connection,
                context: context,
                close: true
            )

        case ("GET", "/v1/models"),
             ("GET", "/models"):

            // One local name, not a catalogue: this machine serves one engine, so
            // every other weight on disk is a switch, not a second model an Agent
            // could import. The listener's own id stays out for the same reason —
            // a real model would be a second name for `local`, and the
            // information-space host's id is a pseudo-route no request routes to.
            let localEntry = publishedLocalEntry()
            let additionalEntries = additionalModelEntriesProvider()

            // Discovery only: what this endpoint serves and how a request
            // declares its scope. Built from static declarations plus a liveness
            // probe — it never reads ES/IS rows and is never an authority for
            // either. Clients that ignore the key see the same `data` list.
            let health = await checkHealthHandler()
            let bootstrap = Self.simigoBootstrapDocument(
                health: health,
                observedAt: Date(),
                authorities: authorityStatus)

            sendJSON(
                [
                    "object": "list",
                    "data": [localEntry] + additionalEntries,
                    "simigo": bootstrap,
                ],
                status: 200,
                on: context.connection,
                context: context
            )

        case ("GET", let path) where path.hasPrefix("/v1/models/"):
            // Decode the path before comparing: a client may or may not percent-encode
            // separators inside an id — a `cloud:<model>` colon becomes `%3A` under
            // `.urlPathAllowed`, an `org/name` slash arrives raw or as `%2F`. A literal
            // compare says "Unknown model", so decode and match the whole segment.
            let rawID = String(path.dropFirst("/v1/models/".count))
            let requestedID = rawID.removingPercentEncoding ?? rawID
            let entry = requestedID == modelId
                ? modelEntryDocument()
                : requestedID == ModelRouteID.localAlias
                    ? publishedLocalEntry()
                    : additionalModelEntriesProvider().first {
                        ($0["id"] as? String) == requestedID
                    }
            guard let entry else {
                sendError("Unknown model: \(requestedID)", status: 404,
                          on: context.connection, context: context)
                return
            }
            sendJSON(entry, status: 200, on: context.connection, context: context)

        case ("POST", "/v1/branches/fork"):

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

        case ("POST", "/v1/branches/delete"):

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

        case ("POST", "/v1/branches/list"):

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

        case ("POST", "/v1/chat/completions"),
             ("POST", "/chat/completions"):

            let json =
                try decodeJSONObject(
                    request.body
                )

            let diagnosticIdentity = MessageSignatureDiagnostics.enabled
                ? resolveExecutionIdentity(from: json, headers: request.headers)
                : nil
            let handleChat: () async -> Void = {
                if (json["stream"] as? Bool) == true {
                    await self.handleStreaming(
                        json,
                        headers: request.headers,
                        context: context,
                        resolvedIdentity: diagnosticIdentity)
                } else {
                    await self.handleNonStreaming(
                        json,
                        headers: request.headers,
                        context: context,
                        resolvedIdentity: diagnosticIdentity)
                }
            }
            if let diagnosticIdentity {
                await MessageSignatureDiagnostics.scoped(
                    requestID: context.requestId,
                    sessionID: diagnosticIdentity.sessionId,
                    operation: {
                        MessageSignatureDiagnostics.record(
                            stage: "B0",
                            requestID: context.requestId,
                            sessionID: diagnosticIdentity.sessionId,
                            messages: (json["messages"] as? [Any] ?? []).map(JSONValue.any),
                            tools: (json["tools"] as? [Any])?.map(JSONValue.any),
                            fields: [
                                "endpoint": "chat.completions",
                                "stream": (json["stream"] as? Bool) == true,
                                "client_request_fingerprint": resolveClientRequestId(
                                    from: json, headers: request.headers
                                ).map(MessageSignatureDiagnostics.fingerprint) ?? NSNull(),
                            ])
                        await handleChat()
                    })
            } else {
                await handleChat()
            }

        case ("POST", "/v1/completions"),
             ("POST", "/completions"):

            let json =
                try decodeJSONObject(
                    request.body
                )

            if (json["stream"] as? Bool) == true {
                await handleTextCompletionsStreaming(
                    json,
                    headers: request.headers,
                    context: context
                )
            } else {
                await handleTextCompsNonStreaming(
                    json,
                    headers: request.headers,
                    context: context
                )
            }

        case ("POST", "/v1/responses"):

            // The contract is a system instruction. Writing it into the wire's
            // own system slot before parsing gives every client — including one
            // that sent no instructions at all — a system block at index 0 that
            // the adapter creates once and every later turn resends unchanged.
            let json = HTTPServer.carryingContract(
                try decodeJSONObject(request.body), wire: .responses)

            if (json["stream"] as? Bool) == true {
                await handleResponsesStreaming(
                    json,
                    headers: request.headers,
                    context: context
                )
            } else {
                await handleResponsesNonStreaming(
                    json,
                    headers: request.headers,
                    context: context
                )
            }

        case ("POST", "/v1/messages"):

            let json = HTTPServer.carryingContract(
                try decodeJSONObject(request.body), wire: .anthropic)

            await handleAnthropicMessages(
                json,
                headers: request.headers,
                context: context
            )

        default:
            sendError(
                "Endpoint not found",
                status: 404,
                on: context.connection,
                context: context
            )
        }
    }

}
