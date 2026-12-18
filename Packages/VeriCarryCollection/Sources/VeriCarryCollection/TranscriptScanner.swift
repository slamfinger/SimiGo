#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

public struct TranscriptFile: Sendable, Equatable {
    public let path: String
    public let projectID: String
    public let sessionID: String
    public let isSubagent: Bool
    public let size: Int64
    public let inode: UInt64
    public let creationDate: Date?
    public let modificationDate: Date?
}

/// Outcome of one walk over the transcript tree.
///
/// An unreadable directory and an empty one both yield no files, so a missing
/// file proves deletion only when the walk listed every directory. Retiring
/// cursors from a partial view would erase read positions whose transcripts
/// were never fully delivered.
public enum TranscriptScanResult: Sendable, Equatable {
    /// The whole tree was listed successfully.
    case complete([TranscriptFile])
    /// The scan root does not exist, so nothing can be proven stale.
    case absent
    /// At least one directory could not be listed; `files` is what was
    /// visible, and every stored cursor must survive this poll.
    case partial(files: [TranscriptFile], errors: [String])

    public var files: [TranscriptFile] {
        switch self {
        case .complete(let files):
            return files
        case .absent:
            return []
        case .partial(let files, _):
            return files
        }
    }

    public var errors: [String] {
        guard case .partial(_, let errors) = self else { return [] }
        return errors
    }

    /// Only a complete walk distinguishes "deleted" from "temporarily
    /// unreadable"; stale cursors may be retired from this outcome alone.
    public var isComplete: Bool {
        guard case .complete = self else { return false }
        return true
    }
}

/// Finds the transcript files Qoder itself writes:
///   <root>/<project>/<session>.jsonl
///   <root>/<project>/<session>/subagents/<agent>.jsonl
public struct TranscriptScanner {
    public let root: URL
    /// A walk that stops at a budget is partial, never complete: a short list
    /// cannot prove that an unlisted file was deleted.
    public let maxScannedFiles: Int
    public let maxVisitedEntries: Int

    /// Resume watermarks left by the previous walk, keyed by directory
    /// path: the name of the entry that walk stopped *on*, i.e. the next
    /// entry that has not been handled yet. The next walk skips — without
    /// charging — the entries before that name and then handles the named
    /// entry itself, so a budget wall never skips work it still owes: files
    /// behind it get their turn within a few polls, and a budget that stops
    /// inside a session's subagents leaves the watermark on that session so
    /// the directory is reopened. A watermark whose entry has vanished marks
    /// the listing not-fully-walked (never complete); the next walk starts
    /// it over. The tailer keeps the scanner across polls, which is what
    /// carries this state forward.
    var resumeWatermarks: [String: String] = [:]

    /// The same watermark one level up: the name of the root entry (project
    /// directory) the previous walk stopped on, i.e. the first project that has
    /// not been walked yet. Without it a budget-stopped root walk restarts at
    /// the first project on every poll and charges that project's entries
    /// again, so a root with more entries than one budget covers never reaches
    /// the projects behind the wall.
    var rootResumeWatermark: String?

    /// Bound to the opened directory descriptor, not inferred from path text.
    /// A mismatch stops the walk before any persisted cursor or watermark is used.
    var rootIdentity: TranscriptScanRootIdentity?
    private(set) var rootIdentityMismatch = false

    /// Entries the latest walk saw but did not re-process because a resume
    /// watermark skipped them. They are live as of this walk — a complete
    /// walk that skipped processed entries still proves that everything it
    /// skipped exists — so the tailer unions them into the live set and
    /// never retires their cursors as deleted.
    public private(set) var skippedLivePaths: [String] = []

