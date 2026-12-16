#!/usr/bin/env python3
"""Digest replacement readings, from the trace the runtime already writes.

Source: one `[ELEMENT_PREFIX]` line per managed request that entered the
fold rendering, in `~/.vericarry/logs/native_mlx_trace.log*` (rotated). The
runtime writes it where the folded array is assembled, so the numbers are what
the request carried at that point -- not a reconstruction.

Prerequisite: the line is diagnostic-level. A Release build drops it unless
diagnostics are on (Settings, or `VERICARRY_TRACE_DIAGNOSTICS=1`). Without them
this tool finds nothing and says so.

What the two pairs mean:

  bytes_in / bytes_out    only the elements and tool legs that were replaced.
                          This is "what was folded".
  total_in / total_out    the `content` text of the whole rendered array,
                          before and after the element fold. The turn-level
                          digest substitution has ALREADY been applied to the
                          array this measures, so the difference isolates the
                          element fold and does NOT include the turn-level
                          substitution's own savings. `tool_calls.arguments`
                          are not part of either total.

The unit is per line and is stated by the line itself:

  unit=bytes   UTF-8 byte counts.
  (no marker)  lines written before the marker existed. Those counted Swift
               Characters, not bytes. The digests are Chinese, so the two
               units differ by roughly three; a reader must not mix them.

Each unit is summarised separately and never added to the other.

Usage:
  python3 tools/digest_metrics.py              # human-readable
  python3 tools/digest_metrics.py --json       # machine-readable
  python3 tools/digest_metrics.py --logs DIR   # point at another log dir
"""

import argparse
import glob
import json
import os
import re
import statistics
import sys
from collections import defaultdict

PATTERN = re.compile(
    r"^\[(?P<ts>.+?)\] \[ELEMENT_PREFIX\] session=(?P<session>\S+) "
    r"elements=(?P<elements>\d+) replaced=(?P<replaced>\d+) "
    r"legs=(?P<legs>\d+) legs_replaced=(?P<legs_replaced>\d+) "
    r"bytes_in=(?P<bytes_in>\d+) bytes_out=(?P<bytes_out>\d+) "
    r"total_in=(?P<total_in>\d+) total_out=(?P<total_out>\d+)"
    r"(?: unit=(?P<unit>\w+))?"
    r"(?: rule=(?P<rule>\S+))?"
)
MARKER = "[ELEMENT_PREFIX]"
COUNT_KEYS = (
    "elements", "replaced", "legs", "legs_replaced",
    "bytes_in", "bytes_out", "total_in", "total_out",
)


def saved_pct(before, after):
    return 100.0 * (before - after) / before if before else 0.0


def percentile(values, fraction):
    """Lower order statistic: the value at index floor(fraction*(n-1))."""
    if not values:
        return 0.0
    ordered = sorted(values)
    index = min(len(ordered) - 1, int(fraction * (len(ordered) - 1)))
    return ordered[index]


def collect(log_dir):
    rows = []
    skipped = 0
    for path in sorted(glob.glob(os.path.join(log_dir, "native_mlx_trace.log*"))):
        with open(path, errors="ignore") as handle:
            for line in handle:
                if MARKER not in line:
                    continue
                match = PATTERN.match(line)
                if not match:
                    skipped += 1
                    continue
                row = match.groupdict()
                for key in COUNT_KEYS:
                    row[key] = int(row[key])
                # No marker means a line written before the marker existed:
                # those counted Swift Characters.
                row["unit"] = row["unit"] or "chars"
                row["rule"] = row["rule"] or "unknown"
                rows.append(row)
    rows.sort(key=lambda row: row["ts"])
    return rows, skipped


