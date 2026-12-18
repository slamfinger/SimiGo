#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

public struct PollReport: Sendable, Equatable {
    public var scannedFiles = 0
    public var baselinedFiles = 0
    /// Counts existing files read from the start under the backfill policy (`existingFileFromStart`).
    public var backfilledFiles = 0
    public var newFilesFromStart = 0
    public var resetFiles = 0
    public var readFiles = 0
    public var readBytes: Int64 = 0
    /// Bytes re-read from the open turn's anchor to rebuild accumulator state
    /// after a cold start; a subset of `readBytes`.
    public var replayedBytes: Int64 = 0
    public var deliveredEvents = 0
    public var parseFailures = 0
    /// Candidates the durable inbox inserted; replay of an already committed
    /// batch reports the same events as duplicates instead.
    public var persistedCandidates = 0
    public var duplicateCandidates = 0
    /// Candidates handed to the delivery sink during this poll.
    public var deliveredCandidates = 0
    public var stateChanged = false
    /// The poll stopped because its poll-wide byte or event budget ran out.
    /// The cursors that were not reached stay where they are; the next poll
    /// continues from them.
    public var budgetExhausted = false
    /// The walk saw the whole root. False when it stopped at a scan budget, and
    /// then no cursor may be retired as "deleted".
    public var scanComplete = true
    public var errors: [String] = []

    public init() {}
}

/// Controls how a file is handled the first time it is seen, before a cursor exists.
///
/// `skipExisting` baselines files that already exist at EOF and never backtracks:
/// losing data is preferred over silently reading the user's existing conversations.
/// `readExisting` ingests the sessions already present in a selected directory.
/// Both apply only to files **without a cursor**; files with a cursor still tail.
public enum BaselinePolicy: String, Sendable, Equatable, Codable {
    case skipExisting = "skip_existing"
    case readExisting = "read_existing"
}

/// Forward-only incremental reader over Qoder transcripts.
///
/// Every poll: discover files, verify each cursor still describes the same
/// file, read at most `maxBytesPerPoll` of complete lines, rebuild turns, and
/// hand the events to a sink. A file's cursor advances only after the sink
/// accepted that file's events; a sink failure drops the in-memory turn state
/// and leaves the cursor where it was, so the next poll replays the same bytes
/// instead of silently losing a turn.
public final class TranscriptTailer {
    public typealias Sink = ([CollectionEvent]) throws -> Void

    public let scanRoot: URL
    public let baselinePolicy: BaselinePolicy
    public let maxBytesPerPoll: Int
    public let maxLineBytes: Int
    /// Events handed to the sink in one poll. The runner stages them in memory
    /// before committing, so this is the bound on that staging buffer. The
    /// check applies per line inside a file's read too, so one file cannot
    /// flood the staging buffer between the file-boundary checks.
    public let maxEventsPerPoll: Int
    public let maxScannedFiles: Int
    public let maxVisitedEntries: Int

    // A var because scan() leaves resume watermarks on it; keeping the same
    // scanner across polls is what lets a budget-stopped walk continue
    // instead of restarting at the root.
    private var scanner: TranscriptScanner
    private var state: CursorState
    private var accumulators: [String: TurnAccumulator] = [:]
    /// Fair rotation: files processed least recently go first, so a budget that
    /// only covers part of the tree still visits every file over a few polls.
    private var lastVisit: [String: UInt64] = [:]
    private var visitClock: UInt64 = 0
    /// Progress inside a single line too long to scan in one poll. The scan is
    /// not a read the cursor can carry, so it is remembered here and continued
    /// by the next poll; a restart simply re-scans from the line start (or from
    /// the committed drop point, once the hard limit has dropped the line).
    /// Progress for an oversized physical line. The file metadata is captured
    /// with the scan frontier so a same-inode rewrite cannot reuse a byte count
    /// from a different version of the uncommitted line.
    private struct OversizedScan {
        let scannedBytes: Int64
        let observedSize: Int64
        let modificationDate: Date?
    }
    private var oversizedScan: [String: OversizedScan] = [:]

    /// Deterministic post-read fingerprint fault injection for package tests.
    /// Production callers leave this nil and use descriptor-backed reads.
    var trailingFingerprintOverride: ((String, Int64, UInt64) -> String?)?

