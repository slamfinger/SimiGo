#!/usr/bin/env python3
"""Check that every research ruling this repository cites has a landing here.

The research repository (ES-IS-research) owns experimental evidence and
process. Conclusions that constrain product behaviour must land in this
repository -- in prose, or in the source that implements them. This script
is the on-machine form of that rule:

  1. every anchor in docs/knowledge/ruling-landings.tsv must still exist,
     and its marker must still be present in that file;
  2. every R-ID cited anywhere in this repository must appear in that table,
     so a citation can never point at nothing.

The research ledger is optional. When it is not reachable the cross-check is
reported as SKIP, not as a failure: an open-source checkout must be able to
audit itself without a private repository.

Usage:
    python3 tools/ruling_landings.py [--repo-root DIR] [--research-root DIR]

Exit status: 0 when every check passes, 1 otherwise.
"""

import argparse
import os
import re
import subprocess
import sys

DEFAULT_TABLE = os.path.join("docs", "knowledge", "ruling-landings.tsv")
RULING_ID = re.compile(r"\bR-\d{2}\b")
TABLE_COLUMNS = ("ruling_id", "anchor", "symbol", "note")
SCAN_SUFFIXES = (".md", ".swift", ".py", ".sh", ".json", ".yml", ".tsv")
SKIP_DIRS = {".git", ".build", "build", "DerivedData", "node_modules"}


def repo_files(root):
    """Tracked files only, so an uncommitted scratch file cannot fail the audit."""
    try:
        out = subprocess.run(
            ["git", "-C", root, "ls-files"],
            check=True, capture_output=True, text=True,
        ).stdout
    except (subprocess.CalledProcessError, FileNotFoundError):
        out = ""
        for base, dirs, names in os.walk(root):
            dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
            for name in names:
                out += os.path.relpath(os.path.join(base, name), root) + "\n"
    return [p for p in out.splitlines() if p]


def read_table(path):
    """Returns (rows, errors). A row is a dict keyed by TABLE_COLUMNS."""
    rows, errors = [], []
    if not os.path.exists(path):
        return rows, ["table not found: " + path]
    with open(path, encoding="utf-8") as handle:
        for number, line in enumerate(handle, start=1):
            line = line.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            parts = line.split("\t")
            if parts and parts[0] == TABLE_COLUMNS[0]:
                continue  # the column header, not a row
            if len(parts) != len(TABLE_COLUMNS):
                errors.append(
                    "%s:%d: expected %d tab-separated columns, found %d"
                    % (path, number, len(TABLE_COLUMNS), len(parts))
                )
                continue
            row = dict(zip(TABLE_COLUMNS, parts))
            row["_line"] = number
            rows.append(row)
    return rows, errors


def check_anchors(root, rows):
    failures = []
    for row in rows:
        anchor = row["anchor"]
        if not anchor:
            failures.append("%s:%d: empty anchor" % (row["_file"], row["_line"]))
            continue
        full = os.path.join(root, anchor)
        if not os.path.exists(full):
            failures.append(
                "%s:%d: anchor does not exist: %s" % (row["_file"], row["_line"], anchor)
            )
            continue
        symbol = row["symbol"]
        if symbol:
            try:
                with open(full, encoding="utf-8", errors="replace") as handle:
                    body = handle.read()
            except OSError as error:
                failures.append(
                    "%s:%d: cannot read %s: %s" % (row["_file"], row["_line"], anchor, error)
                )
                continue
            if symbol not in body:
                failures.append(
                    "%s:%d: marker %r not found in %s"
                    % (row["_file"], row["_line"], symbol, anchor)
                )
    return failures


def cited_rulings(root, files):
    """Every R-ID cited in this repository, with the files that cite it."""
    cited = {}
    for relative in files:
        if not relative.endswith(SCAN_SUFFIXES):
            continue
        if relative.startswith("docs/releases/"):
            continue
        full = os.path.join(root, relative)
        try:
            with open(full, encoding="utf-8", errors="replace") as handle:
                body = handle.read()
        except OSError:
            continue
        for match in RULING_ID.findall(body):
            cited.setdefault(match, set()).add(relative)
    return cited


def ledger_rulings(research_root):
    """The R-IDs the research ledger declares, or None when it is unreachable.

    The ledger is split: the merged table and the per-file register may not
    carry the same rows, so both are read and unioned. A ruling is declared
    if either file names it.
    """
    if not research_root:
        return None
    declared = set()
    found_any = False
    for candidate in (
        os.path.join(research_root, "docs", "decisions", "RULINGS_TABLE.md"),
        os.path.join(research_root, "docs", "decisions", "RULINGS.md"),
    ):
        if os.path.exists(candidate):
            found_any = True
            with open(candidate, encoding="utf-8", errors="replace") as handle:
                declared |= set(RULING_ID.findall(handle.read()))
    return declared if found_any else None


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo-root", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    parser.add_argument(
        "--research-root",
        default=os.environ.get("VERICARRY_RESEARCH_ROOT", ""),
        help="checkout of ES-IS-research; optional, enables the ledger cross-check",
    )
    args = parser.parse_args()

    root = os.path.abspath(args.repo_root)
    table_path = os.path.join(root, DEFAULT_TABLE)
    rows, errors = read_table(table_path)
    for row in rows:
        row["_file"] = DEFAULT_TABLE

    listed = {row["ruling_id"] for row in rows}
    files = repo_files(root)
    cited = cited_rulings(root, files)

    failures = list(errors)
    failures += check_anchors(root, rows)

    for ruling, where in sorted(cited.items()):
        if ruling not in listed:
            failures.append(
                "%s is cited by %s but has no entry in %s"
                % (ruling, ", ".join(sorted(where)), DEFAULT_TABLE)
            )

    ledger = ledger_rulings(args.research_root)
    if ledger is None:
        print("SKIP: research ledger not reachable; cross-check not performed")
    else:
        for row in rows:
            if row["ruling_id"] not in ledger:
                failures.append(
                    "%s:%d: %s is not declared in the research ledger"
                    % (DEFAULT_TABLE, row["_line"], row["ruling_id"])
                )

    print("ruling-landings: %d entries, %d distinct rulings cited"
          % (len(rows), len(cited)))
    if ledger is not None:
        print("research ledger: %d rulings declared" % len(ledger))
    if failures:
        print("FAIL: %d problem(s)" % len(failures))
        for failure in failures:
            print("  - " + failure)
        return 1
    print("PASS: every cited ruling has a landing, and every landing still resolves")
    return 0


if __name__ == "__main__":
    sys.exit(main())
