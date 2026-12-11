#!/bin/bash
# Run the SimiGo App test suite against a FRESH isolation root, then prove by file
# diff that no user state changed.
#
#   tools/run_isolated_tests.sh [--app PATH] [--evidence-dir DIR] [--tag NAME]
#                               [--base-xctestrun PATH] [--destination DEST]
#                               [--only-testing TEST-ID]... [--skip-testing TEST-ID]...
#                               [--expected-cases N]
#                               [--cache-write-not-required] [--extra-root PATH]...
#                               [--gguf-model PATH --gguf-bin PATH]
#                               [--continuation-model MLX_MODEL_DIR]
#                               [--prefix-pool]
#
# The GGUF pair is forwarded to make_isolated_xctestrun.py. Without it the gated
# real-engine suites skip, and a run that skips everything still exits 0 unless
# --expected-cases is given; pass --expected-cases when you mean to prove those
# suites actually executed.
#
# --prefix-pool forwards SIMIGO_PREFIX_POOL=1 to the test process. The pool is
# OFF by default (owner ruling U2), so a lane whose cases assert a poolExport /
# poolBind marker must pass it; without it those cases fail on a missing marker
# rather than on the behaviour under test.
#
# Why a runner and not "just add env vars": testF3DeviceAcceptanceBattery is NOT
# idempotent w.r.t. the prefix pool on disk (its D4 step asserts mode=extend and
# cacheEff=1.00 only when the pool is cold and this run is the writer). A reused
# isolation/cache therefore fails that assertion - observed 2026-10-23. The fresh
# root is part of the procedure, not a convenience. Do not "optimise" it away.
#
# Fail-closed: unresolvable layout, an unsafe isolation root, a plist that changed
# beyond the three roots, a failing suite, a missing test count, or ANY user-state
# write outside the isolation root all end in a non-zero exit. Nothing here ever
# deletes a real user directory: the only tree it removes is the isolation root it
# created itself (marked by .isolation-root).
#
# exit: 0 ok · 2 usage · 3 unsafe layout · 4 xctestrun generation
#       5 snapshot/diff · 6 run or isolation audit failed
set -u
set -o pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
usage() { sed -n '2,/^set -u/p' "$0" | sed 's/^# \{0,1\}//' | sed '$d'; }

if [ ! -f "$ROOT/SimiGo.xcodeproj/project.pbxproj" ]; then
  echo "RUN_ISOLATED: not a SimiGo checkout: $ROOT" >&2; exit 3
fi
HOME_DIR="${HOME:-}"
if [ "${HOME_DIR#/}" = "$HOME_DIR" ]; then
  echo "RUN_ISOLATED: HOME is not an absolute path; refusing" >&2; exit 3
fi
command -v xcodebuild >/dev/null || { echo "RUN_ISOLATED: xcodebuild not found" >&2; exit 3; }

APP="$ROOT/build/test/Build/Products/Debug/SimiGo.app"
EVIDENCE=""
TAG=""
BASE=""
DEST="platform=macOS,arch=arm64"
EXTRA=()
ONLY_TESTING=()
SKIP_TESTING=()
EXPECTED_CASES=""
CACHE_WRITE_NOT_REQUIRED=0
GGUF_MODEL=""
GGUF_BIN=""
CONTINUATION_MODEL=""
PREFIX_POOL=0
while [ $# -gt 0 ]; do
  case "$1" in
    --app) APP="$2"; shift 2 ;;
    --evidence-dir) EVIDENCE="$2"; shift 2 ;;
    --tag) TAG="$2"; shift 2 ;;
    --base-xctestrun) BASE="$2"; shift 2 ;;
    --destination) DEST="$2"; shift 2 ;;
    --only-testing)
      [ $# -ge 2 ] && [ -n "$2" ] || {
        echo "RUN_ISOLATED: --only-testing needs a test identifier" >&2; exit 2;
      }
      ONLY_TESTING+=("-only-testing:$2")
      shift 2 ;;
    --skip-testing)
      [ $# -ge 2 ] && [ -n "$2" ] || {
        echo "RUN_ISOLATED: --skip-testing needs a test identifier" >&2; exit 2;
      }
      SKIP_TESTING+=("-skip-testing:$2")
      shift 2 ;;
    --expected-cases) EXPECTED_CASES="$2"; shift 2 ;;
    --cache-write-not-required) CACHE_WRITE_NOT_REQUIRED=1; shift ;;
    --gguf-model)
      [ $# -ge 2 ] && [ -n "$2" ] || {
        echo "RUN_ISOLATED: --gguf-model needs a path" >&2; exit 2;
      }
      GGUF_MODEL="$2"; shift 2 ;;
    --gguf-bin)
      [ $# -ge 2 ] && [ -n "$2" ] || {
        echo "RUN_ISOLATED: --gguf-bin needs a path" >&2; exit 2;
      }
      GGUF_BIN="$2"; shift 2 ;;
    --continuation-model)
      [ $# -ge 2 ] && [ -n "$2" ] || {
        echo "RUN_ISOLATED: --continuation-model needs a path" >&2; exit 2;
      }
      CONTINUATION_MODEL="$2"; shift 2 ;;
    --prefix-pool) PREFIX_POOL=1; shift ;;
    # The App under test is the one the operator is using: killing it ends a live
    # session. This flag runs the suite anyway and accepts that the real roots are
    # being written by that instance, so `no_real_user_state_write` cannot be read
    # as a verdict about the test host.
    --allow-running-instance) ALLOW_RUNNING=1; shift ;;
    --extra-root) EXTRA+=("$2"); shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "RUN_ISOLATED: unknown argument $1" >&2; usage >&2; exit 2 ;;
  esac
