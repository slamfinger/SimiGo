import CryptoKit
import Foundation

/// The product-side closed loop: ES defines a demand, IS resolves it against the
/// settled physical index and the chat store, the result is settled and bound,
/// and the advancing execution state records the settlement it was derived from.
///
/// This type composes the existing authorities; it does not add a second
/// validation path. Retrieval is digest-verified, settlement of model output
/// still goes through `SettlementAuthority`, and every write lands in the
/// same SQLite store the app already treats as authoritative.
public struct InformationLoop {

    public let database: ESISDatabase

    /// Out-of-band probe: called with (phase, elapsed ms since `resolveOnce`
    /// started) at each source boundary. It never reaches the settled payload —
    /// `Resolution` is the digest-bearing record, this is a stopwatch.
    public let phaseObserver: ((String, Int) -> Void)?

    public init(
        database: ESISDatabase,
        phaseObserver: ((String, Int) -> Void)? = nil
    ) {
        self.database = database
        self.phaseObserver = phaseObserver
    }

    // MARK: - Demand

    public struct Demand: Sendable {
        public var stateID: String?
        public var sessionID: String?
        /// Stable logical Agent thread/task identity. Unlike sessionID this
        /// survives reconnects and is supplied by legacy clients on each call.
        public var continuityID: String?
        /// Stable ES/IS namespace: owner for first-party paths, bearer digest for external MCP.
        public var clientIdentityID: String?
        /// The request this retrieval belongs to. It decides the demand's
        /// lifecycle, never what is retrievable: an identical question asked by
        /// two requests is two demands over the same shared knowledge.
        public var requestIdentity: String?
        public var query: String
        /// Empty means every registered root.
        public var rootIDs: [String]
        /// Host-file roots are owner-only unless an explicit future grant exists.
        public var includeRoots: Bool
        public var includeChat: Bool
        /// Empty means every eligible committed session in this personal space.
        public var chatSessionIDs: [String]
        /// Items that are already part of the live turn and must not be fed back
        /// as retrieved context (e.g. the user message being answered).
        public var excludeItemIDs: Set<String>
        public var limit: Int
        /// A demand this request has already RENDERED into a model input (the
        /// frozen injection for its occurrence). This resolve must never retire
        /// it: measured on real zcode traffic 2026-12-02, a tool loop re-sending
        /// one question resolved a newer demand for the grown chat, retired the
        /// rendered one as SUPERSEDED, and the answer built from those bytes was
        /// then refused at settlement. Only a resolution no model ever saw may
        /// supersede one that was rendered.
        public var retainingDemandID: String?

        public init(stateID: String? = nil, sessionID: String? = nil,
                    continuityID: String? = nil,
                    clientIdentityID: String? = ESISDatabase.ownerNamespace,
                    requestIdentity: String? = nil, query: String,
                    rootIDs: [String] = [], includeRoots: Bool = true,
                    includeChat: Bool = true, chatSessionIDs: [String] = [],
                    excludeItemIDs: Set<String> = [], limit: Int = 40,
                    retainingDemandID: String? = nil) {
            self.stateID = stateID
            self.sessionID = sessionID
            self.continuityID = continuityID
            self.clientIdentityID = clientIdentityID
            self.requestIdentity = requestIdentity
            self.query = query
            self.rootIDs = rootIDs
            self.includeRoots = includeRoots
            self.includeChat = includeChat
            self.chatSessionIDs = chatSessionIDs
            self.excludeItemIDs = excludeItemIDs
            self.limit = limit
            self.retainingDemandID = retainingDemandID
        }
    }

    public struct Item: Codable, Equatable, Sendable {
        public let itemID: String
        public let kind: String
        public let locator: String
        public let lineNo: Int
        public let lineText: String
        public let sourceSHA256: String
        public let rootID: String?
        public let relativePath: String?
        public let sourceItemKey: String?
        public let sourceItemKeyword: String?
        /// Set only for a summary distilled from a derived consumption. The item
        /// is citable, but not as independent generation evidence.
        public let derivationType: String?
        public let sourceSettlementID: String?

        public init(itemID: String, kind: String, locator: String,
                    lineNo: Int, lineText: String, sourceSHA256: String,
                    rootID: String? = nil, relativePath: String? = nil,
                    sourceItemKey: String? = nil, sourceItemKeyword: String? = nil,
                    derivationType: String? = nil,
                    sourceSettlementID: String? = nil) {
            self.itemID = itemID
            self.kind = kind
            self.locator = locator
            self.lineNo = lineNo
            self.lineText = lineText
            self.sourceSHA256 = sourceSHA256
            self.rootID = rootID
            self.relativePath = relativePath
            self.sourceItemKey = sourceItemKey
            self.sourceItemKeyword = sourceItemKeyword
            self.derivationType = derivationType
            self.sourceSettlementID = sourceSettlementID
        }
    }

    /// Codable for the durable rendering-snapshot row (ADR 2026-11-22): the
    /// frozen resolution travels with the frozen block so a warm-loaded replay
    /// settles against the retrieval the prompt was actually built from.
    public struct Resolution: Codable, Equatable, Sendable {
        public let demandID: String
        public let stateID: String?
        public let reused: Bool
        public let hits: [Item]
        public let inputDigest: String
        public let resultSHA256: String
        public let retrievalSettlementID: String
        public let itemIDs: [String]
        /// Sources that could not be opened for this call. This is transient:
        /// it is not part of the settled payload or dependency validity ledger.
        public let unavailableSourceIDs: [String]
        /// Sources whose current bytes no longer match the settled file revision.
        /// Their current value must be re-indexed/observed before being cited.
        public let changedSourceIDs: [String]
        /// Compatibility projection for callers that used the previous name.
        public var staleItemIDs: [String] { changedSourceIDs }
        /// 这些关键词没走索引：trigram 需要 3 个字符，1–2 字的词回落 LIKE 全扫。
        /// 空数组 = 本次全部关键词都走了索引。它是给人看的路况，不是命中质量。
        public let unindexedTerms: [String]
        /// 0 命中时的机器可读原因；非空结果一律为空。旧快照没有这三个字段，
        /// 因此保持可选并让解码回退到当前求值给出的读数。
        public let emptyReason: String?
        public let candidatesExamined: Int?
        public let echoExcluded: Int?

        public var isEmpty: Bool { hits.isEmpty }

        public init(demandID: String, stateID: String?, reused: Bool,
                    hits: [Item], inputDigest: String, resultSHA256: String,
                    retrievalSettlementID: String, itemIDs: [String],
                    unavailableSourceIDs: [String] = [],
                    changedSourceIDs: [String] = [],
                    staleItemIDs: [String]? = nil,
                    unindexedTerms: [String] = [],
                    emptyReason: String? = nil,
                    candidatesExamined: Int? = nil,
                    echoExcluded: Int? = nil) {
            self.demandID = demandID
            self.stateID = stateID
            self.reused = reused
            self.hits = hits
            self.inputDigest = inputDigest
            self.resultSHA256 = resultSHA256
            self.retrievalSettlementID = retrievalSettlementID
            self.itemIDs = itemIDs
            self.unavailableSourceIDs = unavailableSourceIDs
            self.changedSourceIDs = staleItemIDs ?? changedSourceIDs
            self.unindexedTerms = unindexedTerms
            self.emptyReason = emptyReason
            self.candidatesExamined = candidatesExamined
            self.echoExcluded = echoExcluded
        }
    }

    private struct StoredResult: Codable {
        let schema: String
        let rankingSchema: String?
        let query: String
        let inputDigest: String
        let hitCount: Int
        let items: [Item]
        let staleItemIDs: [String]
        let includeChat: Bool
        let evaluatedAtUTC: String
        /// 可选：老结果没有这个字段，解码成 nil（不改动既有结果的 digest）。
        let unindexedTerms: [String]?
        let emptyReason: String?
        let candidatesExamined: Int?
        let echoExcluded: Int?
    }

    private static let resultSchema = "simigo.information-demand/v3"
    static let rankingSchema = "source-tier-v1"

    /// Resolve a demand against the current information space.
    ///
    /// A source can move between the read and the settlement commit. When that
    /// happens the database refuses the whole write (no result, no bindings),
    /// because a binding written after the invalidation pass would never be
    /// reached by it. The refusal is not repaired here by compensation: the
    /// request is simply re-executed against the revision that is now there.
    private static func checkCancellation() throws {
        if withUnsafeCurrentTask(body: { $0?.isCancelled ?? false }) {
            throw CancellationError()
        }
    }

    public func resolve(_ demand: Demand) throws -> Resolution {
        try Self.checkCancellation()
        var scopedDemand = demand
        // Empty means every session inside the authenticated identity space.
        // Keep that logical scope stable in the demand basis, while resolving
        // its currently authorized concrete sessions for the carrier reads.
        // Explicit session lists are intersected with the same owner boundary.
        let chatScopeIsIdentityWide =
            scopedDemand.includeChat
            && scopedDemand.clientIdentityID != nil
            && scopedDemand.chatSessionIDs.isEmpty
        if scopedDemand.includeChat, let identity = scopedDemand.clientIdentityID {
            let ownedSessions = Set(try database.chatSessionIDs(clientIdentityID: identity))
            scopedDemand.chatSessionIDs = chatScopeIsIdentityWide
                ? Array(ownedSessions)
                : scopedDemand.chatSessionIDs.filter { ownedSessions.contains($0) }
        }
        var attempt = 0
        while true {
            try Self.checkCancellation()
            do {
                return try resolveOnce(
                    scopedDemand, chatScopeIsIdentityWide: chatScopeIsIdentityWide)
            } catch let error as ESISDatabase.InformationDemandError {
                guard case .sourceRevisionChanged = error, attempt < 2 else { throw error }
                attempt += 1
            } catch let error as ESISDatabase.DatabaseError {
                // A source can be atomically replaced or edited while its bytes
                // are being read. The database refuses that read; replay the
                // complete demand against the new source, at most twice. If it
                // remains unstable, surface the typed error rather than serving
                // a partial or unverified result.
                guard case .sourceChangedWhileBeingRead = error, attempt < 2 else {
                    throw error
                }
                attempt += 1
            }
        }
    }