    public init(
        scanRoot: URL,
        state: CursorState? = nil,
        now: Date = Date(),
        baselinePolicy: BaselinePolicy = .skipExisting,
        maxBytesPerPoll: Int = 4 << 20,
        maxLineBytes: Int = 32 << 20,
        maxEventsPerPoll: Int = 20_000,
        maxScannedFiles: Int = 4_096,
        maxVisitedEntries: Int = 16_384
    ) {
        let canonicalRoot = URL(
            fileURLWithPath: TranscriptPathAccess.canonicalPath(scanRoot.path),
            isDirectory: true)
        let initialState = state ?? CursorState(initializedAt: now)
        self.scanRoot = canonicalRoot
        self.baselinePolicy = baselinePolicy
        self.scanner = TranscriptScanner(
            root: canonicalRoot, maxScannedFiles: maxScannedFiles,
            maxVisitedEntries: maxVisitedEntries,
            resumeWatermarks: initialState.scannerResumeWatermarks ?? [:],
            rootResumeWatermark: initialState.scannerRootResumeWatermark,
            rootIdentity: initialState.scanRootIdentity)
        self.maxBytesPerPoll = maxBytesPerPoll
        self.maxLineBytes = maxLineBytes
        self.maxEventsPerPoll = maxEventsPerPoll
        self.maxScannedFiles = maxScannedFiles
        self.maxVisitedEntries = maxVisitedEntries
        self.state = initialState
    }

    public var cursorState: CursorState { state }

