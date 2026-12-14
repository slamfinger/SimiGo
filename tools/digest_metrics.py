#!/usr/bin/env python3
"""Digest replacement readings, from the trace the runtime already writes.

Source: one `[ELEMENT_PREFIX]` line per managed request in
`~/.simigo/logs/native_mlx_trace.log*` (rotated). The runtime writes it at the
point where the folded array is assembled, so the numbers are the bytes that
actually went to the model for that request — not a reconstruction.

What the two byte pairs mean:

  bytes_in / bytes_out    only the elements and legs that were replaced.
                          This is "what was folded".
  total_in / total_out    the whole fold span for the request (prefix segment
                          plus replaced elements). This is "what the request
                          would have carried vs. what it carried".

Both are UTF-8 bytes of the rendered messages, not tokens, and neither is a KV
cache hit rate or a speed reading. The most recent turn and any content outside
the fold span are not counted.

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
)


def saved_pct(before, after):
    return 100.0 * (before - after) / before if before else 0.0


def percentile(values, fraction):
    if not values:
        return 0.0
    ordered = sorted(values)
    index = min(len(ordered) - 1, int(fraction * (len(ordered) - 1)))
    return ordered[index]


def collect(log_dir):
    rows = []
    for path in sorted(glob.glob(os.path.join(log_dir, "native_mlx_trace.log*"))):
        with open(path, errors="ignore") as handle:
            for line in handle:
                match = PATTERN.match(line)
                if match:
                    rows.append(match.groupdict())
    for row in rows:
        for key in (
            "elements", "replaced", "legs", "legs_replaced",
            "bytes_in", "bytes_out", "total_in", "total_out",
        ):
            row[key] = int(row[key])
    rows.sort(key=lambda row: row["ts"])
    return rows


def summarize(rows):
    span_in = sum(row["total_in"] for row in rows)
    span_out = sum(row["total_out"] for row in rows)
    element_in = sum(row["bytes_in"] for row in rows)
    element_out = sum(row["bytes_out"] for row in rows)
    folding = [row for row in rows if row["replaced"] or row["legs_replaced"]]

    per_request = [saved_pct(row["total_in"], row["total_out"]) for row in folding]
    per_session = defaultdict(lambda: [0, 0, 0])
    for row in rows:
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
    rest = [row for row in rows if row["session"] != largest]
    rest_in = sum(row["total_in"] for row in rest)
    rest_out = sum(row["total_out"] for row in rest)

    per_day = defaultdict(lambda: [0, 0, 0])
    for row in rows:
        day = per_day[row["ts"][:10]]
        day[0] += 1
        day[1] += row["total_in"]
        day[2] += row["total_out"]

    return {
        "window": [rows[0]["ts"], rows[-1]["ts"]] if rows else [None, None],
        "requests": len(rows),
        "folding_requests": len(folding),
        "elements_replaced": sum(row["replaced"] for row in rows),
        "legs_replaced": sum(row["legs_replaced"] for row in rows),
        "element_bytes_in": element_in,
        "element_bytes_out": element_out,
        "element_saved_pct": round(saved_pct(element_in, element_out), 1),
        "span_bytes_in": span_in,
        "span_bytes_out": span_out,
        "span_saved_pct": round(saved_pct(span_in, span_out), 1),
        "request_median_saved_pct": round(statistics.median(per_request), 1) if per_request else 0.0,
        "request_p10_saved_pct": round(percentile(per_request, 0.10), 1),
        "request_p90_saved_pct": round(percentile(per_request, 0.90), 1),
        "sessions": len(per_session),
        "sessions_with_savings": sum(1 for value in session_savings.values() if value > 0),
        "largest_session": largest,
        "largest_session_requests": per_session[largest][2],
        "rest_requests": len(rest),
        "rest_span_bytes_in": rest_in,
        "rest_span_bytes_out": rest_out,
        "rest_saved_pct": round(saved_pct(rest_in, rest_out), 1),
        "per_day": {
            day: {
                "requests": value[0],
                "span_in": value[1],
                "span_out": value[2],
                "saved_pct": round(saved_pct(value[1], value[2]), 1),
            }
            for day, value in sorted(per_day.items())
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--logs", default=os.path.expanduser("~/.simigo/logs"))
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    rows = collect(args.logs)
    if not rows:
        print(f"no [ELEMENT_PREFIX] lines under {args.logs}", file=sys.stderr)
        return 1

    summary = summarize(rows)
    if args.json:
        print(json.dumps(summary, indent=2))
        return 0

    def gb(value):
        return f"{value / 1e9:.2f} GB"

    print(f"window      {summary['window'][0]} → {summary['window'][1]}")
    print(f"requests    {summary['requests']}  (folded: {summary['folding_requests']})")
    print(f"replaced    elements {summary['elements_replaced']}  legs {summary['legs_replaced']}")
    print(f"elements    {gb(summary['element_bytes_in'])} → {gb(summary['element_bytes_out'])}"
          f"  (−{summary['element_saved_pct']}%)")
    print(f"span        {gb(summary['span_bytes_in'])} → {gb(summary['span_bytes_out'])}"
          f"  (−{summary['span_saved_pct']}%)")
    print(f"per request median −{summary['request_median_saved_pct']}%"
          f"  p10 −{summary['request_p10_saved_pct']}%"
          f"  p90 −{summary['request_p90_saved_pct']}%")
    print(f"sessions    {summary['sessions']}"
          f"  (with savings: {summary['sessions_with_savings']})")
    print(f"excluding {summary['largest_session']} ({summary['largest_session_requests']} requests):"
          f" {summary['rest_requests']} requests, −{summary['rest_saved_pct']}%")
    print()
    print("day          requests   span in → out            saved")
    for day, value in summary["per_day"].items():
        print(f"{day}   {value['requests']:>8}   {gb(value['span_in'])} → {gb(value['span_out'])}"
              f"   −{value['saved_pct']}%")
    return 0


if __name__ == "__main__":
    sys.exit(main())