done
if [ -n "$EXPECTED_CASES" ] && ! [[ "$EXPECTED_CASES" =~ ^[1-9][0-9]*$ ]]; then
  echo "RUN_ISOLATED: --expected-cases must be a positive integer" >&2; exit 2
fi
if [ "${GGUF_MODEL:+set}" != "${GGUF_BIN:+set}" ]; then
  echo "RUN_ISOLATED: --gguf-model and --gguf-bin must be supplied together" >&2; exit 2
fi
if [ -n "$CONTINUATION_MODEL" ]; then
  case "$CONTINUATION_MODEL" in
    /*) : ;;
    *) echo "RUN_ISOLATED: --continuation-model must be an absolute path" >&2; exit 2 ;;
  esac
  if [ ! -d "$CONTINUATION_MODEL" ] || [ ! -f "$CONTINUATION_MODEL/config.json" ] \
     || ! compgen -G "$CONTINUATION_MODEL/*.safetensors" >/dev/null; then
    echo "RUN_ISOLATED: --continuation-model must name an MLX model directory" >&2
    exit 3
  fi
fi

# A running SimiGo writes its own state (sqlite, runtime.json, trace log) into
# the real roots while the run is in flight. That is indistinguishable from the
# test host writing them, so the run reports a noninterference violation for
# files it never touched; a second instance can also take over the test host
# launch, which reads as "test runner hung before establishing connection".
if [ "${ALLOW_RUNNING:-0}" = "0" ] && pgrep -f 'Contents/MacOS/SimiGo' >/dev/null 2>&1; then
  echo "RUN_ISOLATED: a SimiGo instance is running; quit it first —" >&2
  echo "  its own writes to the real roots fail the noninterference check" >&2
  exit 3
fi

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
[ -n "$EVIDENCE" ] || EVIDENCE="$ROOT/build/test-isolation/$stamp"
[ -n "$TAG" ] || TAG="run-$stamp"

under() { case "$1" in "$2"|"$2"/*) return 0 ;; *) return 1 ;; esac; }
REAL_ROOTS=("$HOME_DIR/.simigo" "$HOME_DIR/Library/Application Support/SimiGo")

# Every layout rule is checked on the path TEXT first and again after symlink
# resolution. Nothing is created before the text check passes, so a rejected
# --evidence-dir can never leave a directory behind inside a protected root.
check_evidence() {
  local ev="$1" r
  if [ "$ev" = "/" ] || [ "$ev" = "$HOME_DIR" ] || [ "$ev" = "$ROOT" ]; then
    echo "RUN_ISOLATED: refusing to use $ev as evidence dir" >&2; return 1
  fi
  for r in "${REAL_ROOTS[@]}" "${EXTRA[@]:-}"; do
    [ -n "$r" ] || continue
    if under "$ev" "$r" || under "$r" "$ev"; then
      echo "RUN_ISOLATED: evidence dir and protected root overlap: $r" >&2; return 1
    fi
  done
  if under "$ev" "$ROOT" && ! under "$ev" "$ROOT/build"; then
    echo "RUN_ISOLATED: evidence dir inside the repo must live under build/" >&2; return 1
  fi
  return 0
}

# --- preconditions: every input is validated before anything is created ------
# A rejected run must leave the filesystem exactly as it found it, so the app
# and the base xctestrun are checked before the evidence dir is even mkdir'ed.
if ! APP_RESOLVED="$(cd "$APP" 2>/dev/null && pwd -P)"; then
  echo "RUN_ISOLATED: app bundle missing: $APP" >&2; exit 3
fi
APP="$APP_RESOLVED"
if [ -n "$BASE" ] && [ ! -f "$BASE" ]; then
  echo "RUN_ISOLATED: base xctestrun missing: $BASE" >&2; exit 3
fi

EVIDENCE="$(python3 -c 'import os,sys; print(os.path.abspath(os.path.expanduser(sys.argv[1])))' "$EVIDENCE")" || exit 3
check_evidence "$EVIDENCE" || exit 3
mkdir -p "$EVIDENCE" || exit 3
EVIDENCE="$(cd "$EVIDENCE" && pwd -P)" || exit 3
check_evidence "$EVIDENCE" || exit 3

ISO="$EVIDENCE/isolation"
case "$ISO" in
  */isolation) : ;;
  *) echo "RUN_ISOLATED: isolation root must end in /isolation: $ISO" >&2; exit 3 ;;