    public func poll(sink: Sink) -> PollReport {
        var report = PollReport()
        let stateBeforeScan = state
        let resumeWatermarksBeforeScan = scanner.resumeWatermarks
        let rootResumeWatermarkBeforeScan = scanner.rootResumeWatermark

        // A legacy cursor has no descriptor identity. Its absolute cursor paths
        // must at least belong to this canonical root; otherwise a reused state
        // directory could bind another root's read positions to this one.
        if state.scanRootIdentity == nil {
            let rootPath = scanRoot.standardizedFileURL.path
            let rootPrefix = rootPath == "/" ? "/" : rootPath + "/"
            func isBelowScanRoot(_ path: String) -> Bool {
                let candidate = URL(fileURLWithPath: path).standardizedFileURL.path
                return candidate != rootPath && candidate.hasPrefix(rootPrefix)
            }
            let legacyPaths = Array(state.cursors.keys)
                + Array((state.scannerResumeWatermarks ?? [:]).keys)
            if legacyPaths.contains(where: { !isBelowScanRoot($0) }) {
                report.errors.append(
                    "legacy cursor paths do not belong to configured scan root; refusing to bind root identity")
                report.scanComplete = false
                return report
            }
            if state.scannerRootResumeWatermark != nil
                || !(state.scannerResumeWatermarks ?? [:]).isEmpty {
                report.errors.append(
                    "legacy scanner watermarks lack a scan-root identity; refusing to reuse them")
                report.scanComplete = false
                return report
            }
        }

        // A cursor is only meaningful under the policy that produced it: after
        // `skip_existing` parks a file at EOF, `read_existing` must not inherit
        // that position, or a fresh directory pick would silently collect nothing.
        if state.policy != baselinePolicy.rawValue {
            state.cursors.removeAll()
            accumulators.removeAll()
            // A scan position belongs to the file identity that produced it, so
            // it cannot survive a policy change any more than a cursor can.
            oversizedScan.removeAll()
            scanner.resumeWatermarks.removeAll()
            scanner.rootResumeWatermark = nil
            state.scannerResumeWatermarks = nil
            state.scannerRootResumeWatermark = nil
            state.policy = baselinePolicy.rawValue
            report.stateChanged = true
        }
        let scan = scanner.scan()
        if scanner.rootIdentityMismatch {
            // Do not commit a policy reset or any scan progress when the opened
            // directory is not the filesystem object recorded with this state.
            state = stateBeforeScan
            scanner.resumeWatermarks = resumeWatermarksBeforeScan
            scanner.rootResumeWatermark = rootResumeWatermarkBeforeScan
            report.errors.append(contentsOf: scan.errors)
            report.scanComplete = false
            report.stateChanged = false
            return report
        }
        if state.scanRootIdentity == nil, let openedRootIdentity = scanner.rootIdentity {
            state.scanRootIdentity = openedRootIdentity
            report.stateChanged = true
        }
        let previousResumeWatermarks = state.scannerResumeWatermarks ?? [:]
        let previousRootResumeWatermark = state.scannerRootResumeWatermark
        if previousResumeWatermarks != scanner.resumeWatermarks
            || previousRootResumeWatermark != scanner.rootResumeWatermark
        {
            state.scannerResumeWatermarks =
                scanner.resumeWatermarks.isEmpty ? nil : scanner.resumeWatermarks
            state.scannerRootResumeWatermark = scanner.rootResumeWatermark
            // Persist watermark-only progress even when no candidates were emitted.
            report.stateChanged = true
        }
        // Least-recently-visited first, then path order: with a poll budget that
        // covers only part of the tree, the next poll starts where this one
        // stopped instead of re-reading the same head every time.
        let files = scan.files.sorted { lhs, rhs in
            let left = lastVisit[lhs.path] ?? 0
            let right = lastVisit[rhs.path] ?? 0
            if left != right { return left < right }
            return lhs.path < rhs.path
        }
        report.scannedFiles = files.count
        report.errors.append(contentsOf: scan.errors)
        report.scanComplete = scan.isComplete
        // Everything the walk saw is live, including files this poll's budget
        // did not reach: a file that exists but was not read has not been
        // deleted, and retiring its cursor would replay it from the start.
        // Entries a resume watermark skipped were seen too, so a complete
        // walk that skipped processed entries still keeps their cursors. A
        // skipped directory was seen as well, and its entries were not listed
        // this time: a cursor beneath it is unreached, not deleted.
        var livePaths = Set(files.map(\.path))
        livePaths.formUnion(scanner.skippedLivePaths)
        for path in state.cursors.keys where !livePaths.contains(path) {
            var ancestor = (path as NSString).deletingLastPathComponent
            while !ancestor.isEmpty, ancestor != "/" {
                if livePaths.contains(ancestor) {
                    livePaths.insert(path)
                    break
                }
                ancestor = (ancestor as NSString).deletingLastPathComponent
            }
        }
        var budget = max(0, maxBytesPerPoll)

        for file in files {
            if budget <= 0 || report.deliveredEvents >= maxEventsPerPoll {
                report.budgetExhausted = true
                break
            }
            lastVisit[file.path] = visitClock
            visitClock &+= 1
            var events: [CollectionEvent] = []
            var nextCursor: FileCursor
            var changed = false

            if var existing = state.cursors[file.path] {
                if existing.inode != file.inode {
                    guard
                        let reset = baseline(
                            file, reason: .identityReset, events: &events,
                            report: &report)
                    else { continue }
                    nextCursor = reset
                    changed = true
                } else if file.size < existing.offset {
                    guard
                        let reset = baseline(
                            file, reason: .truncatedReset, events: &events,
                            report: &report)
                    else { continue }
                    nextCursor = reset
                    changed = true
                } else {
                    guard
                        let current = trailingFingerprint(
                            path: file.path, offset: existing.offset, expectedInode: file.inode)
                    else {
                        report.errors.append("cannot fingerprint \(file.path)")
                        continue
                    }
                    if current != existing.fingerprint {
                        guard
                            let reset = baseline(
                                file, reason: .fingerprintReset, events: &events,
                                report: &report)
                        else { continue }
                        nextCursor = reset
                        changed = true
                    } else {
                        let disposition = resumeDisposition(existing)
                        if case .invalid(let detail) = disposition {
                            // Reading on from the committed offset would build
                            // the answer without the prompt that opened it and
                            // hand out an orphan, so this path stops where it
                            // is until the state is repaired or quarantined.
                            report.errors.append(
                                "corrupt resume point for \(file.path): \(detail)")
                            accumulators.removeValue(forKey: file.path)
                            oversizedScan.removeValue(forKey: file.path)
                            continue
                        }
                        if file.size > existing.offset
                            || (accumulators[file.path] == nil && disposition == .replay)
                        {
                            // A cold tailer with an open turn rewinds to the
                            // anchor even when no new bytes arrived, so recovery
                            // happens at start rather than at the next append.
                            let consumed = readAvailable(
                                file, cursor: &existing, events: &events,
                                budget: &budget, report: &report)
                            nextCursor = existing
                            changed = consumed
                        } else {
                            nextCursor = existing
                        }
                    }
                }
            } else {
                let created = file.creationDate ?? file.modificationDate ?? .distantPast
                let backfill = baselinePolicy == .readExisting
                if backfill || created > state.initializedAt {
                    events.append(
                        .baseline(
                            BaselineEvent(
                                path: file.path, projectID: file.projectID,
                                sessionID: file.sessionID, isSubagent: file.isSubagent,
                                offset: 0,
                                reason: backfill
                                    ? .existingFileFromStart : .newFileFromStart)))
                    if backfill {
                        report.backfilledFiles += 1
                    } else {
                        report.newFilesFromStart += 1
                    }
                    var cursor = makeCursor(
                        file, offset: 0, segmentLines: 0,
                        fingerprint: SourceDigest.sha256Hex(Data()))
                    _ = readAvailable(
                        file, cursor: &cursor, events: &events,
                        budget: &budget, report: &report)
                    nextCursor = cursor
                    changed = true
                } else {
                    guard
                        let reset = baseline(
                            file, reason: .existingFileAtEnd, events: &events,
                            report: &report)
                    else { continue }
                    nextCursor = reset
                    changed = true
                }
            }

            guard deliver(file, events: events, sink: sink, report: &report) else {
                continue
            }
            state.cursors[file.path] = nextCursor
            if changed {
                report.stateChanged = true
            }
        }

        // A cursor is retired only when the walk proved the file no longer
        // exists. An absent root or a partial listing cannot prove deletion,
        // and erasing a read position would re-baseline undelivered appends.
        if scan.isComplete {
            let stale = state.cursors.keys.filter { !livePaths.contains($0) }
            if !stale.isEmpty {
                for path in stale {
                    state.cursors.removeValue(forKey: path)
                    accumulators.removeValue(forKey: path)
                }
                report.stateChanged = true
            }
        }
        return report
    }