def summarize(rows, unit):
    subset = [row for row in rows if row["unit"] == unit]
    if not subset:
        return None
    span_in = sum(row["total_in"] for row in subset)
    span_out = sum(row["total_out"] for row in subset)
    element_in = sum(row["bytes_in"] for row in subset)
    element_out = sum(row["bytes_out"] for row in subset)
    folding = [row for row in subset if row["replaced"] or row["legs_replaced"]]

    per_request = [saved_pct(row["total_in"], row["total_out"]) for row in folding]
    per_session = defaultdict(lambda: [0, 0, 0])
    for row in subset:
        entry = per_session[row["session"]]
        entry[0] += row["total_in"]
        entry[1] += row["total_out"]
        entry[2] += 1
    session_savings = {
        session: saved_pct(span[0], span[1])
        for session, span in per_session.items()
        if span[0]
    }
    largest = max(per_session, key=lambda s: per_session[s][2])
    rest = [row for row in subset if row["session"] != largest]
    rest_in = sum(row["total_in"] for row in rest)
    rest_out = sum(row["total_out"] for row in rest)

    per_day = defaultdict(lambda: [0, 0, 0])
    for row in subset:
        day = per_day[row["ts"][:10]]
        day[0] += 1
        day[1] += row["total_in"]
        day[2] += row["total_out"]

    rules = defaultdict(int)
    for row in subset:
        rules[row["rule"]] += 1

    return {
        "unit": unit,
        "window": [subset[0]["ts"], subset[-1]["ts"]],
        "lines": len(subset),
        "folding_lines": len(folding),
        "elements_replaced": sum(row["replaced"] for row in subset),
        "legs_replaced": sum(row["legs_replaced"] for row in subset),
        "element_in": element_in,
        "element_out": element_out,
        "element_saved_pct": round(saved_pct(element_in, element_out), 1),
        "span_in": span_in,
        "span_out": span_out,
        "span_saved_pct": round(saved_pct(span_in, span_out), 1),
        "request_median_saved_pct": round(statistics.median(per_request), 1) if per_request else 0.0,
        "request_p10_saved_pct": round(percentile(per_request, 0.10), 1),
        "request_p90_saved_pct": round(percentile(per_request, 0.90), 1),
        "sessions": len(per_session),
        "sessions_with_savings": sum(1 for value in session_savings.values() if value > 0),
        "largest_session": largest,
        "largest_session_lines": per_session[largest][2],
        "rest_lines": len(rest),
        "rest_span_in": rest_in,
        "rest_span_out": rest_out,
        "rest_saved_pct": round(saved_pct(rest_in, rest_out), 1),
        "rules": dict(sorted(rules.items())),
        "per_day": {
            day: {
                "lines": value[0],
                "span_in": value[1],
                "span_out": value[2],
                "saved_pct": round(saved_pct(value[1], value[2]), 1),
            }
            for day, value in sorted(per_day.items())
        },
    }


def amount(value, unit):
    if unit == "bytes":
        return f"{value / 1e6:.1f} MB"
    return f"{value / 1e6:.1f} M chars"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--logs", default=os.path.expanduser("~/.vericarry/logs"))
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    rows, skipped = collect(args.logs)
    if not rows:
        print(f"no {MARKER} lines under {args.logs}", file=sys.stderr)
        print(
            "the line is diagnostic-level: a Release build drops it unless "
            "diagnostics are on",
            file=sys.stderr,
        )
        return 1

    summaries = [s for s in (summarize(rows, unit) for unit in ("bytes", "chars")) if s]
    payload = {
        "skipped_lines": skipped,
        "populations": {s["unit"]: s for s in summaries},
    }
    if args.json:
        print(json.dumps(payload, indent=2))
        return 0

    print(f"lines       {len(rows)}   skipped unparsed {MARKER} lines: {skipped}")
    for summary in summaries:
        unit = summary["unit"]
        label = "UTF-8 bytes" if unit == "bytes" else "Swift Characters (legacy, no unit marker)"
        print()
        print(f"--- unit={unit} ({label}) ---")
        print(f"window      {summary['window'][0]} → {summary['window'][1]}")
        print(f"lines       {summary['lines']}  (folded: {summary['folding_lines']})")
        print(f"replaced    elements {summary['elements_replaced']}"
              f"  legs {summary['legs_replaced']}")
        print(f"elements    {amount(summary['element_in'], unit)} →"
              f" {amount(summary['element_out'], unit)}"
              f"  (−{summary['element_saved_pct']}%)")
        print(f"span        {amount(summary['span_in'], unit)} →"
              f" {amount(summary['span_out'], unit)}"
              f"  (−{summary['span_saved_pct']}%)")
        print(f"per request median −{summary['request_median_saved_pct']}%"
              f"  p10 −{summary['request_p10_saved_pct']}%"
              f"  p90 −{summary['request_p90_saved_pct']}%")
        print(f"sessions    {summary['sessions']}"
              f"  (with savings: {summary['sessions_with_savings']})")
        print(f"excluding {summary['largest_session']}"
              f" ({summary['largest_session_lines']} lines):"
              f" {summary['rest_lines']} lines, −{summary['rest_saved_pct']}%")
        print("rules       " + "  ".join(
            f"{rule}:{count}" for rule, count in summary["rules"].items()))
        print()
        print("day          lines    span in → out              saved")
        for day, value in summary["per_day"].items():
            print(f"{day}   {value['lines']:>8}   {amount(value['span_in'], unit)} →"
                  f" {amount(value['span_out'], unit)}   −{value['saved_pct']}%")
    return 0


if __name__ == "__main__":
    sys.exit(main())