    private func resolveOnce(
        _ demand: Demand, chatScopeIsIdentityWide: Bool
    ) throws -> Resolution {
        try Self.checkCancellation()
        let query = demand.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = max(1, min(demand.limit, 200))
        guard !query.isEmpty else {
            return Resolution(
                demandID: "", stateID: demand.stateID, reused: false, hits: [],
                inputDigest: "", resultSHA256: "", retrievalSettlementID: "",
                itemIDs: [], staleItemIDs: [],
                emptyReason: "no_query_terms", candidatesExamined: 0, echoExcluded: 0)
        }

        var fileInputs = StreamingSHA256()
        var chatScopeInputs = StreamingSHA256()
        var turnInputs = StreamingSHA256()
        var settlementInputs = StreamingSHA256()
        var changedInputs = StreamingSHA256()
        var unavailableSources: [String] = []
        var changedSources: [String] = []
        var scored: [(item: Item, score: Int)] = []
        var candidatesExamined = 0
        var echoExcluded = 0

        // 秒表只回答「这几秒花在哪个来源上」，不参与任何判据。
        let phaseClock = DispatchTime.now().uptimeNanoseconds
        func markPhase(_ name: String) {
            guard let phaseObserver else { return }
            let elapsed = DispatchTime.now().uptimeNanoseconds &- phaseClock
            phaseObserver(name, Int(elapsed / 1_000_000))
        }

        // Retain only a bounded top-K set while still scanning every source for
        // the complete demand/dependency basis. Sorting the whole candidate
        // population before prefix(limit) made a single match-heavy file able
        // to allocate millions of Item values even though at most 200 escape.
        func outranks(
            _ lhs: (item: Item, score: Int),
            _ rhs: (item: Item, score: Int)
        ) -> Bool {
            let lhsTier = Self.sourceTier(lhs.item)
            let rhsTier = Self.sourceTier(rhs.item)
            if lhsTier != rhsTier { return lhsTier < rhsTier }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.item.itemID != rhs.item.itemID {
                return lhs.item.itemID < rhs.item.itemID
            }
            return lhs.item.lineNo < rhs.item.lineNo
        }
        func appendScored(_ item: Item, score: Int) {
            scored.append((item, score))
            // Compact in batches to keep append overhead low. The retained
            // population never exceeds 2 * limit + 1, and final ordering is
            // identical to sorting the complete population.
            if scored.count > limit * 2 {
                scored.sort(by: outranks)
                if scored.count > limit {
                    scored.removeLast(scored.count - limit)
                }
            }
        }
        let keywords = Self.keywords(in: query)
        // 本轮问话的指纹：同一条问题已经作为 chat 行落库时，它就是回声，
        // 不是可注入的外部事实。注入候选按内容哈希与 turn ledger 的
        // question_sha256 双路剔除，见下方 chat 候选循环。
        let questionSHA256 = TurnDigestText.sourceSHA256(query)
        let echoMessageIDs = try database.chatEchoMessageIDs(
            questionSHA256: questionSHA256)
        // 路况：哪些关键词用不上 trigram 索引（1–2 字）。它只描述这一次查询
        // 走了哪条路，不进 demand 身份——同一 query 的命中不会因为这条路而变。
        let unindexedTerms = keywords.filter { !ESISDatabase.isFTSEligible($0) }
        // Every citation below is a line that must mention a keyword, and the
        // case-insensitive Unicode scan that decides it is the most expensive
        // thing in this function: measured 2026-11-09 on the live space, 38 MB
        // of chat over 806k lines cost 36 s with it and 0.2 s baselined by the
        // byte-level skip. The skip folds ASCII only, so it is exact for
        // caseless scripts (CJK, the bulk here) and for ASCII text; the citation
        // itself is still sliced by `citationSnippet`.
        let foldedKeywords = keywords.map { Array($0.utf8).map(Self.foldedASCII) }
        // First-byte dispatch for the body-wide chat scan: one table lookup per
        // byte replaces a first-byte comparison per keyword per line.
        var firstByteBuckets = [[Int]](repeating: [], count: 256)
        for (i, kw) in foldedKeywords.enumerated() {
            if let first = kw.first { firstByteBuckets[Int(first)].append(i) }
        }
        let requestedRootIDs = demand.includeRoots
            ? Array(Set(demand.rootIDs)).sorted() : []
        let requestedChatSessionIDs = Array(Set(demand.chatSessionIDs)).sorted()
        // Empty arrays mean "all" to legacy carrier APIs. A scoped request with
        // no authorized sessions must therefore skip those APIs entirely.
        let shouldReadChat = demand.includeChat
            && (!requestedChatSessionIDs.isEmpty || demand.clientIdentityID == nil)
        // The demand's lifecycle identity. A retry of the same request must land
        // on the same demand; two unrelated requests without a session must not,
        // or one would supersede the other. Knowledge itself stays shared: this
        // only keys the demand row, never what is retrievable.
        let declaredRequest = demand.requestIdentity?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let requestIdentity: String
        if let declaredRequest, !declaredRequest.isEmpty {
            requestIdentity = "explicit:\(declaredRequest)"
        } else if let continuity = demand.continuityID, !continuity.isEmpty {
            requestIdentity = "continuity:\(continuity)"
        } else if let session = demand.sessionID, !session.isEmpty {
            requestIdentity = "session:\(session)"
        } else if let state = demand.stateID, !state.isEmpty {
            requestIdentity = "state:\(state)"
        } else {
            requestIdentity = "call:\(UUID().uuidString.lowercased())"
        }

        // Item identity is scoped to this complete query keyword set, not
        // to the subset that happens to survive in an individual snippet. That
        // lets a verified re-read observe when an earlier item is no longer present.
        let sourceItemKeywordData = try JSONSerialization.data(
            withJSONObject: keywords.sorted(),
            options: [.sortedKeys, .withoutEscapingSlashes])
        let sourceItemKeywordJSON = String(
            decoding: sourceItemKeywordData, as: UTF8.self)
        let sourceItemKeywordIdentity = NativeSHA256.hexDigest(sourceItemKeywordData)
        // Ordinals disambiguate repeated matches for the same keyword scope in one source.
        var sourceItemOccurrences: [String: Int] = [:]
        var sourceItemScopes: [ESISDatabase.SourceItemScopeObservation] = []

        // Physical information: read one settled locator at a time, verify its
        // digest, and fold the complete source basis without retaining all rows.
        if demand.includeRoots {
            let adoptionMemo = ESISDatabase.RootAdoptionScanMemo()
            try database.forEachSettledFileRow(rootIDs: requestedRootIDs) { row in
                try Self.checkCancellation()
                let identity = "file:\(row.rootID)/\(row.relativePath)"
                guard !demand.excludeItemIDs.contains(identity) else { return }
                let text: String
                do {
                    text = try database.searchableFileText(row, adoptionMemo: adoptionMemo)
                } catch ESISDatabase.DatabaseError.sourceUnavailable {
                    unavailableSources.append(identity)
                    return
                } catch ESISDatabase.DatabaseError.staleExternalSource {
                    changedSources.append(identity)
                    changedInputs.appendRecord(identity)
                    return
                }
                fileInputs.appendRecord("\(identity)=\(row.digest)")
                var presentItemKeys: [String] = []
                // One byte scan over the whole file decides whether any item in
                // this keyword scope is present. A successful read with zero
                // matches is meaningful; unlike a missing/unavailable read it
                // can establish item absence in the write transaction.
                if Self.firstMatch(in: text[...], foldedKeywords) != nil {
                    for (idx, line) in text.split(
                        separator: "\n", omittingEmptySubsequences: false)
                        .enumerated()
                    where !line.isEmpty {
                        guard let snippet = Self.citationSnippet(
                            in: line, folded: foldedKeywords)
                        else { continue }
                        let occurrenceScope = NativeSHA256.hexDigest(Data(
                            "\(row.rootID)\n\(row.relativePath)\n\(sourceItemKeywordIdentity)".utf8))
                        let occurrence = sourceItemOccurrences[occurrenceScope, default: 0]
                        sourceItemOccurrences[occurrenceScope] = occurrence + 1
                        let itemKey = "scope-v2:\(sourceItemKeywordIdentity):\(occurrence)"
                        presentItemKeys.append(itemKey)
                        appendScored(Item(
                            itemID: identity, kind: "file", locator: identity,
                            lineNo: idx + 1, lineText: snippet.text,
                            sourceSHA256: row.digest,
                            rootID: row.rootID, relativePath: row.relativePath,
                            sourceItemKey: itemKey,
                            sourceItemKeyword: sourceItemKeywordJSON), score: snippet.score)
                    }
                }
                sourceItemScopes.append(.init(
                    rootID: row.rootID, relativePath: row.relativePath,
                    expectedDigest: row.digest,
                    keywordIdentity: sourceItemKeywordIdentity,
                    itemKeyword: sourceItemKeywordJSON,
                    presentItemKeys: presentItemKeys))
            }
        }

        // 已索引事实本体。is_search_indexed 覆盖结算载荷/摘要，以及它们所
        // 携带的同一份事实正文（见 migration v58）。按来源等级排序时这些
        // object 条目高于 chat 副本；identity 作用域之外不开放这条读口。
        //
        // 判断不走这条投影：投影里每一代 brief 都是一条独立对象，多词查询时
        // 会把现行判断挤出去。判断按 kind 单独取最新一条，见 projectNotesMatchingAny。
        markPhase("roots")
        try database.projectNotesMatchingAny(terms: keywords, limit: limit)
            .forEach { note in
                try Self.checkCancellation()
                let kind = note.kind.split(separator: "@").first.map(String.init)
                    ?? note.kind
                let locator = "note:\(kind):\(note.noteID)"
                guard !demand.excludeItemIDs.contains(locator) else { return }
                let lines = note.claim.split(
                    separator: "\n", omittingEmptySubsequences: false)
                let hits = Self.lineHits(
                    body: note.claim, lines: lines,
                    foldedKeywords: foldedKeywords, buckets: firstByteBuckets)
                var emitted = 0
                for (idx, line) in lines.enumerated() where !line.isEmpty {
                    guard emitted < 2, let byteHit = hits[idx] else { continue }
                    guard let snippet = Self.citationSnippet(
                        in: line, folded: foldedKeywords,
                        byteHit: byteHit)
                    else { continue }
                    emitted += 1
                    appendScored(Item(
                        itemID: "object:\(note.objectID)", kind: "note",
                        locator: locator, lineNo: idx + 1,
                        lineText: snippet.text, sourceSHA256: note.objectID),
                                 score: snippet.score)
                }
                // 命中的词跨行或落在超长行里时引用窗口取不到，判断本身仍要给
                // 出去：它是判断，不是可有可无的一条事实。
                if emitted == 0 {
                    let head = note.claim.split(separator: "\n")
                        .first.map(String.init) ?? note.claim
                    appendScored(Item(
                        itemID: "object:\(note.objectID)", kind: "note",
                        locator: locator, lineNo: 1,
                        lineText: String(head.prefix(240)),
                        sourceSHA256: note.objectID), score: 1)
                }
            }
        markPhase("notes")
        if demand.clientIdentityID == nil
            || demand.clientIdentityID == ESISDatabase.ownerNamespace {
            try database.forEachSearchableObjectRow(matchingAny: keywords) { row in
                try Self.checkCancellation()
                guard row.noteID == nil else { return }
                guard !demand.excludeItemIDs.contains("object:\(row.objectID)")
                else { return }
                candidatesExamined += 1
                // 项目判断（brief / contract / status …）也在这条投影里。它必须
                // 被当成判断引用：kind 说明这是判断而不是普通事实，locator 给
                // note_id 让人能 --open 回原文；已经被后来判断取代的那条不删，
                // 但标成 note-superseded，免得一段作废的判断被当成现值。
                let noteKind = row.noteKind.map {
                    $0.split(separator: "@").first.map(String.init) ?? $0
                }
                let itemKind = row.noteID == nil
                    ? "object"
                    : (row.noteSuperseded ? "note-superseded" : "note")
                let itemLocator = row.noteID.map {
                    "note:\(noteKind ?? "note"):\($0)"
                } ?? "object:\(row.objectID)"
                // 切行不是热点：实测 1.2k–1.5k 条候选（15 MB）的字素簇切行只占
                // ~0.1 s；同一个查询 9 s 里 8.9 s 是 SQL（见 v63 索引）。
                // 字节切行的改写试过，反而慢 0.9 s（多一次整段拷贝），已撤回。
                let lines = row.content.split(
                    separator: "\n", omittingEmptySubsequences: false)
                let hits = Self.lineHits(
                    body: row.content, lines: lines,
                    foldedKeywords: foldedKeywords, buckets: firstByteBuckets)
                for (idx, line) in lines.enumerated() where !line.isEmpty {
                    guard let byteHit = hits[idx] else { continue }
                    guard let snippet = Self.citationSnippet(
                        in: line, folded: foldedKeywords,
                        byteHit: byteHit)
                    else { continue }
                    appendScored(Item(
                        itemID: "object:\(row.objectID)", kind: itemKind,
                        locator: itemLocator,
                        lineNo: idx + 1, lineText: snippet.text,
                        sourceSHA256: row.objectID), score: snippet.score)
                }
            }
        }

        // Chat information: stored messages are entries in the same space. The
        // scope is represented by one watermark instead of one dependency per
        // row — the personal space holds thousands of committed rows, and a
        // per-row edge would append thousands of revisions on every new demand
        // while chat bytes themselves never change. The watermark still makes
        // a changed scope produce a different demand instead of a silent reuse.
        markPhase("objects")
        var chatScopeCount = 0
        if shouldReadChat {
            // Hash the complete eligible identity/digest scope one row at a time.
            // Session identifiers remain an array in the final structured basis;
            // they are never joined with a delimiter.
            try database.forEachChatScopeRow(sessionIDs: requestedChatSessionIDs) { row in
                try Self.checkCancellation()
                guard !demand.excludeItemIDs.contains(row.itemID) else { return }
                chatScopeCount += 1
                chatScopeInputs.appendRecord("\(row.itemID)=\(row.contentSHA256)")
            }

            // Candidate message bodies are materialized one at a time. The SQL
            // predicate is still only a prefilter; the byte-level scan decides
            // whether a line can be cited.
            try database.forEachChatIndexRow(
                sessionIDs: requestedChatSessionIDs, matchingAny: keywords)
            { row in
                try Self.checkCancellation()
                guard !demand.excludeItemIDs.contains(row.itemID) else { return }
                candidatesExamined += 1
                // 回声排除：本轮的提问自身已落成一条 chat；同题面的历史
                // 副本（同内容哈希）与同 request 的 ledger 行都不是事实。
                // 有本轮 session 时只排本 session 的同题面行——换一个 session
                // 检索旧会话的同题面记录仍是合法资料；owner 全域检索（无
                // session）才按题面全局排。
                let isEcho = row.contentSHA256 == questionSHA256
                    || echoMessageIDs.contains(row.messageID)
                if isEcho,
                   demand.sessionID == nil || row.sessionID == demand.sessionID {
                    echoExcluded += 1
                    return
                }
                guard NativeSHA256.hexDigest(Data(row.content.utf8)) == row.contentSHA256
                else {
                    // A candidate whose bytes disagree with its stored digest is
                    // not an ordinary non-match. Dropping it could preserve an
                    // old empty cache result when out-of-band bytes now contain
                    // the query but the scope watermark still carries the old hash.
                    throw ESISDatabase.DatabaseError.sourceChangedWhileBeingRead(
                        path: row.itemID)
                }
                // 只切命中的行（owner 2026-12-03）。此前先 `split` 出全部行再
                // 逐行扫：实测真实候选 42.5 MB / 121 万行，切行本身 1.17 s，
                // 而命中的只有 3%。行边界是 ASCII '\n'，边界处切字节永远是
                // 合法 UTF-8，所以命中行可以事后只切那一段。
                for (lineNo, line, byteHit) in Self.hitLines(
                    body: row.content, foldedKeywords: foldedKeywords,
                    buckets: firstByteBuckets) {
                    guard let snippet = Self.citationSnippet(
                        in: line, folded: foldedKeywords,
                        byteHit: byteHit)
                    else { continue }
                    appendScored(Item(
                        itemID: row.itemID, kind: "chat",
                        locator: "session:\(row.sessionID)#\(row.messageID)",
                        lineNo: lineNo, lineText: snippet.text,
                        sourceSHA256: row.contentSHA256), score: snippet.score)
                }
            }
        }

        // Turn digests: one line per round saying what the round was for. They
        // are an index over chat, so they follow the same switch: a caller that
        // asked for no chat does not get chat digests either. The cited bytes
        // stay the round's own text — the digest only decides that this round
        // is worth opening.
        markPhase("chat")
        if shouldReadChat {
            try database.forEachTurnDigestRow(
                matchingAny: keywords,
                sessionIDs: demand.clientIdentityID == nil ? nil : requestedChatSessionIDs) { row in
                try Self.checkCancellation()
                let identity = "turn:\(row.sessionID)/\(row.turnIndex)"
                guard !demand.excludeItemIDs.contains(identity) else { return }
                let digestSHA = NativeSHA256.hexDigest(Data(row.digest.utf8))
                turnInputs.appendRecord("\(identity)=\(digestSHA)")
                if Self.firstMatch(in: row.digest[...], foldedKeywords) != nil {
                    candidatesExamined += 1
                }
                guard let snippet = Self.citationSnippet(
                    in: row.digest[...], folded: foldedKeywords)
                else { return }
                appendScored(Item(
                    itemID: identity, kind: "turn",
                    locator: "session:\(row.sessionID)#t\(row.turnIndex)",
                    lineNo: 1, lineText: snippet.text,
                    sourceSHA256: digestSHA), score: snippet.score)
            }
        }

        // Settled conclusions: the distilled summary of a still-valid settlement
        // is information in its own right. This is how a later execution state
        // reuses an earlier result without re-reading the sources it came from;
        // invalidated or retrieval-only settlements are never citable here.
        // Every valid model-produced summary participates in the basis. Stream
        // without the legacy 200-row snapshot cap so an older matching conclusion
        // cannot disappear merely because newer summaries were added.
        // Provenance is one snapshot for the whole stream, not one upstream
        // closure + latest-event aggregation per summary: the affected set is
        // the exact complement of the per-summary check (contract anchor
        // testProvenanceAffectedSetMatchesPerSummaryCheck). The snapshot is
        // taken just before the stream; a source that changes while the stream
        // is read still surfaces through the demand's sourceRevisionChanged /
        // sourceChangedWhileBeingRead retries.
        markPhase("turns")
        let provenanceAffected = try database.provenanceMismatchAffectedSet()
        try database.forEachCitableSettlementSummary(
            sessionID: demand.sessionID, clientIdentityID: demand.clientIdentityID) { row in
            try Self.checkCancellation()
            let identity = "settlement:\(row.settlementID)"
            guard !demand.excludeItemIDs.contains(identity) else { return }
            // A summary whose provenance no longer matches the observed bytes
            // is dropped here rather than refused at the citation edge: this
            // demand's own commit invalidates it, so citing it would turn the
            // evaluation into a self-refusal and serve a stale line besides.
            guard !provenanceAffected.contains(row.settlementID) else { return }
            settlementInputs.appendRecord("\(identity)=\(row.summarySHA256)")
            if Self.firstMatch(in: row.summary[...], foldedKeywords) != nil {
                candidatesExamined += 1
            }
            guard let snippet = Self.citationSnippet(
                in: row.summary[...], folded: foldedKeywords)
            else { return }
            appendScored(Item(
                itemID: identity, kind: "settlement",
                locator: "settlement:\(row.settlementID)#summary",
                lineNo: 1, lineText: snippet.text,
                sourceSHA256: row.summarySHA256,
                derivationType: row.derivationType,
                sourceSettlementID: row.sourceSettlementID), score: snippet.score)
        }

        // Deterministic ranking: more distinct keywords first, then stable
        // identity order. The same inputs therefore always settle the same list.
        markPhase("settlements")
        scored.sort(by: outranks)
        let items = Array(scored.prefix(limit).map(\.item))
        let emptyReason = Self.emptyReason(
            hits: items, keywords: keywords,
            candidates: candidatesExamined, echoExcluded: echoExcluded)

        // Every component is represented as a JSON value, not interpolated into
        // a delimiter grammar. The stream digests below are independently
        // length-prefixed, so a newline or separator inside a path/session ID
        // cannot repartition two different source inventories into the same basis.
        // 已索引事实对象（is_search_indexed）不进 basis：它是结算/聊天/文件
        // 这些已计入来源的派生投影，把它折进身份会让「一次纯检索侧改动」
        // 本身改变 demand 哈希（L65：结算写入后精确重复不再可复用）。
        let chatScopeMode: String
        if !demand.includeChat {
            chatScopeMode = "disabled"
        } else if demand.clientIdentityID != nil {
            chatScopeMode = chatScopeIsIdentityWide ? "identity-wide" : "explicit-sessions"
        } else {
            chatScopeMode = requestedChatSessionIDs.isEmpty ? "legacy-all" : "explicit-sessions"
        }
        let canonicalObject: [String: Any] = [
            "schema": "simigo.information-demand/basis-v9",
            // 求值器身份也是 basis。v3 结果格式上线时没动 basis，旧行（v2 载荷）
            // 与同一 id 的新求值对不上，`cachedResolution` 每次只能判「缓存与
            // 当前求值不一致」——那一窗每一轮都降级、永远拿不到上下文，旧包
            // 上更直接是 503。把 result/ranking 两个版本折进 id 之后，算法一
            // 变就是新 id，旧行自然不再被读到，不需要谁来判它「过期」。
            "evaluator": [
                "result": Self.resultSchema,
                "ranking": Self.rankingSchema,
            ],
            "query": query,
            "request_identity": requestIdentity,
            "continuity_id": demand.continuityID ?? "",
            "client_identity_id": demand.clientIdentityID ?? "",
            "limit": limit,
            "root_scope": [
                "included": demand.includeRoots,
                "all_roots": demand.includeRoots && requestedRootIDs.isEmpty,
                "root_ids": requestedRootIDs,
            ],
            "keywords": keywords.sorted(),
            "file_inputs": [
                "count": fileInputs.count,
                "sha256": fileInputs.finalizeHex(),
            ],
            "chat_scope": [
                "included": demand.includeChat,
                "mode": chatScopeMode,
                // Identity-wide means all sessions owned by client_identity_id;
                // concrete session IDs are represented by the content watermark,
                // not by a volatile list of session IDs.
                "session_ids": demand.includeChat && !chatScopeIsIdentityWide
                    ? requestedChatSessionIDs : [],
                "count": shouldReadChat ? chatScopeCount : 0,
                "sha256": chatScopeInputs.finalizeHex(),
            ],
            "turn_inputs": [
                "count": turnInputs.count,
                "sha256": turnInputs.finalizeHex(),
            ],
            "settlement_inputs": [
                "count": settlementInputs.count,
                "sha256": settlementInputs.finalizeHex(),
            ],
            "changed_inputs": [
                "count": changedInputs.count,
                "sha256": changedInputs.finalizeHex(),
            ],
        ]
        let canonicalData = try JSONSerialization.data(
            withJSONObject: canonicalObject,
            options: [.sortedKeys, .withoutEscapingSlashes])
        let demandID = NativeSHA256.hexDigest(canonicalData)

        // The cache is consulted only now, because `demandID` is derived from
        // what the evaluation read (`inputs`, `stale`). A hit therefore saves
        // the payload encode and the write, never the reads. By this point the
        // settled file bodies have been opened and digest-verified, the
        // candidate chat messages have been read and re-hashed against their
        // stored digest, and the turn digests and citable settlement summaries
        // have been read; the chat scope was measured on identity plus stored
        // digest, without opening the message bodies. Checking the cache earlier
        // would need a second, coarser key that cannot see content changes.
        try Self.checkCancellation()
        if let cached = try cachedResolution(
            demandID: demandID, stateID: demand.stateID, sessionID: demand.sessionID,
            continuityID: demand.continuityID, clientIdentityID: demand.clientIdentityID,
            query: query, items: items,
            unavailableSourceIDs: unavailableSources.sorted(),
            changedSourceIDs: changedSources.sorted(),
            includeChat: demand.includeChat, unindexedTerms: unindexedTerms,
            emptyReason: emptyReason, candidatesExamined: candidatesExamined,
            echoExcluded: echoExcluded) {
            return cached
        }

        let evaluatedAt = Self.utcStamp(Date())
        let payload = try JSONEncoder.sorted.encode(StoredResult(
            schema: Self.resultSchema, rankingSchema: Self.rankingSchema,
            query: query, inputDigest: demandID,
            hitCount: items.count, items: items, staleItemIDs: [],
            includeChat: demand.includeChat, evaluatedAtUTC: evaluatedAt,
            unindexedTerms: unindexedTerms, emptyReason: emptyReason,
            candidatesExamined: candidatesExamined, echoExcluded: echoExcluded))

        // Only a source that can change in place gets a binding. A demand
        // resolved from chat turns or from the collection bridge has nothing to
        // bind, and that absence is a property of the source, not a gap in the
        // evidence: chat rows are append-only and enter the basis through the
        // scope watermark, so a changed conversation produces a different demand
        // instead of a stale one. An information result and its settlement are
        // therefore independent of where they came from; identity is a separate
        // question, asked only where the artefact is model-specific.
        var sourceBindings: [ESISDatabase.SourceBinding] = []
        var boundLegacySources = Set<String>()
        for hit in items where hit.kind == "file" {
            guard let sourceRoot = hit.rootID, let sourcePath = hit.relativePath else {
                throw ESISDatabase.DatabaseError.sql(
                    "information-loop: file hit without a locator: \(hit.itemID)")
            }
            if let itemKey = hit.sourceItemKey,
               let itemKeyword = hit.sourceItemKeyword {
                // One binding per actual snippet delivered to the model. The
                // whole-file digest remains a commit-time race check only.
                sourceBindings.append(.init(
                    rootID: sourceRoot, relativePath: sourcePath,
                    binding: "source-item", expectedDigest: hit.sourceSHA256,
                    itemKey: itemKey, itemKeyword: itemKeyword,
                    itemContent: hit.lineText,
                    itemLocator: "\(hit.locator)#line:\(hit.lineNo)"))
            } else {
                // Older cached results have no item key. Keep their former
                // one-binding-per-file semantics rather than inventing identity.
                guard boundLegacySources.insert("\(sourceRoot)/\(sourcePath)").inserted
                else { continue }
                sourceBindings.append(.init(
                    rootID: sourceRoot, relativePath: sourcePath,
                    binding: "content", expectedDigest: hit.sourceSHA256))
            }
        }

        // A cited settlement is a dependency, not a source: it carries no bytes
        // to bind, but if the cited result stops being eligible then this answer
        // no longer follows from it. Without the edge a settlement-to-settlement
        // citation is invisible to the invalidation closure.
        var citedSettlements: [String] = []
        var seenCitations = Set<String>()
        for hit in items where hit.kind == "settlement" {
            // `sourceSettlementID` is only set for derived consumptions; a plain
            // summary leaves it empty, and an empty string would otherwise stop
            // the fallback below from ever running.
            let declared = hit.sourceSettlementID?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let cited = (declared?.isEmpty == false)
                ? declared!
                : String(hit.itemID.dropFirst("settlement:".count))
            guard !cited.isEmpty, seenCitations.insert(cited).inserted else { continue }
            citedSettlements.append(cited)
        }

        // One transaction records the result, every source binding and every
        // citation edge, re-verifying each source revision and each upstream
        // settlement under the same write lock. Splitting these three writes
        // left a window where a source update could invalidate an empty closure
        // and the bindings would land behind it.
        let commit: ESISDatabase.InformationRetrievalCommit
        markPhase("bindings")
        do {
            try Self.checkCancellation()
            commit = try database.recordInformationRetrieval(
                .init(
                    demandID: demandID, stateID: demand.stateID,
                    sessionID: demand.sessionID, continuityID: demand.continuityID,
                    clientIdentityID: demand.clientIdentityID,
                    requestIdentity: requestIdentity,
                    retainingDemandID: demand.retainingDemandID,
                    query: query,
                    rootIDs: demand.rootIDs, includeChat: demand.includeChat,
                    inputDigest: demandID, payload: payload,
                    hitCount: items.count, itemIDs: items.map(\.itemID),
                    inputs: [],
                    sourceBindings: sourceBindings,
                    sourceItemScopes: sourceItemScopes,
                    citedSettlements: citedSettlements))
        } catch let error as ESISDatabase.InformationDemandError {
            func cachedIfStillCurrent() throws -> Resolution? {
                try cachedResolution(
                    demandID: demandID, stateID: demand.stateID,
                    sessionID: demand.sessionID, continuityID: demand.continuityID,
                    clientIdentityID: demand.clientIdentityID,
                    query: query, items: items,
                    unavailableSourceIDs: unavailableSources.sorted(),
                    changedSourceIDs: changedSources.sorted(),
                    includeChat: demand.includeChat,
                    unindexedTerms: unindexedTerms,
                    emptyReason: emptyReason,
                    candidatesExamined: candidatesExamined,
                    echoExcluded: echoExcluded)
            }
            switch error {
            case .retrievalPayloadConflict:
                // Two identical resolves can race after both miss the cache.
                // The writer refuses to replace the stable demand identity; a
                // loser may reuse the winner only when the stored result
                // matches its own current evaluation field by field.
                guard let cached = try cachedIfStillCurrent() else { throw error }
                return cached
            case .invalidTransition(_, let from, _) where from == "ADVANCED":
                // A demand advanced by an earlier answer stays resolvable: the
                // retrieval settlement is immutable and another answer may
                // advance from the same parent. Reuse it only when the current
                // evaluation still matches; otherwise surface the refusal.
                if let cached = try cachedIfStillCurrent() { return cached }
                throw error
            default:
                throw error
            }
        }

        markPhase("settle")
        return Resolution(
            demandID: demandID, stateID: demand.stateID, reused: false,
            hits: items, inputDigest: demandID,
            resultSHA256: commit.resultSHA256,
            retrievalSettlementID: commit.retrievalSettlementID,
            itemIDs: items.map(\.itemID),
            unavailableSourceIDs: unavailableSources.sorted(),
            changedSourceIDs: changedSources.sorted(),
            unindexedTerms: unindexedTerms,
            emptyReason: emptyReason,
            candidatesExamined: candidatesExamined,
            echoExcluded: echoExcluded)
    }