    private func baseline(
        _ file: TranscriptFile, reason: BaselineEvent.Reason,
        events: inout [CollectionEvent], report: inout PollReport
    ) -> FileCursor? {
        guard
            let fingerprint = trailingFingerprint(
            path: file.path, offset: file.size, expectedInode: file.inode)
        else {
            report.errors.append("cannot fingerprint \(file.path)")
            return nil
        }
        accumulators.removeValue(forKey: file.path)
        // The scan position describes a line of the file that was just
        // re-identified. Keeping it would let the next append resume mid-way
        // through content that no longer shares that prefix.
        oversizedScan.removeValue(forKey: file.path)
        switch reason {
        case .existingFileAtEnd:
            report.baselinedFiles += 1
        case .newFileFromStart:
            report.newFilesFromStart += 1
        case .existingFileFromStart:
            // The backfill path emits its event and count in the first-seen
            // branch (offset=0); this arm satisfies the switch; normally unreachable.
            report.backfilledFiles += 1
        case .truncatedReset, .identityReset, .fingerprintReset:
            report.resetFiles += 1
        }
        events.append(
            .baseline(
                BaselineEvent(
                    path: file.path, projectID: file.projectID,
                    sessionID: file.sessionID, isSubagent: file.isSubagent,
                    offset: file.size, reason: reason)))
        return makeCursor(
            file, offset: file.size, segmentLines: 0, fingerprint: fingerprint)
    }

    private func makeCursor(
        _ file: TranscriptFile, offset: Int64, segmentLines: Int64,
        fingerprint: String
    ) -> FileCursor {
        FileCursor(
            path: file.path, projectID: file.projectID, sessionID: file.sessionID,
            isSubagent: file.isSubagent, inode: file.inode, offset: offset,
            segmentLines: segmentLines, resumeOffset: offset,
            resumeSegmentLines: segmentLines, fingerprint: fingerprint,
            updatedAt: Date())
    }

    private enum ResumeDisposition: Equatable {
        /// No turn was open at the committed offset; nothing to replay.
        case none
        /// The cursor names an open turn whose anchor is a line boundary.
        case replay
        /// The cursor claims an open turn but cannot name its anchor, so
        /// reading forward from the committed offset would orphan the answer.
        case invalid(String)
    }

    /// Classifies the persisted resume point before any read.
    ///
    /// Cursors written before the resume point existed decode to a point equal
    /// to the committed offset, which is the legitimate "no replay" case. A
    /// cursor that *does* declare an open turn must name a boundary strictly
    /// behind the committed position; anything else is damage, not absence, and
    /// must not degrade into "resume at offset".
    private func resumeDisposition(_ cursor: FileCursor) -> ResumeDisposition {
        let declaresOpenTurn =
            cursor.resumeOffset < cursor.offset
            || cursor.resumeSegmentLines < cursor.segmentLines
        guard declaresOpenTurn else {
            guard cursor.resumeOffset == cursor.offset,
                cursor.resumeSegmentLines == cursor.segmentLines
            else {
                return .invalid(
                    "resume point \(cursor.resumeOffset)/\(cursor.resumeSegmentLines) "
                        + "does not match the committed position "
                        + "\(cursor.offset)/\(cursor.segmentLines)")
            }
            return .none
        }
        guard cursor.resumeOffset >= 0,
            cursor.resumeOffset < cursor.offset,
            cursor.resumeSegmentLines >= 0,
            cursor.resumeSegmentLines < cursor.segmentLines
        else {
            return .invalid(
                "resume point \(cursor.resumeOffset)/\(cursor.resumeSegmentLines) "
                    + "is outside 0..<\(cursor.offset)/0..<\(cursor.segmentLines)")
        }
        guard isLineBoundary(
            path: cursor.path, offset: cursor.resumeOffset, expectedInode: cursor.inode) else {
            return .invalid("resume offset \(cursor.resumeOffset) is not a line boundary")
        }
        return .replay
    }

