#!/usr/bin/env python3
"""Controls for the ruling-landing table.

Each control states what it must make fail. The load-bearing claim is the
orphan citation: a document that names a research ruling without this
repository landing it must break the check, so "已裁未落地" cannot recur
silently -- which is the third recurrence the research ledger records.
"""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ruling_landings as landings  # noqa: E402

REPO = Path(__file__).resolve().parent.parent
TABLE = "docs/knowledge/ruling-landings.tsv"


def write(path: Path, body: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")


class RulingLandingControls(unittest.TestCase):

    def setUp(self) -> None:
        self.workspace = tempfile.mkdtemp(prefix="ruling-landings-")
        self.root = Path(self.workspace)
        # The fixture ids are deliberately not in the R-NN shape: the scan
        # must not read a test fixture as a citation of a real ruling.
        write(self.root / "docs/knowledge/doc.md", "正文引用 RX-01 落地。\n")
        write(self.root / "docs/knowledge/ruling-landings.tsv",
              "ruling_id\tanchor\tsymbol\tnote\n"
              "RX-01\tdocs/knowledge/doc.md\t正文引用 RX-01 落地。\t测试\n")

    def run_check(self):
        return subprocess.run(
            [sys.executable, str(REPO / "tools/ruling_landings.py"),
             "--repo-root", str(self.root)],
            capture_output=True, text=True,
        )

    def test_a_complete_table_passes(self):
        result = self.run_check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PASS", result.stdout)

    def test_a_missing_anchor_fails(self):
        table = self.root / TABLE
        table.write_text(
            table.read_text(encoding="utf-8").replace(
                "docs/knowledge/doc.md", "docs/knowledge/gone.md"),
            encoding="utf-8")
        result = self.run_check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("anchor does not exist", result.stdout)

    def test_a_vanished_marker_fails(self):
        doc = self.root / "docs/knowledge/doc.md"
        doc.write_text("正文已改写。\n", encoding="utf-8")
        result = self.run_check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("not found in", result.stdout)

    def test_a_citation_without_a_landing_fails(self):
        # Split so the fixture does not itself read as a citation: the scan
        # looks for the R-NN shape anywhere in tracked files, including this one.
        write(self.root / "docs/knowledge/other.md", "引用 R-" + "99。\n")
        result = self.run_check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("R-" + "99", result.stdout)

    def test_a_malformed_row_fails(self):
        table = self.root / TABLE
        table.write_text(
            table.read_text(encoding="utf-8") + "R-" + "02\tdocs/knowledge/doc.md\n",
            encoding="utf-8")
        result = self.run_check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("tab-separated columns", result.stdout)

    def test_an_unreachable_research_ledger_is_skipped_not_failed(self):
        result = self.run_check()
        self.assertIn("SKIP", result.stdout)
        self.assertEqual(result.returncode, 0)

    def test_this_repository_passes(self):
        result = subprocess.run(
            [sys.executable, str(REPO / "tools/ruling_landings.py")],
            capture_output=True, text=True, cwd=str(REPO),
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
