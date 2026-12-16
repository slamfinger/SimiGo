import Foundation

/// Manifest export: scans a selected directory to CSV for Excel/WPS title edits.
///
/// Product feature, not an external script: encoding (UTF-8 with BOM + CRLF), skip
/// rules, and title derivation are bound to IS identity model; external scripts drift
///
/// Fields: `root_id,relative_path,file_name,title,bytes,modified,summary,must_fix`
/// - `title` defaults to the file name minus extension and any attachment-number
///   prefix, because
///   filenames are titles when a human files them; a whole-file attachment tag uses
///   base name plus attachment label; `summary` is left blank for a human or a
///   later ES write.
public extension ESISDatabase {

    struct DirectoryManifestReport: Equatable, Sendable {
        public let files: Int
        public let titled: Int
        public let fromMainFile: Int
        public let mustFix: Int
        public let csvPath: String
    }

    /// Reconciliation result: disk files, inserted/refreshed rows, and DB rows absent.
    struct DirectoryNameImportReport: Equatable, Sendable {
        public let files: Int
        public let inserted: Int
        public let refreshed: Int
        public let missing: Int
    }

    enum ManifestTitleOutcome: Sendable {
        case fromFileName
        case fromMainFile
        /// An attachment tag remains with no main file; leave blank for a human.
        case noMainFile

        /// CSV `must_fix` column: set only for the category that needs human action.
        var columnFlag: String {
            switch self {
            case .fromFileName, .fromMainFile: return ""
            case .noMainFile: return "no_main_file"
            }
        }
    }

    /// Scans every file under `rootURL` and writes the manifest to `csvURL`.
    @discardableResult
    func exportDirectoryManifest(
        rootID: String, rootURL: URL, to csvURL: URL, maxDepth: Int = 64,
        maxObservedFiles: Int = 4_096, maxVisitedEntries: Int = 16_384
    ) throws -> DirectoryManifestReport {
        let root = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let output = csvURL.resolvingSymlinksInPath().standardizedFileURL.path
        let outputRelative = output.hasPrefix(root.path + "/")
            ? String(output.dropFirst(root.path.count + 1)) : nil
        let stamp = Self.manifestFormatter()
        let entries = try Self.manifestWalk(
            root: root, maxDepth: maxDepth, skipping: outputRelative,
            maxObservedFiles: maxObservedFiles, maxVisitedEntries: maxVisitedEntries)
        let mainStems = Self.mainStemsByDirectory(entries)

        var rows: [[String]] = []
        var fromMainFile = 0
        var mustFix = 0
        for (relative, url) in entries {
            let directory = (relative as NSString).deletingLastPathComponent
            let (title, outcome) = Self.manifestTitle(
                ofFile: url.lastPathComponent, mainStem: mainStems[directory])
            if outcome == .fromMainFile { fromMainFile += 1 }
            if outcome == .noMainFile { mustFix += 1 }
            // Metadata is part of the exported inventory. If a file vanished or
            // became uninspectable after enumeration, do not publish a partial row.
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes[.size] as? NSNumber)?.stringValue ?? ""
            let modified = (attributes[.modificationDate] as? Date)
                .map { stamp.string(from: $0) } ?? ""
            rows.append([rootID, relative, url.lastPathComponent, title, size, modified, "",
                         outcome.columnFlag])
        }