    /// The resume offset is the start of the anchor line, so the byte before
    /// it must be a newline (or the file start). A cursor whose resume point
    /// landed mid-line would replay from the middle of a record.
    private func isLineBoundary(path: String, offset: Int64, expectedInode: UInt64) -> Bool {
        guard offset > 0,
              let opened = try? openTranscriptFile(path: path, expectedInode: expectedInode)
        else { return offset == 0 }
        defer { PlatformFile.close(opened.descriptor) }
        guard let byte = try? TranscriptPathAccess.read(
            descriptor: opened.descriptor, offset: offset - 1, count: 1) else { return false }
        return byte == Data([0x0A])
    }

    private func accumulator(for file: TranscriptFile) -> TurnAccumulator {
        if let existing = accumulators[file.path] { return existing }
        let accumulator = TurnAccumulator(
            context: TurnAccumulator.Context(
                projectID: file.projectID, sessionID: file.sessionID,
                path: file.path, isSubagent: file.isSubagent))
        accumulators[file.path] = accumulator
        return accumulator
    }

    /// Reads complete lines only, at most the poll's remaining byte budget.
    /// Returns true when the cursor moved.
    ///
    /// When no in-memory accumulator exists and the cursor still points at an
    /// open turn's anchor, reading starts there instead of at `offset`, so a
    /// restart rebuilds the unfinished turn from the transcript. A sink failure
    /// drops the accumulator, which routes the next poll through the same
    /// replay path and keeps an open turn from being orphaned mid-answer.
    private func readAvailable(
        _ file: TranscriptFile, cursor: inout FileCursor,
        events: inout [CollectionEvent], budget: inout Int,
        report: inout PollReport
    ) -> Bool {
        let committedOffset = cursor.offset
        let replaying =
            accumulators[file.path] == nil && resumeDisposition(cursor) == .replay
        var working = cursor
        if replaying {
            working.offset = cursor.resumeOffset
            working.segmentLines = cursor.resumeSegmentLines
        }
        if let scan = oversizedScan[file.path], working.offset == cursor.offset {
            let scanFrontier = working.offset + scan.scannedBytes
            // The source is an append-only log. Growth beyond the captured size
            // is a continuation of that log; shrinkage, or a same-size rewrite
            // with a changed modification date, invalidates the uncommitted scan.
            // The committed cursor fingerprint only covers bytes BEFORE this line,
            // so it cannot detect a rewrite of the still-uncommitted oversized line.
            let scanStillBelongsToThisFileVersion = file.size >= scanFrontier
                && file.size >= scan.observedSize
                && (file.size > scan.observedSize
                    || (scan.modificationDate != nil
                        && file.modificationDate == scan.modificationDate))
            if scanStillBelongsToThisFileVersion {
                let available = file.size - working.offset
                if available > 0, budget > 0 {
                    // Continue searching rather than re-reading the known
                    // newline-free prefix. A zero-length/truncated file is still
                    // validated above even when there is no read budget.
                    let moved = skipOversizedLine(
                        file, cursor: &working, available: available, partialBytes: 0,
                        budget: &budget, events: &events, report: &report)
                    cursor = working
                    return moved
                }
                if budget <= 0 { report.budgetExhausted = true }
                return false
            }
            // Restart at the line start and rebuild from current bytes. Keeping
            // the old count would jump over complete records introduced by an
            // in-place rewrite even though the inode and committed prefix match.
            oversizedScan.removeValue(forKey: file.path)
        }
        let available = file.size - working.offset
        guard available > 0 else { return false }
        guard budget > 0 else {
            report.budgetExhausted = true
            return false
        }
        let opened: TranscriptPathAccess.OpenedFile
        do {
            opened = try openTranscriptFile(path: file.path, expectedInode: file.inode)
        } catch {
            report.errors.append("cannot safely open \(file.path): \(error)")
            return false
        }
        defer { PlatformFile.close(opened.descriptor) }
        guard opened.size >= working.offset else {
            report.errors.append("transcript changed before read: \(file.path)")
            return false
        }

        let data: Data
        do {
            data = try TranscriptPathAccess.read(
                descriptor: opened.descriptor, offset: working.offset,
                count: Int(min(available, Int64(budget))))
            guard !data.isEmpty else { return false }
        } catch {
            report.errors.append("read failed for \(file.path): \(error)")
            return false
        }
        budget -= data.count

        if replaying {
            report.replayedBytes += min(
                Int64(data.count), committedOffset - working.offset)
        }

        guard let lastNewline = data.lastIndex(of: 0x0A) else {
            let moved = skipOversizedLine(
                file, cursor: &working, available: available, partialBytes: data.count,
                budget: &budget, events: &events, report: &report)
            cursor = working
            return moved
        }

        let content = data[data.startIndex..<lastNewline]
        let windowStart = working.offset
        // Preserve only events that predate this read (notably a first-seen
        // baseline). Read-derived candidates are provisional until the source
        // path still resolves to the pinned inode after parsing.
        let readDerivedEventStart = events.count

        var lineCount: Int64 = 0
        var parsedBytes = 0
        var start = content.startIndex
        while true {
            // The runner stages every event of a poll in memory before its
            // durable commit, so the event budget has to bind inside one
            // file's read as well: a file whose parse floods events stops
            // mid-window and the next poll resumes from the parsed position.
            // Crossing the cap by one line's events is the price of parsing
            // in whole lines.
            if report.deliveredEvents + events.count >= maxEventsPerPoll {
                report.budgetExhausted = true
                break
            }
            let end = content[start...].firstIndex(of: 0x0A) ?? content.endIndex
            lineCount += 1
            let segmentLine = working.segmentLines + lineCount
            let lineStart = windowStart + Int64(
                content.distance(from: content.startIndex, to: start))
            let lineEnd = lineStart + Int64(content.distance(from: start, to: end)) + 1
            var line = content[start..<end]
            if line.last == 0x0D {
                line = line.dropLast()
            }
            if !line.isEmpty {
                if line.count > maxLineBytes {
                    report.parseFailures += 1
                    events.append(
                        .parseFailure(
                            ParseFailure(
                                path: file.path, sessionID: file.sessionID,
                                segmentLine: segmentLine,
                                detail: "line exceeds \(maxLineBytes) bytes")))
                } else {
                    do {
                        let entry = try TranscriptLineParser.parse(Data(line))
                        events.append(
                            contentsOf: accumulator(for: file).ingest(
                                entry, segmentLine: segmentLine))
                    } catch {
                        report.parseFailures += 1
                        events.append(
                            .parseFailure(
                                ParseFailure(
                                    path: file.path, sessionID: file.sessionID,
                                    segmentLine: segmentLine,
                                    detail: String(describing: error))))
                    }
                }
            }
            advanceResume(
                &working, file: file, segmentLine: segmentLine,
                lineStart: lineStart, lineEnd: lineEnd)
            parsedBytes = content.distance(from: content.startIndex, to: end) + 1
            if end == content.endIndex { break }
            start = content.index(after: end)
        }

        // A budget stop leaves the rest of the window unparsed: those bytes
        // stay behind the cursor and are re-read (and re-charged) by the next
        // poll, so `readBytes` counts what the cursor consumed, like the
        // complete-window case where it equals `consumed`.
        guard parsedBytes > 0 else { return false }
        let newOffset = windowStart + Int64(parsedBytes)
        guard let fingerprint = trailingFingerprint(
            path: file.path, offset: newOffset, expectedInode: file.inode)
        else {
            report.errors.append("cannot fingerprint \(file.path) after read")
            if events.count > readDerivedEventStart {
                events.removeSubrange(readDerivedEventStart..<events.count)
            }
            // Parsing may have mutated the open-turn accumulator before the
            // final path/inode check. Discard it so the next poll rebuilds from
            // the durable replay offset instead of delivering or duplicating
            // candidates from an identity that no longer verifies.
            accumulators.removeValue(forKey: file.path)
            oversizedScan.removeValue(forKey: file.path)
            return false
        }
        working.offset = newOffset
        working.segmentLines += lineCount
        working.fingerprint = fingerprint
        working.updatedAt = Date()
        cursor = working
        report.readFiles += 1
        report.readBytes += Int64(parsedBytes)
        return true
    }