    /// The cache is only usable while it still stands for *this* evaluation.
    ///
    /// A demand id is a hash of the query basis, and the basis does not observe
    /// every way a stored result can stop being the truth — chat content can be
    /// rewritten out of band while the scope watermark stays put. Reusing on the
    /// id alone therefore answers with a result the current evaluation does not
    /// produce. The row is immutable by design (its settlement has dependants),
    /// so a divergence cannot be repaired here: it is refused, and the caller
    /// never receives the older answer.
    private func cachedResolution(
        demandID: String,
        stateID: String?,
        sessionID: String?,
        continuityID: String?,
        clientIdentityID: String?,
        query: String,
        items: [Item],
        unavailableSourceIDs: [String],
        changedSourceIDs: [String],
        includeChat: Bool,
        unindexedTerms: [String],
        emptyReason: String?,
        candidatesExamined: Int,
        echoExcluded: Int
    ) throws -> Resolution? {
        guard let row = try database.informationDemand(demandID: demandID),
              row.state == "RESOLVED" || row.state == "ADVANCED" else {
            return nil
        }
        // A row in a settled state whose payload is unreadable is not a cache
        // miss. The payload read joins `settlement_current_validity`, so it goes
        // nil both when nothing was ever settled under this id and when the
        // settlement was published and then invalidated — and invalidation does
        // not walk `information_demands.state` back from RESOLVED/ADVANCED.
        // Neither case can be settled again: the id is immutable, so the write
        // would refuse with the same error after the result had been encoded.
        // Raise it here instead, and never describe an invalidated settlement as
        // one that never existed. This does NOT avoid the evaluation: it runs
        // before this function is reached (see the note at the call site).
        guard let stored = try database.informationRetrievalPayload(demandID: demandID) else {
            if let settlementID = row.retrievalSettlementID {
                throw ESISDatabase.InformationDemandError.retrievalSettlementUnavailable(
                    settlementID)
            }
            // An advancement-only row (settlement consumption) has no retrieval
            // settlement at all; its state already forbids reopening it.
            throw ESISDatabase.InformationDemandError.invalidTransition(
                demandID: demandID, from: row.state, to: "RESOLVED")
        }
        guard row.query == query,
              row.continuityID == continuityID,
              row.clientIdentityID == clientIdentityID,
              clientIdentityID != nil || continuityID != nil || row.sessionID == sessionID,
              row.inputDigest == demandID,
              row.retrievalSettlementID == "is-retrieval:\(demandID)" else {
            throw ESISDatabase.DatabaseError.sql(
                "information-loop: cached demand metadata diverges for \(demandID)")
        }
        guard let decoded = try? JSONDecoder().decode(StoredResult.self, from: stored),
              decoded.schema == Self.resultSchema,
              decoded.inputDigest == demandID,
              decoded.query == query,
              decoded.staleItemIDs.isEmpty,
              decoded.includeChat == includeChat,
              (decoded.unindexedTerms ?? unindexedTerms) == unindexedTerms else {
            throw ESISDatabase.DatabaseError.sql(
                "information-loop: cached retrieval result diverges from current"
                    + " evaluation for demand \(demandID)")
        }
        guard Self.cachedRankingMatches(
            storedRankingSchema: decoded.rankingSchema,
            stored: decoded.items, evaluated: items),
            decoded.hitCount == decoded.items.count else {
            throw ESISDatabase.DatabaseError.sql(
                "information-loop: cached retrieval result diverges from current"
                    + " evaluation for demand \(demandID)")
        }
        return Resolution(
            demandID: demandID, stateID: stateID, reused: true,
            hits: decoded.items,
            inputDigest: demandID,
            resultSHA256: NativeSHA256.hexDigest(stored),
            retrievalSettlementID: row.retrievalSettlementID ?? "",
            itemIDs: decoded.items.map(\.itemID),
            unavailableSourceIDs: unavailableSourceIDs,
            changedSourceIDs: changedSourceIDs,
            unindexedTerms: decoded.unindexedTerms ?? unindexedTerms,
            emptyReason: decoded.emptyReason ?? emptyReason,
            candidatesExamined: decoded.candidatesExamined ?? candidatesExamined,
            echoExcluded: decoded.echoExcluded ?? echoExcluded)
    }

