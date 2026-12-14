#!/usr/bin/env bash
# Run the portable host binary on this machine and read its model list.
#
# The lanes build `SimiGoHTTPServer` as a library and test it in-process. This
# checks the product shape: the executable links on this OS, binds the loopback
# socket backend and answers `/v1/models` from the wire layer. No upstream is
# contacted (`/v1/models` reads the declared table), so the run needs no network,
# no model file and no key.
set -euo pipefail

cd "$(dirname "$0")/.."

binary=${1:-}
if [ -z "$binary" ]; then
  binary=.build/debug/simigo-server
  [ -f "$binary" ] || binary=$binary.exe
fi
if [ ! -x "$binary" ]; then
  echo "SMOKE|binary|FAIL missing or not executable: $binary" >&2
  exit 1
fi

port=$(( (RANDOM % 20000) + 20000 ))
log=$(mktemp)
# A host with no `SIMIGO_HOME` reads the operator's own `~/.simigo/config.json`.
# On a machine that has one, that file declares a model and both phases below
# would start it — the run would then test the operator's setup instead of what
# this script declares, and on a developer box it fails on a model the lane
# never mentioned. The home is made once and used by both phases.
home=$(mktemp -d 2>/dev/null || mktemp -d -t simigo-home)
export SIMIGO_HOME="$home"
pid=
cleanup() {
  if [ -n "$pid" ]; then
    # `kill` reaches MSYS native children too (it maps to TerminateProcess), and
    # unlike `taskkill //PID` it takes the pid this shell was given. No `wait`:
    # reaping a native child through the Windows API left the Windows run
    # waiting for an exit the shell never saw, and the step hit its 5m timeout
    # after the smoke had already printed PASS.
    kill -9 "$pid" 2>/dev/null || true
  fi
  rm -f "$log" 2>/dev/null || true
  rm -rf "$home" 2>/dev/null || true
}
trap cleanup EXIT

# The first declared upstream is advertised as `local`; the second keeps its own
# name. Both point at the discard port, so a routing bug that reaches upstream
# fails the run instead of hanging on a real endpoint.
SIMIGO_HTTP_PORT=$port \
SIMIGO_UPSTREAMS="[{\"base_url\":\"http://127.0.0.1:9/v1\",\"model\":\"smoke-first\",\"api_key\":\"k\"},{\"base_url\":\"http://127.0.0.1:9/v1\",\"model\":\"smoke-second\",\"api_key\":\"k\"}]" \
  "$binary" >"$log" 2>&1 &
pid=$!
# Keep the kill out of the log as a job-control message; the pid stays valid.
disown "$pid" 2>/dev/null || true

body=
deadline=$((SECONDS + 30))
while [ "$SECONDS" -lt "$deadline" ]; do
  if body=$(curl -sS -m 5 "http://127.0.0.1:$port/v1/models" 2>/dev/null) \
     && [ -n "$body" ]; then
    break
  fi
  if ! kill -0 "$pid" 2>/dev/null; then
    echo "SMOKE|start|FAIL host exited before answering" >&2
    sed -n '1,20p' "$log" >&2
    exit 1
  fi
  body=
  sleep 1
done

echo "SMOKE|binary|$binary"
echo "SMOKE|os|$(uname -s)"

if [ -z "$body" ]; then
  echo "SMOKE|models|FAIL no answer within 30s" >&2
  sed -n '1,20p' "$log" >&2
  exit 1
fi
case $body in
  *'"id":"local"'*) echo "SMOKE|models|local" ;;
  *) echo "SMOKE|models|FAIL local alias missing: $body" >&2; exit 1 ;;
esac
case $body in
  *'"id":"smoke-second"'*) echo "SMOKE|models|smoke-second" ;;
  *) echo "SMOKE|models|FAIL declared second model missing: $body" >&2; exit 1 ;;
esac

# Phase 2 — no engine, no upstream. A fresh Windows/Linux install has neither,
# and the information space needs no model: the host must serve IS anyway. The
# alternative was a host that refused to start until a weight file was declared,
# which left a new machine with no IS at all.
kill -9 "$pid" 2>/dev/null || true
pid=
rm -f "$log" 2>/dev/null || true

log=$(mktemp)
port=$(( (RANDOM % 20000) + 20000 ))
SIMIGO_HOME=$home SIMIGO_HTTP_PORT=$port "$binary" >"$log" 2>&1 &
pid=$!
disown "$pid" 2>/dev/null || true

body=
deadline=$((SECONDS + 30))
while [ "$SECONDS" -lt "$deadline" ]; do
  if body=$(curl -sS -m 5 "http://127.0.0.1:$port/v1/models" 2>/dev/null) \
     && [ -n "$body" ]; then
    break
  fi
  if ! kill -0 "$pid" 2>/dev/null; then
    echo "SMOKE|is-only|FAIL host exited before answering" >&2
    sed -n '1,20p' "$log" >&2
    exit 1
  fi
  body=
  sleep 1
done
if [ -z "$body" ]; then
  echo "SMOKE|is-only|FAIL no answer within 30s" >&2
  sed -n '1,20p' "$log" >&2
  exit 1
fi
case $body in
  *'"id":"local"'*) echo "SMOKE|is-only|local" ;;
  *) echo "SMOKE|is-only|FAIL local alias missing: $body" >&2; exit 1 ;;
esac

# `settled` is the retrieval settlement this route writes even with no index:
# the read path works, and the answer says so instead of pretending to a hit.
search=$(curl -sS -m 5 "http://127.0.0.1:$port/v1/simigo/search?query=smoke" 2>/dev/null || true)
case $search in
  *'"status":"settled"'*) echo "SMOKE|is-only|search" ;;
  *) echo "SMOKE|is-only|FAIL search did not settle: $search" >&2; exit 1 ;;
esac

echo "SMOKE|verdict|PASS"