esac

# --- isolation root sentinel: we only ever delete what we created ------------
SENTINEL="$EVIDENCE/.isolation-root"
if [ -f "$SENTINEL" ]; then
  if [ "$(cat "$SENTINEL")" != "$EVIDENCE" ]; then
    echo "RUN_ISOLATED: sentinel mismatch, refusing to clean: $SENTINEL" >&2; exit 3
  fi
else
  mkdir -p "$ISO"
  printf '%s\n' "$EVIDENCE" > "$SENTINEL"
fi

# --- fresh root (D4 depends on it) ------------------------------------------
for d in home cache state-graph; do
  if [ -e "$ISO/$d" ]; then rm -rf "$ISO/$d"; fi
  mkdir -p "$ISO/$d"
done
date -u +%FT%TZ > "$EVIDENCE/started_at.txt"
START=$(date +%s)

# --- isolate the test bundle (differences re-measured) ----------------------
GEN=(python3 "$ROOT/tools/make_isolated_xctestrun.py" --app "$APP"
     --isolation-root "$ISO" --record "$EVIDENCE/xctestrun_isolation.json")
[ -n "$BASE" ] && GEN+=(--base-xctestrun "$BASE")
if [ -n "$GGUF_MODEL" ]; then
  GEN+=(--gguf-model "$GGUF_MODEL" --gguf-bin "$GGUF_BIN")
fi
if [ -n "$CONTINUATION_MODEL" ]; then
  GEN+=(--continuation-model "$CONTINUATION_MODEL")
fi
if [ "$PREFIX_POOL" = 1 ]; then
  GEN+=(--prefix-pool)
fi
"${GEN[@]}" || exit 4
XR="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["isolated_xctestrun"])' \
      "$EVIDENCE/xctestrun_isolation.json")" || exit 4

# --- pre snapshot -----------------------------------------------------------
SNAP=(python3 "$ROOT/tools/rc_noninterference.py")
for r in "${REAL_ROOTS[@]}"; do SNAP+=(--real-root "$r"); done
for r in "${EXTRA[@]:-}"; do [ -n "$r" ] && SNAP+=(--real-root "$r"); done
"${SNAP[@]}" --phase "pre-$TAG" --out "$EVIDENCE/snapshot_pre.json" || exit 5

# --- run --------------------------------------------------------------------
rm -rf "$EVIDENCE/Test-$TAG.xcresult"
XCODE_CMD=(xcodebuild test-without-building)
if [ "${#ONLY_TESTING[@]}" -gt 0 ]; then
  XCODE_CMD+=("${ONLY_TESTING[@]}")
fi
if [ "${#SKIP_TESTING[@]}" -gt 0 ]; then
  XCODE_CMD+=("${SKIP_TESTING[@]}")
fi
XCODE_CMD+=(
  -xctestrun "$XR"
  -destination "$DEST"
  -resultBundlePath "$EVIDENCE/Test-$TAG.xcresult"
)
"${XCODE_CMD[@]}" 2>&1 | tee "$EVIDENCE/isolated_tests_$TAG.log"
RC=${PIPESTATUS[0]}

# An instance can also come alive mid-run even when the start guard passed: killing
# the App ends whatever session was being served through it, so it gets started
# again. Its own state writes then look exactly like the test host writing the
# real roots.
CONCURRENT=0
if pgrep -f 'Contents/MacOS/SimiGo' >/dev/null 2>&1; then CONCURRENT=1; fi

