import Foundation
import XCTest
import SimiGoRuntimeContract

/// Manual probes: both things here touch real directories, even a person's own authoritative DB,
/// so no CI; contract suite gate requires `skipped==0`, and probes would redden the offline lane.
/// So they stay in this target and run on demand via `-only-testing`:
///
///     xcodebuild test -scheme SimiGo \
///       -only-testing:SimiGoTests/ManualProbesTests/testProbeOnPickedFolder
final class ManualProbesTests: XCTestCase {

    private var scratch: [URL] = []

    override func tearDown() {
        for url in scratch {
            try? FileManager.default.removeItem(at: url)
        }
        scratch = []
        super.tearDown()
    }

    private func open() throws -> ESISDatabase {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("simigo-probe-\(UUID().uuidString).sqlite3")
        scratch.append(url)
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        return db
    }

    /// Split a CSV cell into an array; only the quoting styles the probes use.
    private func rows(_ text: String) -> [[String]] {
        var out: [[String]] = []
        var field = ""
        var row: [String] = []
        var quoted = false
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if quoted {
                if ch == "\"" {
                    let next = text.index(after: index)
                    if next < text.endIndex, text[next] == "\"" {
                        field.append("\"")
                        index = next
                    } else {
                        quoted = false
                    }
                } else {
                    field.append(ch)
                }
            } else if ch == "\"" {
                quoted = true
            } else if ch == "," {
                row.append(field)
                field = ""
            } else if ch == "\r\n" || ch == "\n" || ch == "\r" {
                row.append(field)
                out.append(row)
                row = []
                field = ""
            } else {
                field.append(ch)
            }
            index = text.index(after: index)
        }
        return out
    }

    /// `SIMIGO_MANIFEST_PROBE_DIR=<real dir> [SIMIGO_MANIFEST_PROBE_OUT=<csv>]`
    /// Produce a manifest for a real directory and print the must_fix entries.
    func testProbeOnPickedFolder() throws {
        guard let path = ProcessInfo.processInfo.environment["SIMIGO_MANIFEST_PROBE_DIR"]
        else { throw XCTSkip("未指定 SIMIGO_MANIFEST_PROBE_DIR") }
        let root = URL(fileURLWithPath: path)
        // An explicit output path is for the human, don't delete it; only unset runs land in tmp.
        let explicit = ProcessInfo.processInfo.environment["SIMIGO_MANIFEST_PROBE_OUT"]
        let csv = explicit.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("simigo-manifest-probe-\(UUID().uuidString).csv")
        if explicit == nil { scratch.append(csv) }
        let report = try open().exportDirectoryManifest(rootID: "probe", rootURL: root, to: csv)
        let text = String(decoding: try Data(contentsOf: csv), as: UTF8.self)
        print("MANIFEST_PROBE files=\(report.files) titled=\(report.titled) "
              + "from_main=\(report.fromMainFile) must_fix=\(report.mustFix)")
        for row in rows(text).dropFirst() where !row[7].isEmpty {
            print("MANIFEST_PROBE must_fix \(row[1]) -> \(row[7])")
        }
    }

    /// `SIMIGO_IMPORT_MANAGED_ROOT=<dir>`
    /// Reconcile a real root into the authoritative DB (same as "＋ 加外部目录" in the GUI).
    func testProbeImportIntoManagedDatabase() throws {
        guard let path = ProcessInfo.processInfo.environment["SIMIGO_IMPORT_MANAGED_ROOT"]
        else { throw XCTSkip("未指定 SIMIGO_IMPORT_MANAGED_ROOT") }
        let db = try ESISDatabase(url: ManagedPaths.databaseURL)
        try db.runMigrations()
        guard let root = try db.listRoots(category: "work").first(where: {
            $0.displayName == path
        }) else { throw XCTSkip("库里没有这个根：\(path)") }
        let report = try db.importDirectoryNames(
            rootID: root.rootID, rootURL: URL(fileURLWithPath: path))
        print("MANAGED_IMPORT \(root.rootID) files=\(report.files) inserted=\(report.inserted) "
              + "refreshed=\(report.refreshed) missing=\(report.missing)")
    }
}
