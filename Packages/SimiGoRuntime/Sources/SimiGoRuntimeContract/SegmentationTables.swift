import Foundation

/// Word lists the query tokenizer reads: which whole words are filler, and
/// which single characters end a word without being one.
///
/// They are bundled data, not constants in the scanner, so the tables can be
/// corrected or extended without touching the algorithm or its tests. A
/// missing table is a build/packaging fault, never an empty table: an empty
/// stop list would quietly return the fragments the lists exist to remove.
enum SegmentationTables {
    static let stopwords: Set<String> = Set(entries("stopwords"))
    static let boundaries: Set<Character> = Set(
        entries("boundaries").compactMap { $0.count == 1 ? $0.first : nil })
    static let turnSubjects: [String] = entries("turn-subject")
    static let turnRecency: [String] = entries("turn-recency")

    private static func entries(_ name: String) -> [String] {
        guard let url = Bundle.module.url(
            forResource: name, withExtension: "txt", subdirectory: "segmentation"),
            let text = try? String(contentsOf: url, encoding: .utf8)
        else {
            preconditionFailure("segmentation table missing from the bundle: \(name).txt")
        }
        return entries(in: text)
    }

    /// One entry per line, under either line ending.
    static func entries(in text: String) -> [String] {
        // Split on any newline, not on the "\n" character: a checkout that
        // writes CRLF makes "\r\n" one Character, so splitting on "\n" leaves
        // the whole file as a single line and every table collapses to one
        // entry -- boundaries then drops them all, because none is one
        // character long.
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            // `omittingEmptySubsequences: false` is what makes a comment line
            // empty: by default the piece before the first "#" is dropped, and
            // the comment itself becomes an entry.
            let value = line.split(
                separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
                .first.map(String.init) ?? ""
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }
}