    /// A bounded, citable context block. Only verified line fragments are
    /// injected; source digests stay in the IS, not in the prompt.
    public func contextBlock(_ resolution: Resolution, maxCharacters: Int = 4000) -> String {
        guard !resolution.hits.isEmpty, maxCharacters > 0 else { return "" }
        var lines = [
            "[Information Space]",
            "已结算并逐条校验摘要的来源片段"
                + "（file = 注册目录定位符，object = 已索引事实本体，"
                + "chat = 已落库会话，settlement = 已结算结论）:",
        ]
        for hit in resolution.hits {
            let provenance = hit.derivationType == "DERIVED_CONSUMPTION"
                ? " [derived:"
                    + (hit.sourceSettlementID.map { "settlement:\($0)" } ?? "unknown")
                    + "]"
                : ""
            let line = "- \(hit.itemID)\(provenance):\(hit.lineNo): \(hit.lineText)"
            if lines.joined(separator: "\n").count + line.count > maxCharacters { break }
            lines.append(line)
        }
        return lines.count > 2 ? lines.joined(separator: "\n") : ""
    }

    // MARK: - Answer reuse gate

    public struct ReusableAnswer: Equatable, Sendable {
        public let text: String
        public let settlementID: String
        public let demandID: String
        public let sourceStateID: String
        public let sessionID: String
        public let query: String
    }