    private static let resourceKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
        .fileSizeKey, .creationDateKey, .contentModificationDateKey,
    ]

    public init(root: URL, maxScannedFiles: Int = 4_096,
                maxVisitedEntries: Int = 16_384,
                resumeWatermarks: [String: String] = [:],
                rootResumeWatermark: String? = nil,
                rootIdentity: TranscriptScanRootIdentity? = nil) {
        self.root = URL(
            fileURLWithPath: TranscriptPathAccess.canonicalPath(root.path),
            isDirectory: true)
        self.maxScannedFiles = max(0, maxScannedFiles)
        self.maxVisitedEntries = max(0, maxVisitedEntries)
        self.resumeWatermarks = resumeWatermarks
        self.rootResumeWatermark = rootResumeWatermark
        self.rootIdentity = rootIdentity
    }

    /// A lazy directory iterator. `FileManager.contentsOfDirectory` reads
    /// the whole directory — entries and their attribute fetches — into an
    /// array before a single one can be charged to the scan budget, so the
    /// budgets only bounded the walk over an already-allocated array, not
    /// the read itself. readdir yields one entry at a time: when the budget
    /// stops the walk, the listing stops with it. Hidden entries (leading
    /// dot, including `.` and `..`) are never produced, matching the
    /// `.skipsHiddenFiles` behavior this replaces.
    ///
    /// Deliberately an `IteratorProtocol` and not a `Sequence`: an open
    /// directory handle is a one-shot stream. A exhausted iterator returns
    /// nil forever, so there is no "second iteration reads as a complete
    /// scan of an empty directory" shape to trip over.
    private final class DirectoryEntries: IteratorProtocol {
        /// Set when the descriptor-relative directory could not be opened, or
        /// when the listing failed mid-stream. Absence is POSIXError(.ENOENT).
        private(set) var error: Error?

        private var listing: PlatformFile.DirectoryList?
        private let directory: URL

        init(
            rootDirectoryFD: PlatformDescriptor, relativePath: String, directory: URL
        ) {
            self.directory = directory
            let descriptor: PlatformDescriptor
            do {
                descriptor = try TranscriptPathAccess.openDirectory(
                    rootDirectoryFD: rootDirectoryFD, relativePath: relativePath)
            } catch {
                self.error = error
                return
            }
            do {
                listing = try PlatformFile.DirectoryList(descriptor)
            } catch {
                self.error = TranscriptPathAccess.posix(error)
                return
            }
        }

        func next() -> URL? {
            guard let listing, error == nil else { return nil }
            while true {
                let name: String?
                do {
                    name = try listing.next()
                } catch {
                    self.error = TranscriptPathAccess.posix(error)
                    return nil
                }
                guard let name else { return nil }
                guard !name.hasPrefix(".") else { continue }
                return directory.appendingPathComponent(name)
            }
        }
    }

    /// Walks the root, leaving resume watermarks for the next walk (see
    /// `resumeWatermarks`). Mutating: the watermarks live on the scanner,
    /// which the tailer keeps across polls.
    public mutating func scan() -> TranscriptScanResult {
        skippedLivePaths = []
        rootIdentityMismatch = false
        let rootDirectoryFD: PlatformDescriptor
        do {
            rootDirectoryFD = try TranscriptPathAccess.openDirectoryPathNoFollow(root.path)
        } catch {
            if isNoSuchFileError(error) { return .absent }
            return .partial(
                files: [], errors: ["cannot safely open scan root \(root.path): \(error)"])
        }
        defer { PlatformFile.close(rootDirectoryFD) }

        guard let rootInfo = try? PlatformFile.identity(of: rootDirectoryFD) else {
            return .partial(
                files: [],
                errors: ["cannot identify opened scan root \(root.path)"])
        }
        let openedRootIdentity = TranscriptScanRootIdentity(
            canonicalPath: root.path,
            device: rootInfo.device,
            inode: rootInfo.inode)
        if let expectedRootIdentity = rootIdentity,
           expectedRootIdentity != openedRootIdentity {
            rootIdentityMismatch = true
            return .partial(
                files: [],
                errors: ["scan root identity mismatch for \(root.path); refusing persisted cursors and watermarks"])
        }
        rootIdentity = openedRootIdentity

        let projectIterator = DirectoryEntries(
            rootDirectoryFD: rootDirectoryFD, relativePath: "", directory: root)
        if let openError = projectIterator.error {
            if isNoSuchFileError(openError) { return .absent }
            return .partial(
                files: [], errors: ["cannot list \(root.path): \(openError)"])
        }

        var errors: [String] = []
        var visitedEntries = 0
        var budgetError: String?
        func chargeEntry() -> Bool {
            visitedEntries += 1
            guard visitedEntries <= maxVisitedEntries else {
                budgetError = "scan entry budget exceeded (\(maxVisitedEntries)); "
                    + "remaining directories were not walked"
                return false
            }
            return true
        }

        var files: [TranscriptFile] = []
        // Resume where the previous root walk stopped: the projects before the
        // watermark were walked already, so they are skipped without charging
        // and left in `skippedLivePaths` (a directory that was seen keeps every
        // cursor beneath it). The budget then goes to projects that have never
        // had a turn instead of to the same head of the listing.
        var rootResume = rootResumeWatermark
        var pendingProject: String?
        projectLoop: while let project = projectIterator.next() {
            if let resume = rootResume {
                if project.lastPathComponent == resume {
                    rootResume = nil
                } else {
                    skippedLivePaths.append(project.path)
                    continue
                }
            }
            pendingProject = project.lastPathComponent
            guard chargeEntry() else { break }
            guard
                let projectValues = try? project.resourceValues(
                    forKeys: Self.resourceKeys)
            else {
                errors.append("cannot read attributes for \(project.path)")
                continue
            }
            guard projectValues.isDirectory == true, projectValues.isSymbolicLink != true
            else { continue }
            let projectID = project.lastPathComponent
            let childIterator = DirectoryEntries(
                rootDirectoryFD: rootDirectoryFD, relativePath: projectID, directory: project)
            if let openError = childIterator.error {
                errors.append("cannot list \(project.path): \(openError)")
                continue
            }
            // Resume where the previous walk of this listing stopped: skip
            // the entries it already processed without charging them, so the
            // budget is spent on entries that have never had a turn. The
            // watermark names the next unhandled entry, not the last handled
            // one, so the entry the budget refused is handled first next time.
            var childResume = resumeWatermarks[project.path]
            var pendingChild: String?
            while let child = childIterator.next() {
                if let resume = childResume {
                    if child.lastPathComponent == resume {
                        childResume = nil
                    } else {
                        skippedLivePaths.append(child.path)
                        continue
                    }
                }
                pendingChild = child.lastPathComponent
                guard chargeEntry() else {
                    resumeWatermarks[project.path] = pendingChild
                    break projectLoop
                }
                guard files.count < maxScannedFiles else {
                    budgetError = "scan file budget exceeded (\(maxScannedFiles)); "
                        + "remaining files were not walked"
                    resumeWatermarks[project.path] = pendingChild
                    break projectLoop
                }
                guard
                    let values = try? child.resourceValues(forKeys: Self.resourceKeys)
                else {
                    errors.append("cannot read attributes for \(child.path)")
                    continue
                }
                guard values.isSymbolicLink != true else { continue }
                if values.isRegularFile == true, child.pathExtension == "jsonl" {
                    if let file = makeFile(
                        child, rootDirectoryFD: rootDirectoryFD, projectID: projectID,
                        sessionID: child.deletingPathExtension().lastPathComponent,
                        isSubagent: false)
                    {
                        files.append(file)
                    } else {
                        errors.append("cannot read attributes for \(child.path)")
                    }
                } else if values.isDirectory == true {
                    let subagents = child.appendingPathComponent(
                        "subagents", isDirectory: true)
                    // Most sessions have no subagents. Treat only a real
                    // no-such-file result as absence; permission and I/O
                    // failures make the scan partial and preserve cursors.
                    let subagentValues: URLResourceValues
                    do {
                        subagentValues = try subagents.resourceValues(
                            forKeys: Self.resourceKeys)
                    } catch {
                        if !isNoSuchFileError(error) {
                            errors.append(
                                "cannot inspect \(subagents.path): \(error)")
                        }
                        continue
                    }
                    // Missing is the normal case. A symlink or a non-directory
                    // is never traversed, even if its target is a real directory.
                    guard subagentValues.isSymbolicLink != true,
                          subagentValues.isDirectory == true
                    else { continue }

                    let agentIterator: DirectoryEntries
                    do {
                        let subagentValues = try subagents.resourceValues(
                            forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                        // The directory entry itself must be a real directory.
                        // A symlink is never opened even if its target is one.
                        guard subagentValues.isDirectory == true,
                              subagentValues.isSymbolicLink != true else {
                            continue
                        }
                        agentIterator = DirectoryEntries(
                            rootDirectoryFD: rootDirectoryFD,
                            relativePath: try TranscriptPathAccess.relativePath(subagents.path, under: root),
                            directory: subagents)
                    } catch {
                        if !isNoSuchFileError(error) {
                            errors.append("cannot list \(subagents.path): \(error)")
                        }
                        continue
                    }
                    if let openError = agentIterator.error {
                        if !isNoSuchFileError(openError) {
                            errors.append("cannot list \(subagents.path): \(openError)")
                        }
                        continue
                    }
                    // Main files and subagent files spend the same two
                    // budgets: every surfaced entry is charged and the file
                    // cap is rechecked, exactly like the session layer above.
                    // The resume watermark works like the session layer's.
                    var agentResume = resumeWatermarks[subagents.path]
                    var pendingAgent: String?
                    while let agent = agentIterator.next() {
                        if let resume = agentResume {
                            if agent.lastPathComponent == resume {
                                agentResume = nil
                            } else {
                                skippedLivePaths.append(agent.path)
                                continue
                            }
                        }
                        pendingAgent = agent.lastPathComponent
                        guard chargeEntry() else {
                            resumeWatermarks[subagents.path] = pendingAgent
                            resumeWatermarks[project.path] = child.lastPathComponent
                            break projectLoop
                        }
                        guard files.count < maxScannedFiles else {
                            budgetError = "scan file budget exceeded (\(maxScannedFiles)); "
                                + "remaining files were not walked"
                            resumeWatermarks[subagents.path] = pendingAgent
                            resumeWatermarks[project.path] = child.lastPathComponent
                            break projectLoop
                        }
                        guard agent.pathExtension == "jsonl" else { continue }
                        guard
                            let agentValues = try? agent.resourceValues(
                                forKeys: Self.resourceKeys)
                        else {
                            errors.append("cannot read attributes for \(agent.path)")
                            continue
                        }
                        guard agentValues.isRegularFile == true,
                            agentValues.isSymbolicLink != true
                        else { continue }
                        if let file = makeFile(
                            agent, rootDirectoryFD: rootDirectoryFD, projectID: projectID,
                            sessionID: child.lastPathComponent, isSubagent: true)
                        {
                            files.append(file)
                        } else {
                            errors.append("cannot read attributes for \(agent.path)")
                        }
                    }
                    if let readError = agentIterator.error {
                        errors.append("cannot list \(subagents.path): \(readError)")
                        resumeWatermarks[subagents.path] = pendingAgent
                        resumeWatermarks[project.path] = child.lastPathComponent
                    } else if agentResume != nil {
                        // The watermark entry is gone; this listing was not
                        // fully walked, so it must not count as complete.
                        errors.append(
                            "scan resume entry not found in \(subagents.path); "
                                + "the next walk starts it over")
                        resumeWatermarks[subagents.path] = nil
                    } else {
                        resumeWatermarks[subagents.path] = nil
                    }
                }
            }
            if let readError = childIterator.error {
                errors.append("cannot list \(project.path): \(readError)")
                resumeWatermarks[project.path] = pendingChild
            } else if childResume != nil {
                errors.append(
                    "scan resume entry not found in \(project.path); "
                        + "the next walk starts it over")
                resumeWatermarks[project.path] = nil
            } else {
                resumeWatermarks[project.path] = nil
            }
        }
        if let readError = projectIterator.error {
            errors.append("cannot list \(root.path): \(readError)")
            rootResumeWatermark = pendingProject
        } else if budgetError != nil {
            // The walk stopped at a budget wall with `pendingProject` still
            // owed; the next walk starts there instead of at the first project.
            rootResumeWatermark = pendingProject
        } else if rootResume != nil {
            // The watermark entry is gone: this listing was not fully walked, so
            // it must not count as complete. The next walk starts it over.
            errors.append(
                "scan resume entry not found in \(root.path); the next walk starts it over")
            rootResumeWatermark = nil
        } else {
            rootResumeWatermark = nil
        }

        if let budgetError { errors.append(budgetError) }
        let sorted = files.sorted { $0.path < $1.path }
        if errors.isEmpty {
            // A complete walk leaves nothing pending; drop stale keys for
            // directories that no longer exist.
            resumeWatermarks.removeAll()
            rootResumeWatermark = nil
        }
        return errors.isEmpty ? .complete(sorted) : .partial(files: sorted, errors: errors)
    }

    private func isNoSuchFileError(_ error: Error) -> Bool {
        let value = error as NSError
        if value.domain == NSPOSIXErrorDomain,
            value.code == POSIXErrorCode.ENOENT.rawValue
        {
            return true
        }
        if value.domain == NSCocoaErrorDomain,
            value.code == NSFileNoSuchFileError
                || value.code == NSFileReadNoSuchFileError
        {
            return true
        }
        return false
    }

    private func makeFile(
        _ url: URL, rootDirectoryFD: PlatformDescriptor, projectID: String, sessionID: String,
        isSubagent: Bool
    ) -> TranscriptFile? {
        do {
            let relative = try TranscriptPathAccess.relativePath(url.path, under: root)
            let opened = try TranscriptPathAccess.openFile(
                rootDirectoryFD: rootDirectoryFD, relativePath: relative)
            defer { PlatformFile.close(opened.descriptor) }
            return TranscriptFile(
                path: url.path, projectID: projectID, sessionID: sessionID,
                isSubagent: isSubagent, size: opened.size, inode: opened.inode,
                creationDate: opened.creationDate, modificationDate: opened.modificationDate)
        } catch {
            return nil
        }
    }
}
