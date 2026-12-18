#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Durable read position for one transcript file.
///
/// `offset` is always a line boundary, so a restart never re-parses a partial
/// line twice. `fingerprint` is a digest of the bytes immediately before
/// `offset`; together with `inode` it detects a rewritten or replaced file that
/// merely kept its size, which a size-only cursor would silently trust.
///
/// `resumeOffset` is the start of the line that opened the still-open turn (or
/// `offset` when no turn is open). A cold tailer re-reads from there so turn
/// state is rebuilt from the transcript itself instead of a serialized
/// checkpoint: parent chain, compaction boundary, message snapshots, terminals,
/// and interrupt marks all replay deterministically from the same source.
public struct FileCursor: Codable, Sendable, Equatable {
    public var path: String
    public var projectID: String
    public var sessionID: String
    public var isSubagent: Bool
    public var inode: UInt64
    public var offset: Int64
    public var segmentLines: Int64
    public var resumeOffset: Int64
    /// Segment lines consumed before the line at `resumeOffset`, so replay
    /// continues numbering as if the file had been read in one pass.
    public var resumeSegmentLines: Int64
    public var fingerprint: String
    public var updatedAt: Date

    public init(
        path: String, projectID: String, sessionID: String, isSubagent: Bool,
        inode: UInt64, offset: Int64, segmentLines: Int64,
        resumeOffset: Int64? = nil, resumeSegmentLines: Int64? = nil,
        fingerprint: String, updatedAt: Date
    ) {
        self.path = path
        self.projectID = projectID
        self.sessionID = sessionID
        self.isSubagent = isSubagent
        self.inode = inode
        self.offset = offset
        self.segmentLines = segmentLines
        self.resumeOffset = resumeOffset ?? offset
        self.resumeSegmentLines = resumeSegmentLines ?? segmentLines
        self.fingerprint = fingerprint
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case path, projectID, sessionID, isSubagent, inode, offset, segmentLines
        case resumeOffset, resumeSegmentLines, fingerprint, updatedAt
    }

    /// Cursors written before the resume point existed carry no open-turn
    /// information; they decode to "no replay" rather than re-reading history.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        projectID = try container.decode(String.self, forKey: .projectID)
        sessionID = try container.decode(String.self, forKey: .sessionID)
        isSubagent = try container.decode(Bool.self, forKey: .isSubagent)
        inode = try container.decode(UInt64.self, forKey: .inode)
        offset = try container.decode(Int64.self, forKey: .offset)
        segmentLines = try container.decode(Int64.self, forKey: .segmentLines)
        resumeOffset =
            try container.decodeIfPresent(Int64.self, forKey: .resumeOffset) ?? offset
        resumeSegmentLines =
            try container.decodeIfPresent(Int64.self, forKey: .resumeSegmentLines)
            ?? segmentLines
        fingerprint = try container.decode(String.self, forKey: .fingerprint)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }
}

public struct TranscriptScanRootIdentity: Codable, Sendable, Equatable {
    /// Canonical path and filesystem object identity of the directory that was
    /// actually opened for scanning. Path alone cannot distinguish replacement
    /// of a directory at the same location.
    public let canonicalPath: String
    public let device: UInt64
    public let inode: UInt64

    public init(canonicalPath: String, device: UInt64, inode: UInt64) {
        self.canonicalPath = canonicalPath
        self.device = device
        self.inode = inode
    }
}

public struct CursorState: Codable, Sendable, Equatable {
    /// Files that already existed at this instant are opened at EOF, never
    /// backfilled. Files created afterwards are read from their first byte.
    public var initializedAt: Date
    public var cursors: [String: FileCursor]
    /// The baseline policy these cursors were built under. A cursor made by
    /// `skip_existing` sits at EOF, so switching to `read_existing` would keep
    /// skipping exactly the content the new policy promises to collect. When
    /// the stored policy differs, the cursors are retired and the files are
    /// re-read from their first byte; the candidate keys are stable, so the
    /// inbox absorbs the replay instead of duplicating it.
    public var policy: String?
    /// The root filesystem object that produced these cursors and watermarks.
    /// Missing in older cursor JSON; a legacy state binds on its first safe scan.
    public var scanRootIdentity: TranscriptScanRootIdentity?
    /// Directory-level scan positions are part of the durable read position,
    /// not process-local scheduler state. Persisting them beside file cursors
    /// lets a restarted tailer continue a budget-stopped walk.
    public var scannerResumeWatermarks: [String: String]?
    public var scannerRootResumeWatermark: String?

    public init(
        initializedAt: Date, cursors: [String: FileCursor] = [:],
        policy: String? = nil,
        scanRootIdentity: TranscriptScanRootIdentity? = nil,
        scannerResumeWatermarks: [String: String]? = nil,
        scannerRootResumeWatermark: String? = nil
    ) {
        self.initializedAt = initializedAt
        self.cursors = cursors
        self.policy = policy
        self.scanRootIdentity = scanRootIdentity
        self.scannerResumeWatermarks = scannerResumeWatermarks
        self.scannerRootResumeWatermark = scannerRootResumeWatermark
    }
}

/// Pre-inbox cursor format. It is read once when a Slice 2 state directory is
/// migrated into the durable inbox; everything after that uses the inbox.
///
/// Loading distinguishes absence from damage: a missing file is a first start,
/// while an unreadable or undecodable one throws. Treating damage as absence
/// would let the collector silently re-baseline transcripts whose contents
/// were never reliably delivered.
public final class FileCursorStore {
    public let fileURL: URL