    /// A demand is never information about itself. Exclude this question's own
    /// footprint in this session — every answered settlement summary, every
    /// matching user question row, and the assistant output produced under it —
    /// WHETHER OR NOT the turn was answered. Other sessions remain in the
    /// watermark, so genuine new information still moves the demand.
    ///
    /// The unanswered case is the tool loop: each continuation leg commits its
    /// question and narration without settling. If those rows re-entered the
    /// demand's own retrieval, every leg's candidate would drift, the frozen
    /// block would refresh, and the KV prefix would cold-prefill (measured
    /// accept11: frozenRefresh=1 per leg, commonPrefix 681B, ttft 2.4-3.1s).
    /// Excluding the self-reference keeps the candidate byte-stable across legs
    /// while the reuse gate still reads the current demand (#7 freshness).
    public func answerReuseExclusions(sessionID: String, query: String) throws -> Set<String> {
        let answered = try database.answeredDemands(sessionID: sessionID, query: query)
        var excluded = Set(answered.map { "settlement:\($0.answerSettlementID)" })
        // Fail-closed integrity: an answered demand whose receipt is missing,
        // bound to another state, or carries no answer content must surface as a
        // persistence error, never silently re-enter chat rows.
        for row in answered {
            guard let receipt = try database.settlementReceipt(row.answerSettlementID) else {
                throw ESISDatabase.DatabaseError.sql(
                    "answerReuseExclusions: answered demand references a missing settlement receipt")
            }
            guard receipt.stateID == row.stateID else {
                throw ESISDatabase.DatabaseError.sql(
                    "answerReuseExclusions: demand \(row.demandID) and settlement are bound to different states")
            }
            let value = try JSONSerialization.jsonObject(with: receipt.payload)
            guard let object = value as? [String: Any],
                  let content = object["content"] as? String,
                  !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ESISDatabase.DatabaseError.sql(
                    "answerReuseExclusions: settlement receipt has no non-empty answer content")
            }
        }