        var text = "\u{FEFF}root_id,relative_path,file_name,title,bytes,modified,summary,must_fix\r\n"
        for row in rows {
            text += row.map(Self.csvField).joined(separator: ",") + "\r\n"
        }
        try Data(text.utf8).write(to: csvURL)
        return DirectoryManifestReport(files: rows.count, titled: rows.count - mustFix,
                                       fromMainFile: fromMainFile, mustFix: mustFix,
                                       csvPath: csvURL.path)
    }

    // MARK: - Titles

    /// Title = filename minus extension and any attachment-number prefix; fallback:
    /// base name plus attachment label.
    static func manifestTitle(
        ofFile name: String, mainStem: String?
    ) -> (String, ManifestTitleOutcome) {
        let stem = (name as NSString).deletingPathExtension
        let (label, rest) = splitAttachmentPrefix(stem)
        if !rest.isEmpty { return (cleanTitle(rest), .fromFileName) }
        if let main = mainStem, let label {
            return (cleanTitle(main + label), .fromMainFile)
        }
        return (cleanTitle(stem), .noMainFile)
    }

    /// Shape: optional leading number, the attachment word, optional tag, then a
    /// separator. Numbered and unnumbered forms both occur.
    /// Half-width colon is not a separator: nonstandard in filenames, so leave rest.
    static func splitAttachmentPrefix(_ stem: String) -> (label: String?, rest: String) {
        let pattern = "^[0-9]{0,4}\\s*(附件(?:[0-9一二三四五六七八九十]+(?:[~～－-][0-9]+)*)?)([：、.．])?"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
              match.range.length > 0,
              let labelRange = Range(match.range(at: 1), in: stem)
        else { return (nil, stem) }
        let label = String(stem[labelRange])
        var rest = String(stem.dropFirst(match.range.length))
        while let first = rest.first, "：:、.． 　".contains(first) { rest.removeFirst() }
        rest = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        // The whole filename is the attachment word: a bundle with nothing to split.
        if rest.isEmpty { return (label, rest) }
        // A compound noun starting with the attachment word is not a tag: no number
        // and no separator, so keep it whole.
        let hasNumber = label.dropFirst("附件".count).isEmpty == false
        let hasSeparator = match.range(at: 2).length > 0
        guard hasNumber || hasSeparator else { return (nil, stem) }
        return (label, rest)
    }

    /// Main file in a directory: exactly one file without an attachment tag supplies its name.
    static func mainStemsByDirectory(_ entries: [(String, URL)]) -> [String: String] {
        var names: [String: [String]] = [:]
        for (relative, url) in entries {
            names[(relative as NSString).deletingLastPathComponent, default: []]
                .append(url.lastPathComponent)
        }
        var out: [String: String] = [:]
        for (directory, files) in names {
            let plain = files.filter { splitAttachmentPrefix(
                ($0 as NSString).deletingPathExtension).label == nil }
            if plain.count == 1 {
                out[directory] = (plain[0] as NSString).deletingPathExtension
            }
        }
        return out
    }

    // MARK: - Scanning

    /// Use relative paths: the enumerator resolves `/var` to `/private/var`, so absolute
    /// alignment against root miscalculates `relative_path`, which is the CSV column.
    static func manifestWalk(
        root: URL, maxDepth: Int, skipping outputRelative: String?,
        maxObservedFiles: Int = 4_096, maxVisitedEntries: Int = 16_384
    ) throws -> [(String, URL)] {
        guard maxDepth >= 0, maxObservedFiles >= 0, maxVisitedEntries >= 0 else {
            throw ESISDatabase.DatabaseError.sql("manifestWalk: invalid inventory limits")
        }
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
        ]
        var enumerationFailure: (path: String, message: String)?
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: { url, error in
                if enumerationFailure == nil {
                    enumerationFailure = (url.path, error.localizedDescription)
                }
                // A skipped subtree is not evidence that its old files disappeared.
                return false
            })
        else {
            throw ESISDatabase.DatabaseError.sql(
                "manifestWalk: cannot enumerate root \(root.path)")
        }

        let rootValues = try root.resourceValues(forKeys: [.isDirectoryKey])
        guard rootValues.isDirectory == true else {
            throw ESISDatabase.DatabaseError.sql(
                "manifestWalk: root is not a readable directory: \(root.path)")
        }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        var out: [(String, URL)] = []
        var visitedEntries = 0
        while let url = enumerator.nextObject() as? URL {
            visitedEntries += 1
            guard visitedEntries <= maxVisitedEntries else {
                throw ESISDatabase.DatabaseError.sql(
                    "manifestWalk: maxVisitedEntries exceeded (\(maxVisitedEntries))")
            }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(prefix) else {
                throw ESISDatabase.DatabaseError.sql(
                    "manifestWalk: enumerated path escaped root: \(path)")
            }
            let relative = String(path.dropFirst(prefix.count))
            let values = try url.resourceValues(forKeys: keys)
            let name = (relative as NSString).lastPathComponent
            let depth = relative.components(separatedBy: "/").count - 1

            // Never descend through a directory symlink, even if the enumerator
            // reports its target as a directory.
            if values.isSymbolicLink == true {
                if values.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            let isDirectory = values.isDirectory == true

            // Office lock files, system debris and hidden directories are outside
            // the inventory contract. Only directories may skip descendants.
            if name.hasPrefix(".") || name.hasPrefix("~$") || name == "Thumbs.db" {
                if isDirectory { enumerator.skipDescendants() }
                continue
            }
            if isDirectory {
                if depth >= maxDepth { enumerator.skipDescendants() }
                continue
            }
            if depth > maxDepth || relative == outputRelative { continue }
            guard values.isRegularFile == true else { continue }
            guard out.count < maxObservedFiles else {
                throw ESISDatabase.DatabaseError.sql(
                    "manifestWalk: maxObservedFiles exceeded (\(maxObservedFiles))")
            }
            out.append((relative, url))
        }

        if let failure = enumerationFailure {
            throw ESISDatabase.DatabaseError.sql(
                "manifestWalk: incomplete enumeration at \(failure.path): \(failure.message)")
        }
        return out.sorted { $0.0 < $1.0 }
    }

    // MARK: - Small utilities

    private static func cleanTitle(_ text: String) -> String {
        let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return String(collapsed.prefix(200))
    }

    private static func csvField(_ text: String) -> String {
        guard text.contains(",") || text.contains("\"") || text.contains("\n") || text.contains("\r")
        else { return text }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    static func manifestFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }
}