    /// A single line longer than one poll window would otherwise stall the
    /// file forever. Search for its newline up to `maxLineBytes`, spending the
    /// poll's remaining byte budget on the scan as well: the search reads the
    /// same disk the tail reads. When the budget ends mid-line, the scan
    /// position is remembered for the next poll; past `maxLineBytes`, one
    /// window's worth of scanned bytes is dropped with a parse failure so the
    /// stream still progresses.
    ///
    /// The drop commits at the scan frontier, not one window past the line
    /// start: everything scanned so far is known to hold no newline, so
    /// re-committing it would only be scanned again. The resume floor moves to
    /// that frontier with it — a committed position whose resume point stayed
    /// behind on the (unparseable) line start is read as "an open turn is
    /// there", and every poll would replay the line from its first byte and
    /// land back on the same frontier: the file never advances past the line.
    private func skipOversizedLine(
        _ file: TranscriptFile, cursor: inout FileCursor, available: Int64,
        partialBytes: Int, budget: inout Int,
        events: inout [CollectionEvent],
        report: inout PollReport
    ) -> Bool {
        let lineStart = cursor.offset
        let pending = oversizedScan[file.path]?.scannedBytes
        // A line that stops at the end of the file is incomplete, not
        // oversized: more bytes may still arrive, and re-reading from the line
        // start is exactly what parses it once they do. Only a line that
        // continues past what this poll could read is handled as too long.
        guard pending != nil || available > Int64(partialBytes) else {
            return false
        }
        // The window just read was itself searched for a newline and had none,
        // so its bytes count as scanned; a resumed scan picks up where the
        // previous poll stopped instead of re-reading that prefix.
        let alreadyScanned = (pending ?? 0) + Int64(partialBytes)
        let lineAllowance = max(0, Int64(maxLineBytes) - alreadyScanned)
        let scanLimit = min(lineAllowance, Int64(max(0, budget)))
        var scanned: Int64 = 0
        var charged: Int64 = 0
        var afterNewline: Int64?
        if scanLimit > 0 {
            let found = findNewline(
                path: file.path, from: lineStart + alreadyScanned,
                limit: scanLimit, expectedInode: file.inode)
            afterNewline = found.position
            scanned = found.scanned
            charged = found.charged
            budget -= Int(charged)
        }
        if let afterNewline {
            oversizedScan.removeValue(forKey: file.path)
            guard
                let fingerprint = trailingFingerprint(
                    path: file.path, offset: afterNewline, expectedInode: file.inode)
            else {
                report.errors.append("cannot fingerprint \(file.path) after skip")
                return false
            }
            cursor.offset = afterNewline
            cursor.segmentLines += 1
            cursor.fingerprint = fingerprint
            cursor.updatedAt = Date()
            advanceResume(
                &cursor, file: file, segmentLine: cursor.segmentLines,
                lineStart: lineStart, lineEnd: afterNewline)
            report.parseFailures += 1
            report.readFiles += 1
            // Bytes actually read this poll: the window plus the scan.
            report.readBytes += Int64(partialBytes) + charged
            events.append(
                .parseFailure(
                    ParseFailure(
                        path: file.path, sessionID: file.sessionID,
                        segmentLine: cursor.segmentLines,
                        detail: "line exceeds poll window")))
            return true
        }
        if alreadyScanned + scanned >= Int64(maxLineBytes) {
            oversizedScan.removeValue(forKey: file.path)
            // Every byte before the frontier has been searched and holds no
            // newline: commit exactly there. The frontier is also what a cold
            // start re-derives from the same prefix, so a restart lands on the
            // same position instead of rescanning dropped bytes.
            let advance = min(alreadyScanned + scanned, available)
            guard advance > 0 else { return false }
            guard
                let fingerprint = trailingFingerprint(
                    path: file.path, offset: lineStart + advance, expectedInode: file.inode)
            else {
                report.errors.append("cannot fingerprint \(file.path) after skip")
                return false
            }
            cursor.offset = lineStart + advance
            cursor.segmentLines += 1
            cursor.fingerprint = fingerprint
            cursor.updatedAt = Date()
            // The drop lands mid-line, and that is the durable statement: the
            // bytes behind this position were dropped, so the resume floor
            // moves here ("continue, nothing to replay"). Leaving it on the
            // line start would ask the next cold start to replay a line that is
            // known to be unparseable. The cost is that a turn open when the
            // line began cannot be rebuilt after a restart — its prompt lies
            // behind bytes that no longer parse — which is why the in-memory
            // accumulator is kept for the rest of this process.
            cursor.resumeOffset = cursor.offset
            cursor.resumeSegmentLines = cursor.segmentLines
            report.parseFailures += 1
            report.readFiles += 1
            report.readBytes += Int64(partialBytes) + charged
            events.append(
                .parseFailure(
                    ParseFailure(
                        path: file.path, sessionID: file.sessionID,
                        segmentLine: cursor.segmentLines,
                        detail: "line exceeds \(maxLineBytes) bytes; "
                            + "\(advance) bytes dropped")))
            return true
        }
        oversizedScan[file.path] = OversizedScan(
            scannedBytes: alreadyScanned + scanned,
            observedSize: file.size,
            modificationDate: file.modificationDate)
        if budget <= 0 { report.budgetExhausted = true }
        return false
    }