        // This session's conversation is already present in the model input.
        // Re-injecting any of its prior turns as external IS fragments creates
        // a self-retrieval loop: old Q&A and turn digests accumulate in later
        // prompts, can frame a new question as already answered, and make the
        // demand/KV prefix drift. Exclude the complete injecting-session
        // footprint; other sessions remain eligible and still move freshness.
        for row in try database.chatIndexRows(sessionIDs: [sessionID]) {
            excluded.insert(row.itemID)
        }
        // 这些消息的正文在检索投影里也是一条 object 候选；只排 chat 行会让
        // 同一段回答换一个身份（object:）重新注入。
        for objectID in try database.chatContentObjectIDs() {
            excluded.insert("object:\(objectID)")
        }
        try database.forEachTurnDigestRow(matchingAny: nil, sessionIDs: [sessionID]) { row in
            excluded.insert("turn:\(row.sessionID)/\(row.turnIndex)")
        }
        return excluded
    }
    /// Fail-closed gate for serving a turn without a model call. Every condition
    /// is required; any miss returns nil, which means "generate", never a
    /// best-effort answer:
    /// 1. this exact question was already ANSWERED in this information scope;
    /// 2. the answering settlement is still `valid`;
    /// 3. the retrieval settlement behind that demand is still `valid` — the
    ///    answer row carries no file edges of its own, so this dependency check
    ///    is what catches a source that moved since the answer was settled;
    ///
    /// Producer identity is deliberately NOT one of them. A settled answer is a
    /// semantic result, and the standing ruling (P2 §5.32) puts identity outside
    /// the universal admission condition: `producer.*` bindings are provenance,
    /// recorded for audit, and compared only when a task explicitly declares
    /// identity as a semantic dependency. Serving settled text to a different —
    /// or unnamed — engine is therefore allowed; the consuming model is recorded
    /// on the reuse row itself. `identity` stays in the signature because callers
    /// still carry it, not because this path consults it.
    public func reusableAnswer(
        sessionID: String,
        query: String,
        expectedDemandID: String? = nil,
        identity: SettlementIdentityBinding.Identity
    ) throws -> ReusableAnswer? {
        // A historical answer is reusable only for the exact demand resolved
        // for this turn. Callers without a current resolution fail closed.
        guard let expectedDemandID, !expectedDemandID.isEmpty,
              let answered = try database.answeredDemand(
                sessionID: sessionID, query: query),
              answered.demandID == expectedDemandID
        else { return nil }
        // Persistence failures are not cache misses. Surface them to the
        // transport so it can refuse the request rather than silently generate.
        guard let receipt = try database.settlementReceipt(answered.answerSettlementID),
              receipt.validity == "valid" else { return nil }
        guard receipt.stateID == answered.stateID else {
            throw ESISDatabase.DatabaseError.sql(
                "reusableAnswer: demand \(answered.demandID) and settlement are bound to different states")
        }
        if let retrievalID = answered.retrievalSettlementID, !retrievalID.isEmpty {
            guard let retrieval = try database.settlementReceipt(retrievalID),
                  retrieval.validity == "valid" else { return nil }
        }
        guard let object = try? JSONSerialization.jsonObject(with: receipt.payload)
                as? [String: Any],
              let content = object["content"] as? String,
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return ReusableAnswer(
            text: content, settlementID: answered.answerSettlementID,
            demandID: answered.demandID, sourceStateID: answered.stateID,
            sessionID: sessionID, query: query)
    }

    /// Settlement binds to the demand whose Information-Space bytes were
    /// rendered into the model input. A retry of the SAME question in the SAME
    /// request can supersede that demand while the answer is still generating
    /// (the retry's retrieval commits a newer RESOLVED demand and marks the old
    /// one SUPERSEDED); the rendered demand then refuses to advance and the
    /// whole answer is discarded. When the current candidate is still RESOLVED
    /// and its retrieval content basis is byte-identical (`resultSHA256` match),
    /// re-bind the advancement to it: the answer's information basis is
    /// unchanged, only the demand row moved. Every divergence — candidate
    /// absent, also superseded, or a different result basis — fails closed to
    /// the rendered demand, preserving the historical reject. This mirrors the
    /// reuse gate's rule that freshness reads the current candidate, not the
    /// frozen snapshot (see `reusableAnswer`).
    public func settlementResolution(
        rendered: Resolution, candidate: Resolution?
    ) throws -> (resolution: Resolution, rebound: Bool) {
        guard !rendered.demandID.isEmpty, !rendered.retrievalSettlementID.isEmpty,
              let candidate, !candidate.demandID.isEmpty,
              candidate.demandID != rendered.demandID,
              !rendered.resultSHA256.isEmpty,
              candidate.resultSHA256 == rendered.resultSHA256
        else { return (rendered, false) }
        guard try database.informationDemand(demandID: rendered.demandID)?.state == "SUPERSEDED",
              try database.informationDemand(demandID: candidate.demandID)?.state == "RESOLVED"
        else { return (rendered, false) }
        return (candidate, true)
    }

    // MARK: - Query terms

    /// The question carried inside an agent request.
    ///
    /// Agent clients prepend their own envelope to the user turn — skills list,
    /// memory index, date — inside tagged blocks. Measured 2026-10-29 on a real
    /// managed request: the trailing user message was 16,276 bytes, the actual
    /// question was its last line, and term extraction read the envelope's first
    /// 12 tokens ("system", "reminder", "following", "skills", …). The top-30
    /// hits were greeting settlements and LUA sources; the question's own
    /// subject never contributed a term. The envelope is not information: it
    /// repeats on every turn of every session.
    ///
    /// Removal is by block, not by position, so a client that appends its
    /// envelope after the question is handled the same way. An unclosed block
    /// drops its tail, which is what the observed envelope does when truncated.
    public static func retrievalQuery(from text: String) -> String {
        let stripped = envelopeStripped(text)
        return stripped.isEmpty
            ? text.trimmingCharacters(in: .whitespacesAndNewlines) : stripped
    }

    /// The question left after stripping client envelope blocks, with NO fallback.
    /// Empty means the message is pure envelope — a tool-loop continuation reminder
    /// (system-reminder / user_info / environment_context), not an information need.
    /// Callers use this to retarget a continuation back to the genuine question
    /// instead of fabricating a demand from the envelope.
    /// See docs/decisions/ADR_IS_RENDERING_KV_DECOUPLING_20261121.md.
    public static func envelopeStripped(_ text: String) -> String {
        var out = text
        for tag in ["system-reminder", "user_info", "environment_context"] {
            out = removingBlock(tag: tag, from: out)
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func removingBlock(tag: String, from text: String) -> String {
        var out = text
        while let open = out.range(of: "<\(tag)", options: .caseInsensitive) {
            guard
                let close = out.range(
                    of: "</\(tag)>", options: .caseInsensitive,
                    range: open.lowerBound..<out.endIndex)
            else {
                out.removeSubrange(open.lowerBound..<out.endIndex)
                break
            }
            out.removeSubrange(open.lowerBound..<close.upperBound)
        }
        return out
    }

    /// Terms used for line matching. A whole user question rarely appears
    /// verbatim in a document, so ASCII tokens are kept and CJK runs are
    /// expanded into overlapping bigrams. Ranking uses the number of distinct
    /// terms a line contains, which stays deterministic for settlement.
    ///
    /// The question sits at the END of a client envelope (measured 2026-10-29:
    /// a 16,276-byte user turn, the question on its last line), so terms are
    /// taken from the tail first. A wrapper that survives `retrievalQuery` then
    /// cannot own the term list. Ordering only decides which terms survive the
    /// limit — the canonical demand string sorts them, so settlement stays
    /// deterministic.
    static func keywords(in query: String, limit: Int = 12) -> [String] {
        let stop: Set<String> = [
            "什么", "是什", "怎么", "如何", "为什", "哪些", "多少", "是否",
            "可以", "我们", "这个", "那个", "请问", "以及", "然后", "就是",
            "the", "and", "for", "what", "how", "is", "are", "with",
        ]
        var identifiers: [String] = []
        var bigrams: [String] = []
        func accept(_ value: String) -> Bool {
            !value.isEmpty && !stop.contains(value)
                && !identifiers.contains(value) && !bigrams.contains(value)
        }
        // Terms break on punctuation, except the three separators that make a
        // written identifier one word: `ES-IS`, `PAPER_V1`, `a/b`. Splitting on
        // them used to turn `ES-IS` into `es` and `is`, and `is` matched most
        // English in the space — a six-term demand over the live space dragged
        // 38.8 MB of chat into the line scan and cost 12.7 s, with 130k lines
        // reaching the snippet builder (measured 2026-11-10). The same term set
        // over the same query keeps 7.0 MB.
        var separators = CharacterSet.whitespacesAndNewlines
        separators.formUnion(.punctuationCharacters)
        separators.remove(charactersIn: "-_/")
        for part in query.lowercased()
            .components(separatedBy: separators)
            .reversed()
        where !part.isEmpty {
            let chars = Array(part)
            if part.unicodeScalars.allSatisfy({ $0.isASCII }) || chars.count <= 2 {
                if chars.count >= 2, accept(part) { identifiers.append(part) }
            } else {
                // 长中文提问从尾部倒序取词，2 字滑窗很容易把 12 个额度占满，
                // 把 "Item 007 segment" 这样的标识符挤出去（L65 实测：整句
                // 问话里事实条目进不了候选）。标识符/英文词先占额度，滑窗兜底。
                if accept(part) { bigrams.append(part) }
                var start = 0
                while start + 2 <= chars.count,
                      identifiers.count + bigrams.count < limit {
                    let pair = String(chars[start..<(start + 2)])
                    if accept(pair) { bigrams.append(pair) }
                    start += 1
                }
            }
        }
        let out = identifiers + bigrams
        if out.isEmpty, !query.isEmpty {
            return [query.trimmingCharacters(in: .whitespacesAndNewlines)]
        }
        return Array(out.prefix(limit))
    }

    /// 事实正文优先于结算结论，结论优先于会话摘要。否定性结算及其
    /// v58 事实正文投影排在肯定性事实之后，但**仍在** turn/chat 之上：
    /// 「确实没有」本身是权威结论，把它压到会话回声之下会让正确答案
    /// 沉底——那是本条要治的病，不是治法。
    private static func sourceTier(_ item: Item) -> Int {
        if (item.kind == "settlement" || item.kind == "object"),
           isNegativeFinding(item.lineText) {
            return 2
        }
        switch item.kind {
        // 判断是「这个项目已经定下的事」，排在任何一条原始事实之前。
        case "note", "note-superseded": return -1
        case "object", "file": return 0
        case "settlement": return 1
        case "turn": return 3
        default: return 4
        }
    }

    private static func isNegativeFinding(_ text: String) -> Bool {
        let folded = text.lowercased()
        return ["未提供", "未找到", "无法确认", "未在注入资料中给出", "没有给出"]
            .contains { folded.contains($0) }
    }

    // Ranking versions may change top-K membership; older immutable results stay authoritative.
    static func cachedRankingMatches(
        storedRankingSchema: String?, stored: [Item], evaluated: [Item]
    ) -> Bool {
        storedRankingSchema != Self.rankingSchema || stored == evaluated
    }

    /// 0 命中的可解释原因。空字符串表示有命中（或没有失败）。
    /// - no_query_terms：查询没有留下可用词。
    /// - all_candidates_were_echoes：命中的候选全部是本轮提问自身的 chat 回声。
    /// - no_index：作用域里没有任何可检索来源/候选。
    /// - below_score_threshold：有候选，但没有一行通过引用窗口（分数不足）。
    static func emptyReason(
        hits: [Item], keywords: [String], candidates: Int, echoExcluded: Int
    ) -> String? {
        guard hits.isEmpty else { return nil }
        guard !keywords.isEmpty else { return "no_query_terms" }
        if candidates > 0, candidates == echoExcluded {
            return "all_candidates_were_echoes"
        }
        if candidates == 0 { return "no_index" }
        return "below_score_threshold"
    }

    /// ASCII-only case fold over raw UTF-8 bytes. Byte folding never inserts or
    /// removes a byte, so a match found here has the same offsets as the text
    /// the citation is sliced from.
    @inline(__always)
    private static func foldedASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? byte &+ 0x20 : byte
    }

    /// Byte offset of the earliest position where any keyword can match, or nil
    /// when the line mentions none. This is the only scan a line pays before the
    /// citation is built: 806k chat lines over 38 MB cost 0.9 s here and 36 s
    /// when the same question is asked of ICU per line (measured 2026-11-09).
    ///
    /// Boundary: this folds ASCII case and nothing else. A non-ASCII character
    /// that case-folds onto an ASCII letter (Kelvin sign onto `k`, long s onto
    /// `s`) is not found here, so a line whose only match would be such a
    /// character yields no citation. The failure mode is a missing citation,
    /// never a fabricated one.
    private static func firstMatch(in line: Substring, _ foldedKeywords: [[UInt8]]) -> Int? {
        line.utf8.withContiguousStorageIfAvailable {
            Self.firstMatch($0, foldedKeywords)
        } ?? Self.firstMatch(Array(line.utf8), foldedKeywords)
    }

    /// The byte scan itself. `C.Index == Int` keeps the inner arithmetic free of
    /// collection index overhead on both the contiguous view and the fallback.
    private static func firstMatch<C: RandomAccessCollection>(
        _ bytes: C, _ foldedKeywords: [[UInt8]]
    ) -> Int? where C.Element == UInt8, C.Index == Int {
        let start = bytes.startIndex
        var best: Int?
        for keyword in foldedKeywords {
            guard let first = keyword.first, keyword.count <= bytes.count else { continue }
            let last = start + bytes.count - keyword.count
            var cursor = start
            while cursor <= last {
                // Already have an earlier match: nothing to the right can win.
                if let best, cursor >= best { break }
                if Self.foldedASCII(bytes[cursor]) == first {
                    var probe = cursor + 1
                    var matched = 1
                    while matched < keyword.count,
                        Self.foldedASCII(bytes[probe]) == keyword[matched] {
                        probe += 1
                        matched += 1
                    }
                    if matched == keyword.count {
                        best = cursor
                        break
                    }
                }
                cursor += 1
            }
        }
        return best
    }

    /// The same scan over the contiguous buffer, indexing `baseAddress` directly.
    ///
    /// Why this is not just the generic overload: `bytes[i]` on a generic
    /// `RandomAccessCollection` is a `subscript.read` accessor dispatched through
    /// the protocol witness table, and that accessor allocates a yield buffer per
    /// element. Sampled 2026-12-02 with a settled-file basis of 40 MB: `resolve`
    /// cost 19.7 s per turn, `resolve` retried to ~39 s, and the profile was
    /// dominated by `_xzm_xzone_malloc_tiny` / `_xzm_free_main` under
    /// `Collection.subscript.read`. The byte semantics below are identical to the
    /// generic form — same folding, same earliest-offset rule, same nil on miss.
    private static func firstMatch(
        _ bytes: UnsafeBufferPointer<UInt8>, _ foldedKeywords: [[UInt8]]
    ) -> Int? {
        guard let base = bytes.baseAddress else { return nil }
        let count = bytes.count
        var best: Int?
        for keyword in foldedKeywords {
            guard let first = keyword.first, keyword.count <= count else { continue }
            let last = count - keyword.count
            var cursor = 0
            while cursor <= last {
                if let best, cursor >= best { break }
                if Self.foldedASCII(base[cursor]) == first {
                    var matched = 1
                    while matched < keyword.count,
                        Self.foldedASCII(base[cursor + matched]) == keyword[matched] {
                        matched += 1
                    }
                    if matched == keyword.count {
                        best = cursor
                        break
                    }
                }
                cursor += 1
            }
        }
        return best
    }

    /// 只切命中的行：行边界从一次二进制走查里取得，未命中的行不产生 Substring。
    ///
    /// `lineHits` 要求调用方先 `split` 出全部行——实测真实候选 42.5 MB /
    /// 121 万行时，切行 1.17 s，命中 3%。行边界是 ASCII '\n'，边界处切字节
    /// 永远是合法 UTF-8，所以只切命中那几段就够了。编号与 `split` 口径一致
    /// （空行也占号），命中位置同样是行内最早的匹配。
    static func hitLines(
        body: String, foldedKeywords: [[UInt8]], buckets: [[Int]]
    ) -> [(lineNo: Int, line: Substring, hit: Int)] {
        guard !foldedKeywords.isEmpty else { return [] }
        var out: [(lineNo: Int, line: Substring, hit: Int)] = []
        body.utf8.withContiguousStorageIfAvailable { buffer in
            guard let base = buffer.baseAddress else { return }
            let n = buffer.count
            // 第一遍：行尾字节偏移（不含 '\n'）。
            var ends: [Int] = []
            ends.reserveCapacity(n / 40 + 1)
            var i = 0
            while i < n {
                // `\r\n` 是 Swift 的一个 Character，`split(separator: "\n")`
                // 不会在它中间断开（InformationLoopTests 的 CRLF 用例钉住
                // 了这一点）。行边界只认前面不是 '\r' 的 '\n'。
                if base[i] == 10, i == 0 || base[i - 1] != 13 {
                    ends.append(i)
                }
                i += 1
            }
            ends.append(n)
            // 第二遍：每行第一次命中就停，只切这一行。
            var lineStart = 0
            for (lineIdx, lineEnd) in ends.enumerated() {
                var hit: Int? = nil
                var offset = lineStart
                while offset < lineEnd, hit == nil {
                    for ki in buckets[Int(foldedASCII(base[offset]))] {
                        let kw = foldedKeywords[ki]
                        guard offset + kw.count <= lineEnd else { continue }
                        var matched = 1
                        while matched < kw.count,
                            foldedASCII(base[offset + matched]) == kw[matched] {
                            matched += 1
                        }
                        if matched == kw.count {
                            hit = offset - lineStart
                            break
                        }
                    }
                    offset += 1
                }
                if let hit, lineEnd > lineStart {
                    let text = String(
                        decoding: UnsafeBufferPointer(
                            start: base + lineStart, count: lineEnd - lineStart),
                        as: UTF8.self)
                    out.append((lineIdx + 1, Substring(text), hit))
                }
                lineStart = lineEnd + 1
            }
        }
        return out
    }

    /// One byte walk over the whole body replaces a `firstMatch` call per line.
    /// Measured on the live space: 786k candidate lines, only 1.2% mention any
    /// keyword — the other 98.8% should pay nothing. Line byte ranges come from
    /// the same `split` output the citation loop iterates, so CRLF grapheme
    /// clusters (which `split(separator: "\n")` keeps inside a line) and empty
    /// lines keep their exact numbering. A keyword that would cross a line
    /// boundary is rejected here exactly as a per-line scan would never see it;
    /// this matters for the fallback whole-query term, which can contain
    /// newlines. Returns line index → earliest match byte offset within line.
    private static func lineHits(
        body: String, lines: [Substring], foldedKeywords: [[UInt8]],
        buckets: [[Int]]
    ) -> [Int: Int] {
        var hits: [Int: Int] = [:]
        guard !foldedKeywords.isEmpty, !lines.isEmpty else { return hits }
        var lineEnds = [Int]()
        lineEnds.reserveCapacity(lines.count)
        var end = 0
        for line in lines {
            end += line.utf8.count
            lineEnds.append(end)
            end += 1  // the "\n" separator split dropped
        }
        // Indexing `baseAddress` rather than a generic collection subscript: see
        // `firstMatch(_:_:)` — the generic form allocates per byte.
        func walk(_ buffer: UnsafeBufferPointer<UInt8>) {
            guard let base = buffer.baseAddress else { return }
            let n = buffer.count
            var lineIdx = 0
            var lineStart = 0
            var lineEnd = lineEnds[0]
            var lineHasHit = false
            var offset = 0
            while offset < n {
                if offset == lineEnd {
                    // Separator byte: step over it into the next line.
                    lineIdx += 1
                    lineStart = offset + 1
                    lineHasHit = false
                    lineEnd = lineIdx < lineEnds.count ? lineEnds[lineIdx] : n
                    offset += 1
                    continue
                }
                if !lineHasHit {
                    for ki in buckets[Int(foldedASCII(base[offset]))] {
                        let kw = foldedKeywords[ki]
                        guard offset + kw.count <= lineEnd else { continue }
                        var matched = 1
                        while matched < kw.count,
                            foldedASCII(base[offset + matched]) == kw[matched] {
                            matched += 1
                        }
                        if matched == kw.count {
                            hits[lineIdx] = offset - lineStart
                            lineHasHit = true
                            break
                        }
                    }
                }
                offset += 1
            }
        }
        if body.utf8.withContiguousStorageIfAvailable({ walk($0); return true }) == nil {
            let fallback = Array(body.utf8)
            fallback.withUnsafeBufferPointer { walk($0) }
        }
        return hits
    }

    /// A citation must contain the match that justified it, so scoring and the
    /// quoted text come from the same bounded window: the snippet is centred on
    /// the first keyword occurrence and every counted keyword is visible in it.
    /// Measured 2026-10-30: matching the whole 2,447-character rollout line and
    /// quoting its 240-character prefix injected text that never contained the
    /// query term at all.
    private static func citationSnippet(
        in line: Substring, folded: [[UInt8]], maxLength: Int = 240,
        byteHit: Int? = nil
    ) -> (text: String, score: Int)? {
        let text = String(line)
        // A line that fits the window whole collapses the clamp math to
        // startOffset=0 / endOffset=total: the snippet is the line itself, no
        // ellipses, no Character-offset arithmetic. Taken only when the caller's
        // scan already proved a match exists — unguarded callers (turn digests,
        // settlement summaries) still get nil-on-no-match below.
        if byteHit != nil, text.utf8.count <= maxLength {
            return (text, Self.keywordScore(Substring(text), folded: folded))
        }
        // The match is located on UTF-8 bytes and only then mapped back to a
        // character offset: asking ICU for it cost 1.68 s on 405 surviving file
        // lines (2.25 MB) where the byte scan costs nothing next to the slicing.
        guard let byteHit = byteHit ?? Self.firstMatch(in: line, folded),
            let utf8Index = text.utf8.index(
                text.utf8.startIndex, offsetBy: byteHit, limitedBy: text.utf8.endIndex),
            let hit = String.Index(utf8Index, within: text)
        else { return nil }
        let total = text.count
        let hitOffset = text.distance(from: text.startIndex, to: hit)
        // Context before the match, clamped so the window never runs past the end.
        let startOffset = max(0, min(hitOffset - 80, max(0, total - maxLength)))
        let endOffset = min(total, startOffset + maxLength)
        var snippet = String(text[
            text.index(text.startIndex, offsetBy: startOffset)
                ..< text.index(text.startIndex, offsetBy: endOffset)])
        if startOffset > 0 { snippet = "…" + snippet }
        if endOffset < total { snippet += "…" }
        return (snippet, Self.keywordScore(Substring(snippet), folded: folded))
    }

    /// 关键词命中数：在折叠字节上数，不再问 ICU。
    ///
    /// `localizedCaseInsensitiveContains` 在 405 行 / 2.25 MB 上实测 360 ms，
    /// 同一段折叠字节扫描只要 7 ms（慢 51 倍）；引用窗口本来就 ≤240 字，切成
    /// 字节是零头。ASCII 大小写与 ICU 等价；非 ASCII 按字节相等——中文没有
    /// 大小写，ICU 那层在这里不带来任何额外命中。
    static func keywordScore(_ text: Substring, folded: [[UInt8]]) -> Int {
        guard !folded.isEmpty else { return 0 }
        let bytes = Array(text.utf8)
        var score = 0
        for keyword in folded where Self.foldedContains(bytes, keyword) {
            score += 1
        }
        return score
    }

    private static func foldedContains(_ bytes: [UInt8], _ keyword: [UInt8]) -> Bool {
        guard !keyword.isEmpty, keyword.count <= bytes.count else { return false }
        let last = bytes.count - keyword.count
        var start = 0
        while start <= last {
            if foldedASCII(bytes[start]) == keyword[0] {
                var matched = 1
                while matched < keyword.count,
                    foldedASCII(bytes[start + matched]) == keyword[matched] {
                    matched += 1
                }
                if matched == keyword.count { return true }
            }
            start += 1
        }
        return false
    }

    // MARK: - Advancement

    public struct TurnSettlement: Equatable, Sendable {
        public let settlementID: String
        /// The execution state the settlement belongs to. On an idempotent reuse
        /// this is the existing state: the requested state was never created,
        /// because a replay must not manufacture a second execution.
        public let stateID: String
        public let advancementID: String
        public let reused: Bool
    }

    /// The contract used for a chat turn: the whole generated message is the
    /// result. It declares structure, not semantics — the gate still normalizes
    /// and rejects empty output, and the payload is digest-sealed.
    public static let chatResultContractJSON = Data("""
    {"schema_version":"simigo.result-contract/v1",\
    "fields":{"content":{"pattern":"(?s)^([\\\\s\\\\S]+)$","capture_group":1,\
    "type":"string","normalize":"trim","nonempty":true}},\
    "constraints":[]}
    """.utf8)

    /// Settle a model turn, create its execution state, and record the
    /// advancement — one authoritative transaction. `resolution` may be nil when
    /// the turn ran without retrieved information. `summaryQuery` is the demand
    /// text this turn answered: it is recorded with the post-settlement summary
    /// so a later demand can find the distilled conclusion.
    ///
    /// `sourceIdentity` and `operationKey` are forwarded to the common
    /// settlement entrance: a replay of the same declared submission returns the
    /// existing settlement instead of creating a second one, and no demand is
    /// advanced twice.
    @discardableResult
    public func settleTurn(
        generatedText: String,
        resolution: Resolution?,
        stateID: String,
        parentStateID: String?,
        position: Int,
        modelIdentity: String,
        identity: SettlementIdentityBinding.Identity,
        sessionID: String?,
        clientIdentityID: String? = ESISDatabase.ownerNamespace,
        summaryQuery: String? = nil,
        actions: [String] = ["generate"],
        contractJSON: Data? = nil,
        declaredDependencies: [ESISDatabase.DeclaredDependency] = [],
        sourceIdentity: ESISDatabase.DeclaredSourceIdentity? = nil,
        operationKey: String? = nil,
        settledAt: Date = Date(),
        chatTurn: ESISDatabase.ChatTurnCommit? = nil
    ) throws -> TurnSettlement {
        let settled = try SettlementAuthority.authorize(
            generatedText: generatedText,
            contractJSON: contractJSON ?? Self.chatResultContractJSON,
            verifiedBindings: [:],
            settledAt: settledAt)
        let content = Self.content(of: settled)

        let advanced = resolution.flatMap { res -> ESISDatabase.InformationAdvancementPlan? in
            guard !res.demandID.isEmpty, !res.retrievalSettlementID.isEmpty else { return nil }
            return .init(
                demandID: res.demandID, stateID: stateID,
                retrievalSettlementID: res.retrievalSettlementID,
                actions: actions, result: settled.validatedPayload)
        }
        let commit = try database.recordNativeSettlementWithIdentityAndAdvancement(
            settled,
            stateID: stateID,
            identity: identity,
            childState: .init(
                id: stateID, parentID: parentStateID, modelIdentity: modelIdentity,
                position: position, continuationID: UUID().uuidString,
                anchor: settled.payloadDigest, createdAt: settledAt,
                nextInput: content),
            advancement: advanced,
            declaredDependencies: declaredDependencies,
            sourceIdentity: sourceIdentity,
            operationKey: operationKey,
            chatTurn: chatTurn,
            chatSessionID: sessionID,
            chatModelIdentity: modelIdentity,
            clientIdentityID: clientIdentityID)
        // Post-settlement distillation: a separate, additive write. The
        // settlement above is already durable, so a summary failure never
        // invalidates the settled result. A reused settlement already has its
        // summary from the original settle; it is healed only when missing, so
        // a replay never rewrites the original distillation.
        let settlementUUID = commit.settlementID.uuidString
        let hasSummary = (try? database.settlementSummary(settlementID: settlementUUID))
            .flatMap { $0 } != nil
        if !commit.reused || !hasSummary {
            _ = try? database.recordSettlementSummary(
                settlementID: settlementUUID,
                sessionID: sessionID,
                query: summaryQuery ?? "",
                settledAt: settledAt)
        }
        return TurnSettlement(
            settlementID: settlementUUID,
            stateID: commit.stateID,
            advancementID: commit.advancementID ?? "",
            reused: commit.reused)
    }

    static func content(of settled: SettlementAuthority.SettledResult) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: settled.validatedPayload)
            as? [String: Any] else { return "" }
        if let direct = obj["content"] as? String { return direct }
        return ""
    }

    private static func utcStamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}

private struct StreamingSHA256 {
    private var hasher = SHA256()
    private(set) var count = 0

    /// Fixed-width big-endian byte length followed by the exact UTF-8 record.
    /// Unlike newline joining, this encoding is injective even when a source
    /// identity itself contains LF or other separator characters.
    mutating func appendRecord(_ value: String) {
        let bytes = Data(value.utf8)
        var byteCount = UInt64(bytes.count).bigEndian
        let lengthPrefix = withUnsafeBytes(of: &byteCount) { Data($0) }
        hasher.update(data: lengthPrefix)
        hasher.update(data: bytes)
        count += 1
    }

    mutating func finalizeHex() -> String {
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", Int($0)) }.joined()
    }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
