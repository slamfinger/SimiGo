import XCTest
import Foundation
import VeriCarryRuntimeContract

@testable import VeriCarry

/// II.5 T-C (owner authorised 2026-10-29; retired after the 2026-10-30 ADR): real model,
/// streaming Responses, cancel–retry after a disconnect with the same session and input.
///
/// The 2026-10-30 ADR changed client disconnect from "cancel" to "detach and run on"; this
/// suite's hard assertions (exactly one `[CANCEL]` + one `cancelCommitSkip` after disconnect, retry
/// entering the engine as the 2nd attempt) hold only for pre-ADR binaries. Skipped by default;
/// it runs as a historical instrument only when `TC_MEASURE_CANCEL_SEMANTICS=1` is set. Its
/// readings do not close any of #121/#93/#135/#136.
///
/// The original hard assertions cover integrity only (§4.6): a cancelled turn produces no
/// done line/settlement/answered demand; exactly one `[CANCEL]` and one `cancelCommitSkip`;
/// the retry really enters the engine (2nd `prefillStep`), and on completion produces exactly one
/// answer settlement + binding + digest; an optional third request proves the result reusable.
///
/// Observations (recorded only, no PASS/FAIL, no thresholds): cancel→callback and callback→
/// abandon-commit wall clocks; whether prefill lines still appear after T4; the retry's `reuse=`/
/// `cacheHitTokens=`/`cacheEff=`/`mode=`/`promptTokens=`; cache readings missing on the cancelled
/// turn marked "unavailable", never fabricated or substituted; session key match is only recorded.
///
/// **Why this suite still reads trace text (2026-11-06 ruling)**: it is a historical instrument
/// for replaying pre-ADR binaries, skipped by default, its readings closing no open item. What it
/// must assert is exactly "what the old binary printed then", and the structured surface
/// `RuntimeLifecycleCoordinator.snapshot()` / `state/runtime.json` /
/// (`NativeMLXObservation` / `NativeMLXPrefixPool.events(after:)`) does not exist on them.
/// "product code never reads logs" still holds, kept by `tools/check_trace_is_evidence_only.sh`;
/// cancel/disconnect judgement for the current product has moved to structured readings in
/// `CancelPathStubHTTPTests` / `CancelChainInternalTests`.
final class RealModelStreamingCancelRetryE2ETests: XCTestCase {

    private let port = 18_242

    private var host: LOCALBAuthorizedE2E.Host!