    /// Moves the replay floor: a newly opened anchor pins it to that line's
    /// start; outside any turn it advances past the consumed line.
    private func advanceResume(
        _ cursor: inout FileCursor, file: TranscriptFile,
        segmentLine: Int64, lineStart: Int64, lineEnd: Int64
    ) {
        guard let anchorLine = accumulators[file.path]?.openAnchorSegmentLine else {
            cursor.resumeOffset = lineEnd
            cursor.resumeSegmentLines = segmentLine
            return
        }
        if anchorLine == segmentLine {
            cursor.resumeOffset = lineStart
            cursor.resumeSegmentLines = segmentLine - 1
        }
    }

    private func openTranscriptFile(
        path: String, expectedInode: UInt64
    ) throws -> TranscriptPathAccess.OpenedFile {
        let rootFD = try TranscriptPathAccess.openDirectoryPathNoFollow(scanRoot.path)
        defer { PlatformFile.close(rootFD) }
        let relative = try TranscriptPathAccess.relativePath(path, under: scanRoot)
        return try TranscriptPathAccess.openFile(
            rootDirectoryFD: rootFD, relativePath: relative, expectedInode: expectedInode)
    }

    private func findNewline(
        path: String, from offset: Int64, limit: Int64, expectedInode: UInt64
    ) -> (position: Int64?, scanned: Int64, charged: Int64) {
        guard offset >= 0, limit >= 0,
              let opened = try? openTranscriptFile(path: path, expectedInode: expectedInode)
        else { return (nil, 0, 0) }
        defer { PlatformFile.close(opened.descriptor) }
        var scanned: Int64 = 0
        // Bytes actually taken off disk. A chunk whose newline lands early is
        // still read in full, so this is what the poll budget must be charged:
        // charging `scanned` instead would leave the next file a budget larger
        // than the disk work that remains.
        var charged: Int64 = 0
        while scanned < limit {
            let count = Int(min(1 << 20, limit - scanned))
            guard let chunk = try? TranscriptPathAccess.read(
                descriptor: opened.descriptor, offset: offset + scanned, count: count),
                !chunk.isEmpty else { return (nil, scanned, charged) }
            charged += Int64(chunk.count)
            if let newline = chunk.firstIndex(of: 0x0A) {
                let found = Int64(chunk.distance(from: chunk.startIndex, to: newline)) + 1
                return (offset + scanned + found, scanned + found, charged)
            }
            scanned += Int64(chunk.count)
        }
        return (nil, scanned, charged)
    }

    private func trailingFingerprint(
        path: String, offset: Int64, expectedInode: UInt64
    ) -> String? {
        if let trailingFingerprintOverride {
            return trailingFingerprintOverride(path, offset, expectedInode)
        }
        guard offset >= 0 else { return nil }
        if offset == 0 { return SourceDigest.sha256Hex(Data()) }
        let window: Int64 = 256
        let start = max(0, offset - window)
        guard let opened = try? openTranscriptFile(path: path, expectedInode: expectedInode)
        else { return nil }
        defer { PlatformFile.close(opened.descriptor) }
        guard let data = try? TranscriptPathAccess.read(
            descriptor: opened.descriptor, offset: start, count: Int(offset - start)),
            data.count == Int(offset - start) else { return nil }
        return SourceDigest.sha256Hex(data)
    }

    private func deliver(
        _ file: TranscriptFile, events: [CollectionEvent], sink: Sink,
        report: inout PollReport
    ) -> Bool {
        guard !events.isEmpty else { return true }
        do {
            try sink(events)
            report.deliveredEvents += events.count
            return true
        } catch {
            report.errors.append("sink failed for \(file.path): \(error)")
            accumulators.removeValue(forKey: file.path)
            return false
        }
    }
}