    /// A bounded durable checkpoint: enough for the normal 4,096-file inventory,
    /// while refusing corrupted or attacker-grown state before unbounded reads.
    static let maximumCursorStateBytes = 8 * 1024 * 1024
    static let maximumCursorCount = 4_096
    static let maximumResumeWatermarkCount = 16_384

    public init(directoryURL: URL) {
        self.fileURL = directoryURL.appendingPathComponent("cursor.json")
    }

    public func load() throws -> CursorState? {
        // lstat + Data(contentsOf:) would leave a pathname race in which a
        // checked regular file could be replaced by a symlink before the read.
        // Open once without following the final component, then validate and
        // consume bytes through that same descriptor.
        let directory: PlatformDescriptor
        do {
            directory = try PlatformFile.openDirectory(
                fileURL.deletingLastPathComponent().path)
        } catch PlatformFileError.notFound {
            return nil
        } catch {
            throw CollectionStateFailure.unreadableState(
                path: fileURL.path,
                detail: "cannot open cursor directory: \(error)")
        }
        defer { PlatformFile.close(directory) }
        let descriptor: PlatformDescriptor
        do {
            descriptor = try PlatformFile.openFile(
                named: fileURL.lastPathComponent, in: directory,
                create: false, exclusive: false, writable: false)
        } catch PlatformFileError.notFound {
            return nil
        } catch {
            throw CollectionStateFailure.unreadableState(
                path: fileURL.path,
                detail: "cannot open cursor without following links: \(error)")
        }
        defer { PlatformFile.close(descriptor) }

        guard let info = try? PlatformFile.identity(of: descriptor),
              info.isRegular,
              PlatformFile.isOwnedByCurrentUser(info),
              info.linkCount == 1,
              info.size >= 0,
              info.size <= Int64(Self.maximumCursorStateBytes)
        else {
            throw CollectionStateFailure.unreadableState(
                path: fileURL.path,
                detail: "cursor is not a regular owned file with link count one or exceeds the maximum cursor-state byte limit")
        }

        let data: Data
        do {
            data = try PlatformFile.read(
                descriptor, offset: 0, limit: Self.maximumCursorStateBytes)
        } catch {
            throw CollectionStateFailure.unreadableState(
                path: fileURL.path, detail: "cannot read cursor: \(error)")
        }
        guard data.count <= Self.maximumCursorStateBytes else {
            throw CollectionStateFailure.unreadableState(
                path: fileURL.path,
                detail: "cursor state grew beyond the maximum cursor-state byte limit while reading")
        }

        let state: CursorState
        do {
            state = try JSONDecoder().decode(CursorState.self, from: data)
        } catch {
            throw CollectionStateFailure.corruptLegacyCursor(
                path: fileURL.path, detail: String(describing: error))
        }
        guard state.cursors.count <= Self.maximumCursorCount,
              (state.scannerResumeWatermarks?.count ?? 0) <= Self.maximumResumeWatermarkCount
        else {
            throw CollectionStateFailure.corruptLegacyCursor(
                path: fileURL.path,
                detail: "cursor state exceeds the maximum cursor or scanner-watermark count")
        }
        return state
    }

    public func save(_ state: CursorState) throws {
        guard state.cursors.count <= Self.maximumCursorCount,
              (state.scannerResumeWatermarks?.count ?? 0) <= Self.maximumResumeWatermarkCount
        else {
            throw CollectionStateFailure.unreadableState(
                path: fileURL.path,
                detail: "cursor state exceeds the maximum tracked cursor or scanner-watermark count")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        guard data.count <= Self.maximumCursorStateBytes else {
            throw CollectionStateFailure.unreadableState(
                path: fileURL.path,
                detail: "cursor state exceeds the maximum cursor-state byte limit (\(Self.maximumCursorStateBytes))")
        }
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        // Atomic replacement never opens an existing cursor target. Apply the
        // restrictive mode through a no-follow descriptor as well, so a late
        // symlink swap cannot redirect chmod to an external file.
        try data.write(to: fileURL, options: [.atomic])
        let parent: PlatformDescriptor
        do {
            parent = try PlatformFile.openDirectory(directory.path)
        } catch {
            throw CollectionStateFailure.unreadableState(
                path: fileURL.path, detail: "cannot open cursor directory: \(error)")
        }
        defer { PlatformFile.close(parent) }
        let descriptor: PlatformDescriptor
        do {
            descriptor = try PlatformFile.openFile(
                named: fileURL.lastPathComponent, in: parent,
                create: false, exclusive: false, writable: false)
        } catch {
            throw CollectionStateFailure.unreadableState(
                path: fileURL.path,
                detail: "cannot open saved cursor without following links: \(error)")
        }
        defer { PlatformFile.close(descriptor) }
        guard let info = try? PlatformFile.identity(of: descriptor),
              info.isRegular,
              PlatformFile.isOwnedByCurrentUser(info),
              info.linkCount == 1 else {
            throw CollectionStateFailure.unreadableState(
                path: fileURL.path, detail: "saved cursor is not a regular owned file with link count one")
        }
        try? PlatformFile.secureFile(descriptor)
    }
}
