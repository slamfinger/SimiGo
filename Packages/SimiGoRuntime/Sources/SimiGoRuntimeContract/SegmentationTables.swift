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
        return text.split(separator: "\n").compactMap { line in
            let value = line.split(separator: "#", maxSplits: 1)
                .first.map(String.init) ?? ""
            // A checkout that writes CRLF leaves the carriage return on every
            // entry: a boundary stops being one character, and a stop word or a
            // recency word never matches. The line separator is not data.
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }
}