# --- post snapshot + diff ---------------------------------------------------
"${SNAP[@]}" --phase "post-$TAG" --out "$EVIDENCE/snapshot_post.json" || exit 5
python3 "$ROOT/tools/rc_noninterference_diff.py" \
  "$EVIDENCE/snapshot_pre.json" "$EVIDENCE/snapshot_post.json" \
  "$EVIDENCE/snapshot_diff.json" --allow-prefix "$EVIDENCE" || exit 5

END=$(date +%s)
python3 - "$EVIDENCE" "$TAG" "$RC" "$START" "$END" "$CACHE_WRITE_NOT_REQUIRED" "$EXPECTED_CASES" "$CONCURRENT" <<'PY'
import json, os, re, sys
ev, tag, rc, start, end = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
cache_write_not_required = sys.argv[6] == "1"
expected_cases = int(sys.argv[7]) if sys.argv[7] else None
concurrent_simigo_instance = sys.argv[8] == "1"
log = open(os.path.join(ev, "isolated_tests_%s.log" % tag), errors="replace").read()
# Xcode <26 emitted "Executed N tests, with S skipped and F failures"; newer
# toolchains emit "Executed N tests, with F failures (U unexpected)". Accept
# both so the audit does not depend on the runner image generation.
m = re.findall(
    r"Executed (\d+) tests?, with "
    r"(?:(\d+) tests? skipped and (\d+) failures?|(\d+) failures?)", log)
counts = None
for total, skipped_old, failures_old, failures_new in m[-1:]:
    counts = (
        int(total),
        int(skipped_old) if skipped_old else 0,
        int(failures_old) if failures_old else int(failures_new or 0))
iso = os.path.join(ev, "isolation")

def du(p):
    total = 0
    for r, _, fs in os.walk(p):
        for f in fs:
            try:
                total += os.path.getsize(os.path.join(r, f))
            except OSError:
                pass
    return total

diff = json.load(open(os.path.join(ev, "snapshot_diff.json")))
xr = json.load(open(os.path.join(ev, "xctestrun_isolation.json")))
content = {d: du(os.path.join(iso, d)) for d in ("home", "cache", "state-graph")}
checks = {
    "test_execute_succeeded": "** TEST EXECUTE SUCCEEDED **" in log,
    "exit_code_zero": rc == 0,
    "counts_parsed": counts is not None,
    "at_least_one_test_executed": bool(counts) and counts[0] > 0,
    "expected_case_count": expected_cases is None or (bool(counts) and counts[0] == expected_cases),
    "selected_cases_not_skipped": expected_cases is None or (bool(counts) and counts[1] == 0),
    "no_failures": bool(counts) and counts[2] == 0,
    "xctestrun_only_three_roots": xr["other_differences"] == [],
    "isolation_home_used_by_app": os.path.exists(os.path.join(iso, "home", "simigo.sqlite3")),
    "isolation_cache_used_by_app": cache_write_not_required or content["cache"] > 0,
    "no_real_user_state_write": diff["real_user_state_write_count"] == 0,
    "no_unexpected_write": diff["distinct_violation_count"] == 0,
}
rec = {
    "tag": tag, "evidence_dir": ev, "exit_code": rc, "duration_s": end - start,
    "executed_skipped_failures": counts,
    "expected_cases": expected_cases,
    "xctestrun_isolated_sha256": xr["isolated_sha256"],
    "fresh_isolation_root": True,
    "cache_write_not_required": cache_write_not_required,
    "concurrent_simigo_instance": concurrent_simigo_instance,
    "isolation_content_bytes": content,
    "noninterference": {
        "real_user_state_write_count": diff["real_user_state_write_count"],
        "real_user_state_write_paths": diff["real_user_state_write_paths"],
        "violation_events": diff["violation_events"],
        "distinct_violation_count": diff["distinct_violation_count"],
        "expected_self_writes": len(diff["distinct_expected_abs_paths"]),
        "reference_changes": len(diff["reference_change_paths"]),
        "swept_real_roots": diff["real_roots"],
    },
    "checks": checks,
    "passed": all(checks.values()),
}
with open(os.path.join(ev, "isolation_run_%s.json" % tag), "w") as f:
    json.dump(rec, f, indent=1)
    f.write("\n")
print(json.dumps(rec, indent=1))
if concurrent_simigo_instance:
    sys.stderr.write(
        "RUN_ISOLATED: a SimiGo instance was alive during the window; writes under "
        "the real roots cannot be attributed to the test host\n")
if not rec["passed"]:
    failed = [k for k, v in checks.items() if not v]
    sys.stderr.write("RUN_ISOLATED: FAILED checks: %s\n" % ", ".join(failed))
    sys.exit(6)
PY