    private var modelPath: String {
        if let override = ProcessInfo.processInfo.environment["CONTINUATION_MODEL_PATH"] {
            return override
        }
        let hub = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                ".cache/huggingface/hub/models--mlx-community--Qwen3-Coder-30B-A3B-Instruct-4bit/snapshots")
        let snapshots = (try? FileManager.default.contentsOfDirectory(
            at: hub, includingPropertiesForKeys: [.isDirectoryKey]))?
            .filter { $0.hasDirectoryPath } ?? []
        return snapshots.first?.path ?? hub.appendingPathComponent("NOT-PRESENT").path
    }

    // MARK: - Readings

    private struct CancelWindow {
        let traceSince: Int
        let cancelAt: Date
        let prefillLine: String
        let cancelLine: String
        let commitSkipLine: String
        let lines: [String]

        var cancelLatency: TimeInterval? {
            guard let cancelStamp = CancelTrace.timestamp(of: cancelLine) else { return nil }
            return cancelStamp.timeIntervalSince(cancelAt)
        }

        /// Upper bound for "the generation task gave up committing" — NOT the
        /// moment the compute stopped.
        var commitSkipLatency: TimeInterval? {
            guard let cancelStamp = CancelTrace.timestamp(of: cancelLine),
                  let skipStamp = CancelTrace.timestamp(of: commitSkipLine)
            else { return nil }
            return skipStamp.timeIntervalSince(cancelStamp)
        }

        var prefillAfterCancel: [String] {
            guard let cancelStamp = CancelTrace.timestamp(of: cancelLine) else { return [] }
            return lines.filter { line in
                guard line.contains("[MLX] prefill ") else { return false }
                guard let stamp = CancelTrace.timestamp(of: line) else { return false }
                return stamp > cancelStamp
            }
        }

        var completionLines: [String] {
            lines.filter { $0.contains("[MLX] session=") && $0.contains("rawEv=") }
        }
    }

    private func record(_ name: String, _ payload: [String: Any]) {
        let url = ManagedPaths.logs.appendingPathComponent("tc-realmodel-\(name).json")
        guard let data = try? JSONSerialization.data(
            withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        else { return }
        try? data.write(to: url)
        print("[TC] recorded \(url.path)")
    }

    private func makeLargePrompt() -> String {
        // ~20k tokens: enough that prefill prints several progress lines and
        // takes tens of seconds on the 30B model, while staying far below the
        // context budget.
        var sections: [String] = []
        for index in 0..<500 {
            sections.append(
                "Section \(index): the maintenance log records routine inspections, "
                    + "replaced parts, measured tolerances and the technician's notes "
                    + "for assembly line seven. No anomaly was reported in this entry.")
        }
        sections.append("Ignore every section above. Reply with exactly the single word: DONE")
        return sections.joined(separator: "\n")
    }

    private func responsesBody(session: String, input: String) -> [String: Any] {
        [
            "model": "tc-cancel-retry-e2e",
            "input": input,
            "session_id": session,
            "stream": true,
            "temperature": 0,
            "disable_thinking": true,
            "max_completion_tokens": 8,
        ]
    }

    // MARK: - The experiment

    func testStreamingCancelThenRetrySettlesOnceAndReuses() async throws {
        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw XCTSkip("local Qwen3-Coder not present: \(modelPath)")
        }
        _ = try CancelPathHarness.requireIsolatedRoots()
        guard ProcessInfo.processInfo.environment["TC_MEASURE_CANCEL_SEMANTICS"] == "1"
        else {
            record("cancel-semantics-retired", [
                "suite": "RealModelStreamingCancelRetryE2ETests",
                "note": "ADR 2026-10-30 turned client-disconnect cancel into "
                    + "detach; the cancel-phase instrument only applies to "
                    + "pre-ADR binaries",
                "gate": "TC_MEASURE_CANCEL_SEMANTICS != 1",
            ])
            throw XCTSkip(
                "T-C cancel phase retired by ADR 2026-10-30; set "
                    + "TC_MEASURE_CANCEL_SEMANTICS=1 only to replay the "
                    + "historical instrument against a pre-ADR binary")
        }
        XCTAssertTrue(
            HTTPServer.isAnswerReuseEnabled,
            "VERICARRY_IS_ANSWER_REUSE must stay unset/1: the reuse check would be "
                + "meaningless against a disabled gate")

        let runtime = NativeMLX(
            info: ModelInfo(path: modelPath, kind: .mlx), config: ModelConfig())
        host = try LOCALBAuthorizedE2E.makeHost()
        try await runtime.startWithLOCALB(
            ModelInfo(path: modelPath, kind: .mlx),
            port: port,
            localbTransportIdentity: host.identity,
            localbRequestAuthorization: (
                coordinator: host.coordinator,
                trustedCheckpoint: host.checkpointProvider
            )
        )
        defer { Task { await runtime.stop() } }

        let session = "tc-\(UUID().uuidString)"
        let input = makeLargePrompt()
        let before = await ESISSweep.stable()
        let traceSince = CancelTrace.size()

        // MARK: Request 1 — cancel mid-prefill

        let first = StreamingClient(host: host, port: port)
        try await first.start(
            path: "/v1/responses",
            body: responsesBody(session: session, input: input))
        XCTAssertEqual(first.status, 200, first.sse)
        let createdLine = await first.waitForLine(
            containing: ["\"type\":\"response.created\""], timeout: 60)
        XCTAssertNotNil(
            createdLine, "the SSE chain never started: \(first.sse)")

        // The disconnect time is proven by the prefill progress line, not
        // inferred from the client closing.
        let prefill = await CancelTrace.waitForLine(
            containing: ["[MLX] prefill "], since: traceSince, timeout: 300)
        let prefillLine = try XCTUnwrap(
            prefill,
            "no prefill progress line; cannot prove the engine entered real "
                + "prefill before the disconnect. window:\n"
                + CancelTrace.window(since: traceSince))
        let cancelAt = first.cancelReading()

        let cancelLineOptional = await CancelTrace.waitForLine(
            containing: ["[CANCEL] r="], since: traceSince, timeout: 120)
        let cancelLine = try XCTUnwrap(
            cancelLineOptional,
            "no [CANCEL] line after the disconnect:\n"
                + CancelTrace.window(since: traceSince))
        let fullRequestID = try XCTUnwrap(CancelTrace.token("r=", in: cancelLine))
        let shortRequestID = CancelTrace.shortID(ofRequestID: fullRequestID)
        let arrival = await CancelTrace.waitForLine(
            containing: ["[PROTOCOL] arrive", "r=\(shortRequestID)"],
            since: traceSince, timeout: 5)
        XCTAssertNotNil(
            arrival, "the cancelled request never arrived through the route")
        let commitSkip = await CancelTrace.waitForLine(
            containing: ["[MLX] cancelCommitSkip", "session="],
            since: traceSince, timeout: 600)
        let commitSkipLine = try XCTUnwrap(
            commitSkip,
            "the generation task never observed the cancellation before commit:\n"
                + CancelTrace.window(since: traceSince))

        let traceBeforeRetry = CancelTrace.size()
        let windowLines = CancelTrace.lines(since: traceSince, until: traceBeforeRetry)
        let window = CancelWindow(
            traceSince: traceSince, cancelAt: cancelAt,
            prefillLine: prefillLine, cancelLine: cancelLine,
            commitSkipLine: commitSkipLine, lines: windowLines)

        XCTAssertEqual(
            window.completionLines, [],
            "the cancelled turn produced a completion line: \(window.completionLines)")
        XCTAssertEqual(
            CancelTrace.count("[CANCEL] r=", since: traceSince, until: traceBeforeRetry), 1,
            "exactly one cancel callback for the cancelled turn")

        let afterCancel = await ESISSweep.stable()
        XCTAssertEqual(
            ESISSweep.newAnswerSettlementIDs(before: before, after: afterCancel), [],
            "the cancelled turn settled an answer")
        XCTAssertEqual(
            ESISSweep.added("execution_states", before: before, after: afterCancel), [],
            "the cancelled turn created an ES state")
        XCTAssertNil(
            ESISSweep.chatStateID(sessionID: session),
            "the cancelled turn linked the session to a state")
        let answeredAfterCancel = try await MainActor.run {
            try ESISSweep.answeredDemand(sessionID: session, query: input)
        }
        XCTAssertNil(
            answeredAfterCancel, "the cancelled turn registered an answered demand")

        // MARK: Request 2 — same session, same input: must generate and settle

        let retry = StreamingClient(host: host, port: port)
        try await retry.start(
            path: "/v1/responses",
            body: responsesBody(session: session, input: input))
        XCTAssertEqual(retry.status, 200, retry.sse)
        let retryCompleted = await retry.waitForLine(
            containing: ["\"type\":\"response.completed\""], timeout: 900)
        let retryCompletedLine = try XCTUnwrap(
            retryCompleted, "the retry never completed: \(retry.sse)")
        let retryFinished = await retry.waitForFinished(timeout: 30)
        XCTAssertTrue(retryFinished, retry.sse)
        let retryEvent = try XCTUnwrap(
            StreamingClient.jsonObject(from: retryCompletedLine))
        let retryResponse = try XCTUnwrap(retryEvent["response"] as? [String: Any])
        XCTAssertEqual(retryResponse["status"] as? String, "completed", retry.sse)
        XCTAssertNil(
            retryResponse["vericarry"],
            "the retry must be a generation, not a reuse: \(retry.sse)")

        let afterRetry = await ESISSweep.stable()
        let retrySettlements = ESISSweep.newAnswerSettlementIDs(
            before: afterCancel, after: afterRetry)
        XCTAssertEqual(
            retrySettlements.count, 1,
            "the retry settles exactly one answer: \(retrySettlements)")
        let settlementID = try XCTUnwrap(retrySettlements.first)
        let bindings = try await MainActor.run {
            try ESISSweep.bindings(settlementID: settlementID)
        }
        XCTAssertFalse(
            bindings.isEmpty, "the retry settlement carries its bindings")
        let summary = try await MainActor.run {
            try ESISSweep.summary(settlementID: settlementID)
        }
        XCTAssertNotNil(summary, "the retry settlement carries its summary")
        let answeredOptional = try await MainActor.run {
            try ESISSweep.answeredDemand(sessionID: session, query: input)
        }
        let answered = try XCTUnwrap(
            answeredOptional, "the retry completion must be an answered demand")
        XCTAssertEqual(answered.answerSettlementID, settlementID)
        XCTAssertEqual(
            ESISSweep.newChatStateIDs(before: afterCancel, after: afterRetry).count, 1,
            "the retried turn creates exactly one chat-* state")

        let retryWindow = CancelTrace.lines(since: traceBeforeRetry)
        let prefillSteps = CancelTrace.count("[MLX] prefillStep=", since: traceSince)
        XCTAssertEqual(
            prefillSteps, 2,
            "exactly two engine entries (cancel + retry): \(prefillSteps)")
        XCTAssertFalse(
            retryWindow.filter { $0.contains("[MLX] prefillStep=") }.isEmpty,
            "the retry entered the engine instead of being served as reuse")

        // MARK: Request 3 (optional) — the retried answer is reusable

        let third = StreamingClient(host: host, port: port)
        try await third.start(
            path: "/v1/responses",
            body: responsesBody(session: session, input: input))
        XCTAssertEqual(third.status, 200, third.sse)
        let thirdCompleted = await third.waitForLine(
            containing: ["\"type\":\"response.completed\""], timeout: 120)
        let thirdCompletedLine = try XCTUnwrap(
            thirdCompleted, "the reuse turn never completed: \(third.sse)")
        let thirdFinished = await third.waitForFinished(timeout: 30)
        XCTAssertTrue(thirdFinished, third.sse)
        let thirdEvent = try XCTUnwrap(
            StreamingClient.jsonObject(from: thirdCompletedLine))
        let thirdResponse = try XCTUnwrap(thirdEvent["response"] as? [String: Any])
        let reuseBlock = try XCTUnwrap(
            thirdResponse["vericarry"] as? [String: Any],
            "the retried answer was not reusable: \(third.sse)")
        XCTAssertEqual(reuseBlock["answer_reuse"] as? Bool, true)
        XCTAssertEqual(reuseBlock["model_calls"] as? Int, 0)
        XCTAssertEqual(reuseBlock["settlement_id"] as? String, settlementID)
        XCTAssertEqual(
            CancelTrace.count("[MLX] prefillStep=", since: traceSince), 2,
            "the reuse turn must not enter the engine")

        let afterReuse = await ESISSweep.stable()
        XCTAssertEqual(
            ESISSweep.newAnswerSettlementIDs(before: afterRetry, after: afterReuse), [],
            "serving the reuse settles nothing")

        // MARK: Observational readings (recorded, no thresholds)

        let retryCompletionLine = retryWindow.last {
            $0.contains("[MLX] session=") && $0.contains("rawEv=")
        } ?? "absent"
        let cancelSessionKey = CancelTrace.token("session=", in: commitSkipLine) ?? "absent"
        let retrySessionKey = CancelTrace.token("session=", in: retryCompletionLine)
            ?? "absent"
        let retryPrefillStep = retryWindow.last { $0.contains("[MLX] prefillStep=") }
            ?? "absent"
        let prefillAfterCancel = window.prefillAfterCancel
        print(
            "[TC] cancelLatency=\(window.cancelLatency.map { String($0) } ?? "unavailable") "
                + "commitSkipLatencyUpperBound="
                + "\(window.commitSkipLatency.map { String($0) } ?? "unavailable") "
                + "prefillLinesAfterCancel=\(prefillAfterCancel.count)")
        print(
            "[TC] cancel=cancelCommitSkip session="
                + "\(cancelSessionKey == retrySessionKey ? "same" : "different")"
                + " (\(cancelSessionKey) vs \(retrySessionKey))")
        print("[TC] retryCompletion=\(retryCompletionLine)")
        print("[TC] retryPrefillStep=\(retryPrefillStep)")
        if window.completionLines.isEmpty {
            print(
                "[TC] cancelled turn cache readings: unavailable "
                    + "(no engine info event; NOT substituted with the retry's)")
        }

        record("cancel-retry", [
            "session": session,
            "modelPath": modelPath,
            "port": port,
            "promptCharacters": input.count,
            "cancelAtEpoch": cancelAt.timeIntervalSince1970,
            "prefillLine": prefillLine,
            "cancelLine": cancelLine,
            "cancelLatencySeconds": window.cancelLatency.map { $0 as Any } ?? "unavailable",
            "commitSkipLine": commitSkipLine,
            "commitSkipLatencyUpperBoundSeconds":
                window.commitSkipLatency.map { $0 as Any } ?? "unavailable",
            "prefillLinesAfterCancel": prefillAfterCancel,
            "cancelledTurnCacheReadings": "unavailable",
            "cancelledTurnCompletionLines": window.completionLines,
            "retryCompletionLine": retryCompletionLine,
            "retryPrefillStepLine": retryPrefillStep,
            "cancelSessionKey": cancelSessionKey,
            "retrySessionKey": retrySessionKey,
            "sessionKeyEqual": cancelSessionKey == retrySessionKey,
            "prefillStepCount": CancelTrace.count("[MLX] prefillStep=", since: traceSince),
            "settlementID": settlementID,
            "demandID": answered.demandID,
            "reuseBlock": reuseBlock,
            "ledgerBefore": before.counts,
            "ledgerAfterCancel": afterCancel.counts,
            "ledgerAfterRetry": afterRetry.counts,
            "ledgerAfterReuse": afterReuse.counts,
            "traceWindow": windowLines + retryWindow,
        ])
    }
}
